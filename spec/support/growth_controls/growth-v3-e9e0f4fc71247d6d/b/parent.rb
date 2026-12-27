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
            return false if @scope.key?(:retain_checks) && @scope[:retain_checks] != false && !retain_supported?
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
            if measured_interface?
              options = { comparison: @scope[:comparison], fixture_measurements: @measurements, measurement_id: @decision[:feedback_id] }
              options[:retain_checks] = true if @scope[:retain_checks]
              return options
            end
            return { fixture_measurements: @measurements } if @measurements && ((@target && !@diagnostic) || feedback_review?)

            {}
          end

          # Pin both verdicts to the approved probe, including a direct pass
          # where no counterexample is expected.
          def measurement_binding(record:, approved: @decision[:feedback_id])
            digest(value: [approved, record.except(:measurement_binding, :feedback)])
          end

          def current_measurement?(record:)
            return false if require_measures?(record: record) && !valid_measures?(record: record)

            !measured_interface? || (record[:measurement_binding] == measurement_binding(record: record) &&
              record[:baseline_failed_checks] == ['public_interface'])
          end

          def retain_supported?
            measured_interface? && @scope[:retain_checks] == true && defined?(Legion::Extensions::Eval::Helpers::InterfaceEvidence) &&
              Legion::Extensions::Eval::Helpers::InterfaceEvidence.respond_to?(:valid_measures?) &&
              Legion::Extensions::Eval::Helpers::InterfaceEvidence.respond_to?(:measure_changes)
          end

          def require_measures?(record:)
            return false unless @scope[:retain_checks] && %w[passed failed].include?(record[:assessment_status].to_s)

            Array(record[:failed_checks]).map(&:to_s).all?('public_interface')
          end

          def strict_receipt?
            @scope[:retain_checks] || !@assessment_file.nil?
          end

          def competing_measurement?(candidate:, kind:)
            return false unless strict_receipt?

            other = kind == 'assessment' ? 'unassessed' : 'assessment'
            File.exist?(File.join(@root, "#{other}-#{candidate}.json"))
          end

          def approved_measures?(record:, report:)
            return false unless @measurements.respond_to?(:measures) && valid_measures?(record: record)

            expected = @public_interface[:method]
            attempted = report[:success] ? expected.name.to_s : report.dig(:counterexample, :observation, :attempted_operation)
            record[:measures] == @measurements.measures(expected: expected, attempted_operation: attempted)
          end

          def valid_measures?(record:)
            detail = record[:measures]
            return false unless detail.is_a?(Hash) && detail[:evidence_id] == @decision[:feedback_id]
            return false unless Legion::Extensions::Eval::Helpers::InterfaceEvidence.valid_measures?(measures: detail, failures: record[:failed_checks])
            return true unless record[:original_candidate_id]

            !measurement_changes(current: detail).nil?
          end

          def measurement_changes(current:)
            return unless @direct_record && current

            Legion::Extensions::Eval::Helpers::InterfaceEvidence.measure_changes(before: @direct_record[:measures], after: current)
          end

          # A single failed rubric check can cover several independently measured requirements.
          def measurement_effect(changes:)
            return changes[:resolved].empty? ? :regressed : :mixed if changes[:regressed].any?
            return :unchanged if changes[:resolved].empty?

            changes[:unresolved].empty? ? :resolved : :improved
          end

          # Reuse only the comparable primary counts behind this revision's
          # verified effect. Keep the ordinary question if the full detail cannot fit.
          def revision_question(result:, measures:)
            identity = result.slice(:case_id, :candidate_id, :failed_checks)
            requirements = @contract[:requirements].values_at(*result[:failed_checks])
            ordinary = identity.merge(question: "Which independent test would expose the remaining discrepancy? #{requirements.join(' ')}")
            return ordinary unless result[:measurement_effect] && measured_interface? && @scope[:source] == 'operator'
            return ordinary unless @scope[:retain_checks] == true && @direct_grade && @feedback_digest == @direct_grade
            return ordinary unless @limits[:max_revisions] == 1

            detail = identity.merge(question: measured_question(before: @direct_record.fetch(:measures), after: measures))
            json_dump(detail).bytesize <= @limits[:output_bytes] ? detail : ordinary
          end

          def measured_question(before:, after:)
            prior = before.fetch(:retain).merge(before.fetch(:repair).transform_values { |pair| pair.fetch(:observed) }).transform_keys(&:to_s)
            failed = after.fetch(:repair).map do |metric, pair|
              previous = prior.fetch(metric.to_s)
              observed = pair.fetch(:observed)
              change = previous == observed ? "still #{observed}" : "#{previous} to #{observed}"
              "#{metric} (#{change}, expected #{pair.fetch(:expected)})"
            end
            passing = after.fetch(:retain).map do |metric, value|
              previous = prior.fetch(metric.to_s)
              previous == value ? "#{metric} at #{value}" : "#{metric} at #{value} (previously #{previous})"
            end
            question = "Which independent test would catch #{failed.sort.join(', ')}"
            question << " while keeping #{passing.sort.join(', ')}" if passing.any?
            "#{question}?"
          end

          def approve_feedback
            return !measured_interface? unless @scope.key?(:feedback_id)
            return false unless @scope[:source] == 'operator' && (measured_interface? || @scope[:comparison] == 'static_public_interface')
            return false unless valid_checksum?(value: @scope[:feedback_id])

            @decision[:retain_checks] = true if @scope[:retain_checks]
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

            @feedback = bound_feedback(record: @direct_record, approved: @decision[:feedback_id])
          end

          def bound_feedback(record:, approved:)
            return false unless approved && record[:feedback] in { observation: Hash => detail, binding: String => id, **nil }
            return false unless eligible_detail?(detail: detail, failures: record[:failed_checks])
            return false if measured_interface? && detail[:measured] != true
            return false unless id == digest(value: [approved, record.except(:feedback), detail])

            detail
          end

          def eligible_detail?(detail:, failures:)
            # Earlier optional Eval releases have no interface observation contract.
            defined?(Legion::Extensions::Eval::Helpers::InterfaceEvidence) &&
              Legion::Extensions::Eval::Helpers::InterfaceEvidence.valid?(observation: detail, failures: failures)
          end

          def feedback_input(context:)
            if @parent && @feedback
              data = context.merge(counterexample: @feedback)
              if @external_feedback
                data[:retained_checks] = @external_feedback[:retained_checks]
                data[:revision_requirement] = 'Preserve every frozen regression requirement and every retained independent check.'
              elsif @scope[:retain_checks]
                data.merge!(@direct_record.fetch(:measures).slice(:retain, :repair))
                data[:revision_requirement] = 'All passing requirements still apply. Keep every retained count and correct each mismatch.'
              end
              input = json_dump(data)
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
