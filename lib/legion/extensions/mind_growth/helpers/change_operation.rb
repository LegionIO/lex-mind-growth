# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Resolves a confirmed repository change failure to exactly one
        # registered operation from a validated package.  The binding comes
        # entirely from the target registry and trustworthy file evidence,
        # never from titles, filename guessing or caller-supplied owners.
        #
        # Scheduler merges the returned Hash onto the original row before
        # calling operation_fragment, so every field here appears in the
        # persisted evidence.
        class ChangeOperation
          SHA_PATTERN = /\A[0-9a-f]{40}\z/
          # Collector contract: 1..400 paths, each 1..256 bytes, sum <= 16384,
          # strictly ascending unique, ASCII segments [A-Za-z0-9_.-]+
          # separated by /, no ./.. segments, no flags or partial lists.
          MAX_CHANGED_PATHS = 400
          MAX_PATH_BYTES = 256
          MAX_TOTAL_BYTES = 16_384
          PATH_SEGMENT = %r{\A[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*\z}

          # Resolve a screened finding row to a unique operation target.
          #
          # row:     A merged-PR finding from RepositoryReview checks with
          #          confirmed failure and :changed_paths evidence.
          # targets: Array of {repository:, owner:, method:, path:,
          #          revision:, ...} built by Main from validated package
          #          and operation templates.  Each target carries its own
          #          revision pin that must match the observed merge SHA.
          #
          # Returns nil for unsupported, ambiguous or invalid evidence.
          # Returns a binding Hash whose :runner_class, :function and
          # :repository let the scheduler build an operation identity,
          # and whose :origin_status, :revision and :changed_paths
          # survive into the merged evidence.
          def self.resolve(row:, targets:, **)
            return unless row.is_a?(Hash) && targets.is_a?(Array) && !targets.empty?
            return unless confirmed_failure?(row: row)
            return unless screened?(row: row)
            return unless trustworthy_evidence?(row: row)

            bind_unique_target(row: row, targets: targets)
          end

          # --- admission gates (all fail-closed) ---

          def self.confirmed_failure?(row:)
            return false unless row[:kind] == 'merged_pull_request'
            return false unless row[:verified] == true && row[:score] == 0.0
            return false unless row[:success] == false && row[:status] == 'task.failed'

            checks = row[:checks]
            return false unless checks.is_a?(Hash)
            return false unless checks[:failed].is_a?(Integer) && checks[:failed].positive?
            return false unless checks[:pending].zero?

            true
          end

          def self.screened?(row:)
            row[:origin_status] == 'screened'
          end

          def self.trustworthy_evidence?(row:)
            return false unless row[:repository].is_a?(String) && row[:repository].match?(%r{\A[\w.-]+/[\w.-]+\z})
            return false unless row[:revision].is_a?(String) && row[:revision].match?(SHA_PATTERN)
            return false unless row[:head_sha].is_a?(String) && row[:head_sha].match?(SHA_PATTERN)
            return false unless row[:evidence_id].is_a?(String) && !row[:evidence_id].empty?

            normalized_paths?(paths: row[:changed_paths])
          end

          def self.normalized_paths?(paths:)
            return false unless paths.is_a?(Array) && paths.size.between?(1, MAX_CHANGED_PATHS)
            return false unless paths == paths.uniq && paths == paths.sort

            total = 0
            paths.all? do |path|
              return false unless path.is_a?(String) && path.bytesize.between?(1, MAX_PATH_BYTES)
              return false unless path.match?(PATH_SEGMENT)

              total += path.bytesize
              total <= MAX_TOTAL_BYTES
            end
          end

          # --- target matching ---

          def self.bind_unique_target(row:, targets:)
            repository = row[:repository]
            revision = row[:revision]
            paths = row[:changed_paths]

            bound = targets.select do |target|
              target[:repository] == repository &&
                target[:revision] == revision &&
                valid_target?(target: target) &&
                paths.include?(target[:path])
            end

            return unless bound.one?

            target = bound.first
            { runner_class: target[:owner], function: target[:method],
              repository: repository, path: target[:path],
              origin_status: row[:origin_status],
              revision: revision, head_sha: row[:head_sha],
              evidence_id: row[:evidence_id], number: row[:number],
              source_id: row[:source_id],
              changed_paths: row[:changed_paths],
              checks: row[:checks] }
          end

          def self.valid_target?(target:)
            target[:owner].is_a?(String) && !target[:owner].empty? &&
              target[:method].is_a?(String) && !target[:method].empty? &&
              target[:path].is_a?(String) && target[:path].match?(PATH_SEGMENT)
          end

          private_class_method :confirmed_failure?, :screened?, :trustworthy_evidence?,
                               :normalized_paths?, :bind_unique_target, :valid_target?
        end
      end
    end
  end
end
