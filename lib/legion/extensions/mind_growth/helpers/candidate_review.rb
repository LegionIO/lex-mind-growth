# frozen_string_literal: true

require 'digest/sha2'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Retain only closed rubric labels. No reference text, prose, source
        # digests or expected answer is part of a correction prompt.
        module CandidateReview
          UNASSESSED = %i[invalid_baseline invalid_reference missing_candidate eval_unavailable invalid_measurement].freeze
          # Original schema1 receipts predate explicit comparison contracts.
          # Their static fixture profile belongs to this consumer's reader.
          REQUIREMENTS = {
            scope:              'Limit every edit to the approved relative file paths.',
            syntax:             'Keep each edited file valid Ruby.',
            examples_preserved: 'Keep every original example, assertion, input and execution path intact.',
            inert_actors:       'Testing fingerprint behavior must start no timer or background callback.',
            isolated_settings:  'Unrelated settings reads must still work. The missing-directory case must stay empty even on a host with populated defaults.'
          }.freeze
          LEGACY = { method: 'static_fixture_checks', requirements: REQUIREMENTS }.freeze

          module_function

          def contract(method: nil, **)
            return LEGACY if [nil, LEGACY[:method]].include?(method)
            return unless method.is_a?(String) && method.match?(/\A[a-z][a-z0-9_]*\z/)
            return unless defined?(Legion::Extensions::Eval::Client)

            evaluator = Legion::Extensions::Eval::Client.new
            return unless evaluator.respond_to?(:comparison_contract)

            profile = evaluator.comparison_contract(method: method)
            return unless profile in { method: ^method, requirements: Hash, **nil }

            required = profile[:requirements]
            return unless %i[scope syntax].all? { |key| required.key?(key) } && (required.keys - %i[scope syntax]).any?
            return unless required.all? do |key, text|
              key.is_a?(Symbol) && key.to_s.match?(/\A[a-z][a-z0-9_]*\z/) && text.is_a?(String) && !text.strip.empty?
            end

            profile
          end

          def measure(report:, before:, candidate:, reference:, contract: LEGACY, **)
            reason = report.is_a?(Hash) && UNASSESSED.include?(report[:reason]) ? report[:reason] : :invalid_measurement
            unknown = { assessment_status: :unassessed, assessment_reason: reason, failed_checks: [] }
            return unknown unless report in { verified: true, executed: false }
            return unknown unless report[:method] == contract[:method]

            names = contract.fetch(:requirements).keys
            return unknown unless attested?(result: report[:before], files: before, passed: false, names: names)
            return unknown unless attested?(result: report[:reference], files: reference, passed: true, names: names)
            return unknown unless %i[passed failed].include?(report[:status])

            passed = report[:status] == :passed
            return unknown unless report[:success] == passed && attested?(result: report[:candidate], files: candidate, passed: passed, names: names)

            checks = report.dig(:candidate, :checks)
            { assessment_status: report[:status], assessment_reason: contract[:method].to_sym,
              baseline_failed_checks: names.reject { |name| report[:before][:checks].fetch(name) },
              failed_checks: names.reject { |name| checks.fetch(name) } }
          end

          def attested?(result:, files:, passed:, names:)
            return false unless files.is_a?(Hash) && files.any? && files.values.all?(String)
            return false unless result.is_a?(Hash) && result[:passed] == passed && result[:status] == (passed ? :passed : :failed)

            checks = result[:checks]
            return false unless checks.is_a?(Hash) && checks.size == names.size && (names - checks.keys).empty?
            return false unless checks.values.all? { |value| [true, false].include?(value) } && checks.values.all? == passed

            result[:source_digests] == files.transform_values { |value| Digest::SHA256.hexdigest(value) }
          end
          private_class_method :attested?

          def restore(record:, case_id:, candidate_id:, contract: LEGACY, comparison: nil, **)
            invalid = { assessment_status: :unassessed, assessment_reason: :invalid_measurement, failed_checks: [] }
            return invalid unless recorded?(record: record, case_id: case_id, candidate_id: candidate_id, contract: contract)

            if record[:assessment_status] == 'unassessed'
              reason = UNASSESSED.find { |key| key.to_s == record[:assessment_reason] }
              return reason ? invalid.merge(assessment_reason: reason) : invalid
            end

            # Only the original implicit fixture profile predates control IDs.
            return invalid unless verified_control?(record: record, contract: contract, comparison: comparison)

            failed = ordered_labels(names: record[:failed_checks], contract: contract)
            return invalid unless failed
            return invalid unless record[:assessment_status] == (failed.empty? ? 'passed' : 'failed')

            result = { assessment_status: record[:assessment_status].to_sym, assessment_reason: contract[:method].to_sym, failed_checks: failed }
            baseline = ordered_labels(names: record[:baseline_failed_checks], contract: contract)
            result[:baseline_failed_checks] = baseline if baseline&.any?
            result
          end

          def ordered_labels(names:, contract:)
            return unless names.is_a?(Array)

            labels = contract[:requirements].keys.select { |name| names.include?(name.to_s) }
            labels if labels.map(&:to_s) == names
          end
          private_class_method :ordered_labels

          def verified_control?(record:, contract:, comparison:)
            return true if !comparison && contract[:method] == LEGACY[:method]

            record[:control_id].is_a?(String) && record[:control_id].match?(/\A[a-f0-9]{64}\z/) &&
              record[:assessment_reason] == contract[:method]
          end
          private_class_method :verified_control?

          def recorded?(record:, case_id:, candidate_id:, contract:)
            return false unless record.is_a?(Hash) && record[:case_id] == case_id && record[:candidate_id] == candidate_id
            return false unless record[:method] == contract[:method] && record[:executed] == false
            return true if contract == LEGACY && !record.key?(:criteria)

            record[:criteria] == contract[:requirements].keys.map(&:to_s)
          end
          private_class_method :recorded?

          def difference(previous:, current:, **)
            return { effect: :unassessed } unless %i[passed failed].include?(current[:assessment_status])

            remaining = current.fetch(:failed_checks)
            resolved = previous - remaining
            regressed = remaining - previous
            effect = if remaining.empty?
                       :resolved
                     elsif regressed.any?
                       resolved.empty? ? :regressed : :mixed
                     else
                       resolved.empty? ? :unchanged : :improved
                     end
            { effect: effect, resolved_checks: resolved, unresolved_checks: previous & remaining, regressed_checks: regressed }
          end
        end
      end
    end
  end
end
