# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Historical custody can authenticate stopping/reversal, never future
        # eligibility. Current use continues to require #verified.
        module ManagedArchive
          private

          def managed_archived_qualification(verification_id:, **)
            record = managed_saved_qualification(verification_id: verification_id)
            return unless record

            custody = managed_recovery_custody(record: record)
            record if custody
          rescue LoadError, Legion::JSON::ParseError, Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_archived_managed_qualification)
            nil
          end

          def managed_saved_qualification(verification_id:, **)
            return unless checksum?(value: verification_id)

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return unless workspace[:success]

            @limits = settings[:canary_limits].dup
            encoded = read(path: File.join(workspace[:path], "verification-record-#{verification_id}.json"), limit: @limits[:input_bytes] * 8)
            return unless encoded

            limits = settings[:assessment_limits]
            record = Legion::Extensions::MindGrowth::Helpers::AssessmentInput.decode(bytes: encoded, max_bytes: limits[:result_bytes],
                                                                                     max_depth: limits[:json_depth])
            return unless record.is_a?(Hash) && record[:schema_version] == 2 && record[:record_kind] == 'managed_qualification'
            return unless record[:verification_id] == verification_id && managed_record_digest(value: record.except(:verification_id)) == verification_id
            return if record.key?(:approved) || record.key?(:approval)

            record if record[:qualified] == managed_grade_passed?(artifact: record.dig(:assessment, :artifact) || {})
          end

          def managed_recovery_custody(record:, **)
            binding = record[:binding]
            return unless binding.is_a?(Hash) && binding[:origin].is_a?(Hash)

            reader = project_request_reader
            return unless reader[:success] && binding[:custody] == project_custody_identity(custody: reader)

            require 'legion/extensions/developer/helpers/request_status'
            original = Legion::Extensions::Developer::Helpers::RequestStatus.read(
              project_ref: binding[:project_ref], request_ref: binding[:request_ref], task_context: reader[:task_context],
              invocation_ref: binding[:origin][:invocation_ref], invocation_digest: binding[:origin][:invocation_digest]
            )
            return unless managed_archive_matches?(original: original, record: record)

            reader.merge(original: original.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref)
                                           .merge(request: original[:original_request]), origin: binding[:origin])
          end

          def managed_archive_matches?(original:, record:, **)
            binding = record[:binding]
            return false unless original.is_a?(Hash) && original[:success] == true && original[:recovery_only] == true
            return false unless original[:original_request].is_a?(Hash)
            return false unless binding[:origin].all? { |key, value| original[key] == value }

            original.except(:recovery_only, :invocation_ref, :invocation_digest, :original_request) == record[:terminal] &&
              original[:assessment] == record[:assessment]
          end
        end
      end
    end
  end
end
