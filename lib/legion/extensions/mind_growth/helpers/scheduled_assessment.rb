# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # The operator pins a private, inert control for one measured call.
        # Each scheduled job can publish a proposal or assess a saved one.
        # Neither a status read nor a runner argument can authorize a grade.
        module ScheduledAssessment
          private

          def scheduled_cycle(generate:)
            return hold(reason: :invalid_assessment) unless @member_edits && valid_checksum?(value: @scope[:assessment_sha256])
            return hold(reason: :invalid_assessment) unless (@scope.keys - Legion::Extensions::MindGrowth::Helpers::MemberPractice::OPERATOR_FIELDS).empty?

            path = control_path(sha256: @scope[:assessment_sha256])
            return hold(reason: :invalid_assessment) unless File.file?(path) && File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              return hold(reason: :invalid_assessment) unless file.stat.file? && file.stat.nlink == 1

              lock = generate ? File::LOCK_EX : File::LOCK_SH
              return hold(reason: :assessment_busy) unless file.flock(lock | File::LOCK_NB)
              return hold(reason: :invalid_assessment) unless File.identical?(file, path)

              with_control(file: file, generate: generate)
            end
          end

          def with_control(file:, generate:)
            previous = [@measurements, @public_interface]
            @assessment_file = file
            control = resolve_control(sha256: @scope[:assessment_sha256], case_id: @case_id, sources: @sources, decision: @decision)
            return hold(reason: :invalid_assessment) unless control

            @public_interface = control.public_interface
            @measurements = control.fixture_measurements
            @reference = control.reference
            @control = comparison_identity(reference: @reference)
            return hold(reason: :invalid_assessment) unless @control

            @decision[:assessment] = assessment_policy
            result = advance(generate: generate)
            return result unless generate && result[:success] && !result[:generated] && result[:assessment_status] == :pending

            assess_pending(state: result)
          ensure
            @assessment_file = @reference = nil
            @measurements, @public_interface = previous
          end

          def assess_pending(state:)
            return hold(reason: :stale_scope) unless current?

            result = compare_state(state: state, reference: @reference)
            return result unless result[:assessment]

            # The local comparison client can inspect the full Eval report.
            # The ordinary runner only sees the persisted, bounded summary.
            recorded = assessed(state: state)
            return unassessed_comparison(reason: :invalid_measurement) unless recorded[:assessment_status] == result[:assessment_status]

            recorded = revision(state: recorded, generate: false) if !@parent && recorded[:assessment_status] == :failed
            recorded.merge(assessment_recorded: true)
          end

          def assessment_policy
            limits = @limits.values_at(:max_files, :max_edits, :input_bytes, :output_bytes, :output_tokens, :max_revisions, :max_recovery_attempts)
            practice = settings[:practice].values_at(:history_limit, :window_seconds, :attempt_limit, :citation_limit, :min_failures)
            { sha256: @scope[:assessment_sha256], policy: digest(value: [limits, practice, @scope[:retain_checks]]) }
          end

          def control_path(sha256:)
            File.join(@root, "control-#{sha256}.json")
          end

          def resolve_control(sha256:, case_id:, sources:, decision:)
            return unless valid_checksum?(value: sha256)

            path = control_path(sha256: sha256)
            return unless File.file?(path) && File.realpath(path) == path

            bytes = read_text(path: path, limit: @limits[:input_bytes])
            return unless bytes && Digest::SHA256.hexdigest(bytes) == sha256

            document = json_load(bytes)
            return unless document.is_a?(Hash) && json_dump(document) == bytes

            # Optional Eval releases before 0.3.26 have no scheduled control reader.
            reviewer = Legion::Extensions::Eval::Client.new
            return unless reviewer.respond_to?(:measurement_control)

            reviewer.measurement_control(document: document, case_id: case_id, sources: sources, location: decision[:location],
                                         choices: @scope[:member_choices], measurement_id: decision[:feedback_id])
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_assessment_control, case_id: case_id)
            nil
          end

          def current_assessment?
            return true unless @assessment_file
            return false unless File.identical?(@assessment_file, @assessment_file.path) && @decision[:assessment] == assessment_policy
            return false unless @restored.all? { |path, id| digest(value: read_record(path: path)) == id }

            control = resolve_control(sha256: @scope[:assessment_sha256], case_id: @case_id, sources: @sources, decision: @decision)
            control && control.public_interface == @public_interface && control.reference == @reference && approved_measurement?
          end

          def admission_id
            digest(value: [@restored.fetch(@marker), @restored.fetch(@artifact)])
          end

          # Even equal edits in two isolated workspaces have separate admissions.
          def scheduled_admission?(saved:, admission:)
            return false unless admission in { started_at: Integer => at, call_id: String => call }
            return false unless at.positive? && call.match?(/\A[0-9a-f]{24}\z/)
            return false unless saved in { status: 'proposed', verified: false, activated: false }
            return false if saved[:recovery] || File.exist?(@marker.sub(/\.json\z/, '-failure.json'))
            return false unless saved[:base_revision] == @scope[:base_revision] && saved[:repository] == @scope[:repository]
            return false unless saved[:manifest] == @scope[:files] && saved[:files] == [@location[:path]] && saved[:evidence] == @evidence

            checksum = digest(value: admission)
            return false unless checksum == saved[:admission_sha256] && checksum == digest(value: admission_record(started_at: at, call_id: call))

            @restored[@marker] = checksum
          end

          def scheduled_record?(record:, path:)
            return false unless record[:case_id] == @case_id && record[:candidate_id] == digest(value: [@case_id, @candidate])
            return false unless record[:admission_id] == admission_id && record[:control_id] == @control
            return false if competing_measurement?(candidate: record[:candidate_id], kind: File.basename(path).split('-').first)
            return true if record[:assessment_status] == 'unassessed'

            return false unless recorded_measurement?(record: record, expected: @public_interface[:method], evidence: @measurements,
                                                      operation: @member_edits.key(@edits.first), retain: @scope[:retain_checks])

            @restored[path] = digest(value: record)
          end

          def recorded_measurement?(record:, expected:, evidence:, operation:, retain:)
            observed = evidence.measures(expected: expected, attempted_operation: operation)
            return false unless Legion::Extensions::Eval::Helpers::InterfaceEvidence.valid_measures?(measures: observed, failures: record[:failed_checks])
            return false unless record.key?(:measures) == (retain == true)
            return false if retain && digest(value: record[:measures]) != digest(value: observed)
            return true unless record.key?(:feedback)
            return false if record[:original_candidate_id] || record[:assessment_status] != 'failed'

            detail = bound_feedback(record: record, approved: evidence.id)
            detail && detail == evidence.discrepancy(expected: expected, attempted: expected.owner.public_instance_method(operation))
          end

          def prior_control?(proposal:, grade:, sources:, operation:)
            decision = proposal[:decision]
            return false unless decision[:assessment] in { sha256: String => sha, policy: String => policy, **nil }
            return false unless valid_checksum?(value: policy)

            control = resolve_control(sha256: sha, case_id: proposal[:case_id], sources: sources, decision: decision)
            return false unless control

            api = interface_identity(public_interface: control.public_interface)
            return false unless api && control_identity(reference: control.reference, api: api + [decision[:feedback_id]]) == grade[:control_id]

            recorded_measurement?(record: grade, expected: control.public_interface[:method], evidence: control.fixture_measurements,
                                  operation: operation, retain: decision[:retain_checks])
          end
        end
      end
    end
  end
end
