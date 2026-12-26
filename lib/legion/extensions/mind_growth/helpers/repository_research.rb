# frozen_string_literal: true

require 'time'
require 'legion/logging/helper'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # One retrospective comparison from validated, source-ordered histories.
        # Choose the question before looking for supporting changes.
        class RepositoryResearch
          include Legion::Logging::Helper

          def compare(histories:, references:, changes:, **)
            confirmed = references.select { |row| identified?(row: row) }.group_by { |row| row[:change_evidence_id] }
            target = histories.find { |item| confirmed.key?(item[:evidence_id]) }
            return unless target

            references = confirmed.fetch(target[:evidence_id])
            change = changes.fetch(target[:evidence_id])
            episode = target[:episodes].max_by { |row| row[:failures] }
            return unless episode[:failures] >= 2

            earlier = comparison(histories: histories, changes: changes, change: change, episode: episode, references: references)
            return unless earlier

            {
              status: :repeated_history, repair: :unassessed,
              reference: references.first, sample: sample(change: change, episode: episode),
              check: episode.slice(:workflow_id, :check_name), comparison: earlier
            }
          end

          private

          def identified?(row:)
            ids = row.values_at(:parent_id, :task_id, :source_parent_id, :source_task_id)
            return false unless ids.uniq.size == ids.size
            return false unless %w[correct incorrect].include?(row[:challenge_outcome])
            return false unless [true, false].include?(row[:backfill])

            ids.concat(row.values_at(:relationship_id, :synapse_id, :proposal_id, :challenge_id, :signal_id, :source_signal_id))
            ids.all? { |id| id.is_a?(Integer) && id.positive? } && row[:signal_id] > row[:source_signal_id]
          end

          def comparison(histories:, changes:, change:, episode:, references:)
            merged_at = timestamp(row: change)
            return unless merged_at

            used = references.flat_map { |row| row.values_at(:parent_id, :task_id, :source_parent_id, :source_task_id) }
            revisions = commits(change: change)
            histories.each do |history|
              next unless history[:repository] == change[:repository] && history[:number] != change[:number]

              other = changes.fetch(history[:evidence_id])
              next unless other[:relationship_id] == change[:relationship_id] && independent?(row: other, used: used, before: merged_at)

              match = history[:episodes].find do |row|
                row[:failures] >= 2 && row[:check_name] == episode[:check_name] && row[:workflow_id] == episode[:workflow_id]
              end
              next unless match && !revisions.intersect?(commits(change: other))

              return sample(change: other, episode: match)
            end
            nil
          end

          def independent?(row:, used:, before:)
            ids = row.values_at(:parent_id, :task_id)
            return false unless ids.uniq.size == 2 && !used.intersect?(ids) && ids.all? { |id| id.is_a?(Integer) && id.positive? }

            at = timestamp(row: row)
            at && at < before
          end

          def timestamp(row:)
            return unless row[:occurred_at].is_a?(String)

            at = Time.iso8601(row[:occurred_at])
            at if at.utc?
          rescue ArgumentError => e
            handle_exception(e, level: :warn, operation: :review_change_time)
            nil
          end

          # Compare all underlying commits, even when the citation list is shorter.
          def commits(change:)
            values = change.values_at(:revision, :head_sha)
            change[:check_history][:episodes].each do |episode|
              values.concat(episode[:failures].map { |failure| failure[:sha] })
              values << episode.dig(:recovery, :sha) if episode[:recovery]
            end
            values
          end

          def sample(change:, episode:)
            change.slice(:repository, :number, :evidence_id, :parent_id, :task_id).merge(
              failures: episode[:failures], failed_revision: episode[:failed_revisions].last,
              recovered_revision: episode[:recovered_revision]
            )
          end
        end
      end
    end
  end
end
