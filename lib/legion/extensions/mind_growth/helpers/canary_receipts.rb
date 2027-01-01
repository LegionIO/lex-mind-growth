# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/canary_receipt_state'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Restore original receipt projections without a generator, grader or writer.
        class CanaryReceipts
          include Legion::Extensions::MindGrowth::Helpers::CanaryReceiptState

          def read(**)
            reset_receipt_state
            result = prepare
            return result unless result[:success]
            return hold(reason: :not_started) unless @scope.key?(:assessment_sha256) || File.exist?(@marker) || File.exist?(@artifact)

            denial = prepare_decision
            return denial if denial

            @scope.key?(:assessment_sha256) ? scheduled_cycle(generate: false) : advance(generate: false)
          rescue Legion::JSON::ParseError, IOError, SystemCallError, Timeout::Error => e
            handle_exception(e, level: :warn, operation: :read_canary_receipts, case_id: @case_id)
            hold(reason: :canary_error)
          end

          private

          def attempt(generate:, **)
            raise ArgumentError, 'A receipt reader cannot generate a candidate' unless generate == false
            return restore if File.exist?(@artifact)
            return attempted if File.exist?(@marker)

            hold(reason: :not_started)
          end

          def candidate_result(candidate_id:, changed:, generated:, **)
            raise ArgumentError, 'A receipt reader cannot publish a candidate' unless generated == false

            candidate_summary(candidate_id: candidate_id, changed: changed, generated: false).merge(
              success: true, generated: false, artifact: File.basename(@artifact)
            )
          end
        end
      end
    end
  end
end
