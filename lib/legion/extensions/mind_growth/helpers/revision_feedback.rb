# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # The optional operator measurement explains an existing failed grade.
        # It never creates a comparison, grants a revision or changes practice.
        module RevisionFeedback
          private

          def measured_interface?
            @scope[:comparison] == 'measured_public_interface'
          end

          def valid_measurement_scope?
            return false unless member_approval?
            return true unless measured_interface?

            @scope[:source] == 'operator' && @scope[:location] && valid_checksum?(value: @scope[:feedback_id]) &&
              @limits[:max_recovery_attempts].zero?
          end

          def member_approval?
            return true unless @scope.key?(:member_choices) || @scope.key?(:member_projection)

            measured_interface? && @scope[:member_choices].is_a?(Hash) &&
              @scope[:member_projection] == digest(value: @scope[:member_choices])
          end

          def measurement_options
            return { comparison: @scope[:comparison], fixture_measurements: @measurements, measurement_id: @decision[:feedback_id] } if measured_interface?
            return { fixture_measurements: @measurements } if @measurements && ((@target && !@diagnostic) || feedback_review?)

            {}
          end

          # Pin both verdicts to the approved probe, including a direct pass
          # where no counterexample is expected.
          def measurement_binding(record:)
            digest(value: [@decision[:feedback_id], record.except(:measurement_binding, :feedback)])
          end

          def current_measurement?(record:)
            !measured_interface? || (record[:measurement_binding] == measurement_binding(record: record) &&
              record[:baseline_failed_checks] == ['public_interface'])
          end

          def approve_feedback
            return !measured_interface? unless @scope.key?(:feedback_id)
            return false unless @scope[:source] == 'operator' && (measured_interface? || @scope[:comparison] == 'static_public_interface')
            return false unless valid_checksum?(value: @scope[:feedback_id])

            @decision[:feedback_id] = @scope[:feedback_id]
          end

          def feedback_review?
            !@parent && @limits[:max_revisions] == 1 && approved_measurement?
          end

          def approved_measurement?
            return false unless @location && @decision[:feedback_id] && @public_interface

            # Public interface observations are optional on older Eval clients.
            defined?(Legion::Extensions::Eval::Helpers::InterfaceEvidence) &&
              @measurements.instance_of?(Legion::Extensions::Eval::Helpers::InterfaceEvidence) && @measurements.id == @decision[:feedback_id] &&
              (!@member_edits || (@measurements.respond_to?(:member_choices) && @measurements.member_choices == @scope[:member_choices]))
          end

          def attach_feedback(row:, report:)
            return unless @measurements && row[:assessment_status] == :failed && report[:verified] && report[:executed] == false

            approved = @decision.fetch(:feedback_id)
            return unless report[:counterexample] in { evidence_id: ^approved, observation: Hash => detail, **nil }
            return unless eligible_detail?(detail: detail, failures: row[:failed_checks])
            return if measured_interface? && detail[:measured] != true

            # Include the full parent verdict, control and evidence in the binding.
            envelope = { observation: detail, binding: digest(value: [approved, row, detail]) }
            row[:feedback] = envelope if json_dump(row.merge(feedback: envelope)).bytesize <= @limits[:output_bytes]
          end

          def restore_feedback
            return true unless @direct_record&.key?(:feedback)
            return false unless @decision[:feedback_id] && @direct_record[:feedback] in { observation: Hash => detail, binding: String => id, **nil }
            return false unless eligible_detail?(detail: detail, failures: @direct_record[:failed_checks])
            return false if measured_interface? && detail[:measured] != true
            return false unless id == digest(value: [@decision[:feedback_id], @direct_record.except(:feedback), detail])

            @feedback = detail
          end

          def eligible_detail?(detail:, failures:)
            # Earlier optional Eval releases have no interface observation contract.
            defined?(Legion::Extensions::Eval::Helpers::InterfaceEvidence) &&
              Legion::Extensions::Eval::Helpers::InterfaceEvidence.valid?(observation: detail, failures: failures)
          end

          def feedback_input(context:)
            if @parent && @feedback
              input = json_dump(context.merge(counterexample: @feedback))
              if input.bytesize <= @limits[:input_bytes]
                @feedback_digest = @direct_grade
                return input
              end
              # The ordinary input limit must stop this revision before admission.
              return input if measured_interface?
            end
            json_dump(context)
          end

          def current_feedback?
            return true unless @parent && @feedback

            grade = read_record(path: File.join(@root, "assessment-#{@parent[:candidate_id]}.json"))
            return false unless grade.is_a?(Hash) && digest(value: grade) == @direct_grade

            !@feedback_admission || digest(value: read_record(path: @marker)) == @feedback_admission
          end

          def feedback_link?(saved:, admission:)
            return !@parent || !measured_interface? unless saved.key?(:feedback_digest) || admission.key?(:feedback_digest)
            return false unless @parent && @feedback && @direct_grade
            return false unless saved[:feedback_digest] == @direct_grade && admission[:feedback_digest] == @direct_grade

            @feedback_digest = @direct_grade
            @feedback_admission = digest(value: admission)
          end
        end
      end
    end
  end
end
