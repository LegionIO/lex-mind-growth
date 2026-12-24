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
          REQUIREMENTS = {
            scope:              'Limit every edit to the approved relative file paths.',
            syntax:             'Keep each edited file valid Ruby.',
            examples_preserved: 'Keep every original example, assertion, input and execution path intact.',
            inert_actors:       'Testing fingerprint behavior must start no timer or background callback.',
            isolated_settings:  'Unrelated settings reads must still work. The missing-directory case must stay empty even on a host with populated defaults.'
          }.freeze

          module_function

          def measure(report:, before:, candidate:, reference:, **)
            reason = report.is_a?(Hash) && UNASSESSED.include?(report[:reason]) ? report[:reason] : :invalid_measurement
            unknown = { assessment_status: :unassessed, assessment_reason: reason, failed_checks: [] }
            return unknown unless report in { method: 'static_fixture_checks', verified: true, executed: false }
            return unknown unless attested?(result: report[:before], files: before, passed: false)
            return unknown unless attested?(result: report[:reference], files: reference, passed: true)
            return unknown unless %i[passed failed].include?(report[:status])

            passed = report[:status] == :passed
            return unknown unless report[:success] == passed && attested?(result: report[:candidate], files: candidate, passed: passed)

            checks = report.dig(:candidate, :checks)
            { assessment_status: report[:status], assessment_reason: :static_fixture_checks,
              failed_checks: REQUIREMENTS.keys.reject { |name| checks.fetch(name) } }
          end

          def attested?(result:, files:, passed:)
            return false unless files.is_a?(Hash) && files.any? && files.values.all?(String)
            return false unless result.is_a?(Hash) && result[:passed] == passed && result[:status] == (passed ? :passed : :failed)

            checks = result[:checks]
            return false unless checks.is_a?(Hash) && checks.size == REQUIREMENTS.size && (REQUIREMENTS.keys - checks.keys).empty?
            return false unless checks.values.all? { |value| [true, false].include?(value) } && checks.values.all? == passed

            result[:source_digests] == files.transform_values { |value| Digest::SHA256.hexdigest(value) }
          end
          private_class_method :attested?

          def restore(record:, case_id:, candidate_id:, **)
            invalid = { assessment_status: :unassessed, assessment_reason: :invalid_measurement, failed_checks: [] }
            return invalid unless record.is_a?(Hash) && record[:case_id] == case_id && record[:candidate_id] == candidate_id
            return invalid unless record[:method] == 'static_fixture_checks' && record[:executed] == false

            if record[:assessment_status] == 'unassessed'
              reason = UNASSESSED.find { |key| key.to_s == record[:assessment_reason] }
              return reason ? invalid.merge(assessment_reason: reason) : invalid
            end

            names = record[:failed_checks]
            return invalid unless names.is_a?(Array)

            failed = REQUIREMENTS.keys.select { |name| names.include?(name.to_s) }
            return invalid unless failed.map(&:to_s) == names
            return invalid unless record[:assessment_status] == (failed.empty? ? 'passed' : 'failed')

            { assessment_status: record[:assessment_status].to_sym, assessment_reason: :static_fixture_checks, failed_checks: failed }
          end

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
