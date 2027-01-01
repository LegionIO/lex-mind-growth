# frozen_string_literal: true

require 'digest/sha2'
require 'prism'
require 'legion/logging'
require 'legion/extensions/mind_growth/contract/validation'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        # The caller authenticates the parent and independently frozen recipes.
        # Names, timestamps and source changes cannot establish a new failure.
        # This unscored proof grants neither enrollment nor candidate approval.
        class FailureSeparation
          include Legion::Logging::Helper

          BEHAVIORAL_EXCEPTION = 'RSpec::Expectations::ExpectationNotMetError'

          def initialize(gem_root:)
            @gem_root = gem_root
            @validator = Legion::Extensions::MindGrowth::Contract::Validation.new
          end

          def compare(role:, feature:, parent:, candidate:, prior:)
            @binding = nil
            @results = {}
            raise ArgumentError, 'unknown qualification role' unless %i[context feedback].include?(role)

            @role = role
            @feature = feature
            @parent = parent
            @binding = {
              schema_version: 1, role: role, feature: feature.slice(:owner, :method, :path), source_sha256: sha(parent),
              candidate_spec_sha256: sha(candidate.fetch(:spec)), prior_spec_sha256: sha(prior.fetch(:spec)),
              candidate_control_sha256: sha(candidate.fetch(:controls).fetch(:known_good)),
              prior_control_sha256: sha(prior.fetch(:controls).fetch(:known_good))
            }
            candidate_partition = expected_partition(recipe: candidate)
            prior_partition = expected_partition(recipe: prior)
            candidate_base = observe(label: :candidate_baseline, recipe: candidate, source: parent)
            return result(status: :not_distinct, reason: :candidate_not_reproduced) unless matches?(record: candidate_base, statuses: candidate_partition)

            prior_base = observe(label: :prior_baseline, recipe: prior, source: parent)
            prior_restored = matches?(record: prior_base, statuses: prior_partition.transform_values { :passed })
            unless prior_restored || matches?(record: prior_base, statuses: prior_partition)
              return result(status: :unavailable, reason: :prior_behavior_changed)
            end

            current = apply_control(recipe: candidate)
            return result(status: :unavailable, reason: :candidate_control_outside_scope) unless current

            repaired = observe(label: :candidate_repaired, recipe: candidate, source: current)
            unless matches?(record: repaired, statuses: candidate_partition.transform_values { :passed })
              return result(status: :not_distinct, reason: :candidate_control_failed)
            end

            preserved = observe(label: :prior_after_candidate, recipe: prior, source: current)
            expected_prior = prior_restored ? prior_partition.transform_values { :passed } : prior_partition
            return result(status: :not_distinct, reason: :candidate_changes_prior_failure) unless matches?(record: preserved, statuses: expected_prior)
            return result(status: :distinct, reason: :prior_behavior_restored) if prior_restored

            compare_prior_repair(prior: prior, prior_partition: prior_partition, candidate: candidate, candidate_partition: candidate_partition)
          rescue ArgumentError, KeyError, TypeError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :compare_failure_episodes)
            result(status: :unavailable, reason: :invalid_separation_evidence)
          end

          private

          def compare_prior_repair(prior:, prior_partition:, candidate:, candidate_partition:)
            previous = apply_control(recipe: prior)
            return result(status: :unavailable, reason: :prior_control_outside_scope) unless previous

            repaired_prior = observe(label: :prior_repaired, recipe: prior, source: previous)
            unless matches?(record: repaired_prior, statuses: prior_partition.transform_values { :passed })
              return result(status: :unavailable, reason: :prior_control_failed)
            end

            independent = observe(label: :candidate_after_prior, recipe: candidate, source: previous)
            unless matches?(record: independent, statuses: candidate_partition)
              return result(status: :not_distinct, reason: :prior_control_changes_candidate_failure)
            end

            result(status: :distinct, reason: :independent_repairs)
          end

          def expected_partition(recipe:)
            checks = recipe.fetch(:checks)
            unless checks.is_a?(Array) && checks.any? && checks.all?(Hash) &&
                   checks.map { |row| row[:id] }.uniq.size == checks.size && checks.all? { |row| row[:id].is_a?(String) }
              raise ArgumentError, 'invalid independent check identities'
            end

            statuses = checks.each_with_index.to_h { |row, index| expected_check_status(row: row, index: index) }
            raise ArgumentError, 'duplicate native check identities' unless statuses.size == checks.size
            raise ArgumentError, 'independent checks need a failure and a protected behavior' unless statuses.value?(:failed) && statuses.value?(:passed)

            statuses
          end

          def expected_check_status(row:, index:)
            native = row.fetch(:native_rspec_id, "./spec/generated_spec.rb[1:#{index + 1}]")
            unless native.is_a?(String) && native.match?(%r{\A\./spec/generated_spec\.rb\[\d+(?::\d+)+\]\z})
              raise ArgumentError, 'invalid native check identity'
            end

            status = case row.fetch(:parent_status)
                     when :failed then :failed
                     when :retained then :passed
                     else raise ArgumentError, 'invalid independent check partition'
                     end
            [native, status]
          end

          def observe(label:, recipe:, source:)
            record = if @role == :context
                       @validator.baseline(a_spec: recipe.fetch(:spec), parent_bytes: source, gem_root: @gem_root)
                     else
                       @validator.baseline_b(b_spec: recipe.fetch(:spec), parent_bytes: source, gem_root: @gem_root)
                     end
            @results[label] = record.slice(:status, :checks, :evidence, :exit_code, :example_count, :errors_outside_examples, :pending_count)
          end

          def matches?(record:, statuses:)
            return false unless record[:exit_code] == (statuses.value?(:failed) ? 1 : 0) && record[:errors_outside_examples].zero? &&
                                record[:pending_count].zero? && record[:example_count] == statuses.size

            rows = record[:evidence]
            return false unless rows.is_a?(Array) && rows.size == statuses.size

            actual = rows.to_h { |row| [row.fetch(:rspec_id), row] }
            return false unless actual.size == statuses.size

            statuses.all? do |native, status|
              row = actual[native]
              row && row[:status] == status && (status != :failed || row[:exception_class] == BEHAVIORAL_EXCEPTION)
            end
          end

          def apply_control(recipe:)
            parsed = Prism.parse(@parent)
            return unless parsed.success?

            definitions = []
            parsed.value.breadth_first_search do |node|
              definitions << node if node.is_a?(Prism::DefNode) && node.name.to_s == @feature.fetch(:method)
              false
            end
            return unless definitions.one?

            definition = definitions.first
            points = []
            definition.body&.breadth_first_search do |node|
              points << node if node.slice == recipe.fetch(:original)
              false
            end
            return unless points.one?

            source = { @feature.fetch(:path) => @parent }
            edit = { path: @feature.fetch(:path), before: recipe.fetch(:original), after: recipe.fetch(:controls).fetch(:known_good) }
            scope = {
              path: @feature.fetch(:path), source_sha256: sha(@parent), task: recipe.fetch(:objective),
              statements: [{ method: @feature.fetch(:method), line: points.first.location.start_line, sha256: sha(recipe.fetch(:original)) }],
              local_context: { span:                   { first_line: definition.location.start_line, last_line: definition.location.end_line },
                               structural_symbol_keys: recipe.fetch(:structural_symbol_keys) }
            }
            proposed = Legion::Extensions::Codegen::Client.new.apply_proposal(sources: source, edits: [edit])
            return unless proposed[:success] && proposed[:sources] != source
            return unless Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new.allowed?(
              sources: source, candidate: proposed[:sources], edits: [edit], scope: scope
            )

            proposed.fetch(:sources).fetch(@feature.fetch(:path))
          end

          def result(status:, reason:)
            { status: status, reason: reason, binding: @binding, observations: @results || {} }
          end

          def sha(bytes) = Digest::SHA256.hexdigest(bytes)
        end
      end
    end
  end
end
