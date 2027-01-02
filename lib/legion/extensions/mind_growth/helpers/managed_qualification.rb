# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/assessment_input'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/project_custody'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Import an independent grade from its original terminal Developer
        # custody. A qualification never manufactures a release approval.
        module ManagedQualification
          include Legion::Extensions::MindGrowth::Helpers::ProjectCustody

          def import_assessment(project_ref:, request_ref:, assessment_ref:, assessment_digest:, **)
            return managed_qualification_hold(reason: :growth_disabled) unless settings[:enabled] == true
            return managed_qualification_hold(reason: :invalid_assessment_reference) unless managed_reference?(reference: assessment_ref,
                                                                                                               checksum:  assessment_digest)

            custody = resolve_project_custody(project_ref: project_ref, request_ref: request_ref)
            return managed_qualification_hold(reason: custody[:reason]) unless custody[:success]

            terminal = managed_request_status(project_ref: project_ref, request_ref: request_ref, task_context: custody[:task_context])
            return managed_qualification_hold(reason: terminal[:reason] || :terminal_result_unavailable) unless terminal[:success]
            unless managed_terminal_binding?(terminal: terminal, original: custody[:original])
              return managed_qualification_hold(reason: :terminal_result_mismatch)
            end

            assessment = terminal[:assessment]
            unless managed_assessment_binding?(assessment: assessment, reference: assessment_ref, checksum: assessment_digest,
                                               scope_ref: custody[:original][:scope_ref])
              return managed_qualification_hold(reason: :assessment_material_mismatch)
            end

            publish_managed_qualification(custody: custody, terminal: terminal, assessment: assessment)
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :import_managed_assessment)
            managed_qualification_hold(reason: :developer_status_unavailable)
          rescue Legion::JSON::ParseError, Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :import_managed_assessment)
            managed_qualification_hold(reason: :assessment_unavailable)
          end

          private

          def managed_request_status(project_ref:, request_ref:, task_context:, **)
            require 'legion/extensions/developer/helpers/request_status'
            Legion::Extensions::Developer::Helpers::RequestStatus.read(project_ref: project_ref, request_ref: request_ref, task_context: task_context)
          end

          def managed_terminal_binding?(terminal:, original:, **)
            terminal.is_a?(Hash) && terminal[:success] == true && terminal[:result].is_a?(Hash) && terminal[:effect].is_a?(Hash) &&
              terminal[:status].to_s == 'task.completed' &&
              %i[project_ref request_ref request_revision request_digest scope_ref].all? { |key| terminal[key] == original[key] } &&
              managed_reference?(reference: terminal[:receipt_ref], checksum: terminal[:receipt_digest]) &&
              managed_root_binding?(terminal: terminal, original: original)
          end

          def managed_root_binding?(terminal:, original:, **)
            binding = terminal[:entry_binding]
            terminal[:root_task_id].is_a?(Integer) && terminal[:root_task_id].positive? && binding.is_a?(Hash) &&
              binding[:invocation_ref].is_a?(Integer) && binding[:invocation_ref].positive? &&
              binding[:invocation_digest] == original[:request_digest] &&
              %i[scope_ref request_revision request_digest].all? { |key| binding[key] == original[key] }
          end

          def managed_assessment_binding?(assessment:, reference:, checksum:, scope_ref:, **)
            return false unless assessment.is_a?(Hash) && assessment[:reference] == reference && assessment[:digest] == checksum

            artifact = assessment[:artifact]
            return false unless artifact.is_a?(Hash) && artifact[:schema_version] == 2 && artifact[:scope_ref] == scope_ref
            return false unless artifact[:operation_id] == assessment[:operation_id] && artifact[:input_digest] == assessment[:input_digest]
            return false unless assessment[:effect].is_a?(Hash) && managed_reference?(reference: assessment[:input_ref], checksum: assessment[:input_digest])
            return false unless managed_grade_references?(artifact: artifact)

            limits = settings[:assessment_limits]
            Legion::Extensions::MindGrowth::Helpers::AssessmentInput.validate(value: artifact, max_bytes: limits[:result_bytes],
                                                                              max_depth: limits[:json_depth], symbol_keys: true)
            true
          end

          def managed_grade_references?(artifact:, **)
            managed_reference_pair?(value: artifact[:implementation_ref]) && managed_reference_pair?(value: artifact[:evaluator_ref]) &&
              artifact[:evaluator_digest] == artifact[:evaluator_ref][:digest] && artifact.key?(:parent_ref) &&
              (artifact[:parent_ref].nil? || managed_reference_pair?(value: artifact[:parent_ref]))
          end

          def publish_managed_qualification(custody:, terminal:, assessment:, **)
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return managed_qualification_hold(reason: workspace[:error]) unless workspace[:success]

            @root = workspace[:path]
            @limits = settings[:canary_limits].dup
            artifact = assessment[:artifact]
            record = { schema_version: 2, record_kind: 'managed_qualification', classification: 'managed_assessment',
                       binding: custody[:original].slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref).merge(
                         custody: project_custody_identity(custody: custody), origin: terminal[:entry_binding].slice(:invocation_ref, :invocation_digest)
                       ),
                       terminal: terminal, assessment: assessment, qualified: managed_grade_passed?(artifact: artifact) }
            bounds = settings[:assessment_limits]
            Legion::Extensions::MindGrowth::Helpers::AssessmentInput.validate(value: record, max_bytes: bounds[:result_bytes],
                                                                              max_depth: bounds[:json_depth], symbol_keys: true, symbol_values: true)
            record[:verification_id] = managed_record_digest(value: record)
            current = managed_request_status(project_ref: record[:binding][:project_ref], request_ref: record[:binding][:request_ref],
                                             task_context: custody[:task_context])
            return managed_qualification_hold(reason: :terminal_result_changed) unless current == terminal

            publish_record(record: record)
            { success: true, status: :recorded, qualified: record[:qualified], verification_id: record[:verification_id],
              assessment_ref: assessment[:reference], assessment_digest: assessment[:digest],
              reason: record[:qualified] ? :independently_qualified : :assessment_not_qualified }
          end

          def managed_grade_passed?(artifact:, **)
            checks = artifact[:checks]
            artifact[:assessment_status] == 'assessed' && artifact[:verdict] == 'pass' &&
              checks.is_a?(Array) && !checks.empty? && checks.all? { |check| check.is_a?(Hash) && check[:status] == 'passed' } &&
              artifact[:lost] == [] && artifact[:unknown] == [] && artifact[:evidence_kind] == 'exec' &&
              checksum?(value: artifact[:source_set_digest]) && artifact[:execution_refs].is_a?(Array) && !artifact[:execution_refs].empty?
          end

          def managed_qualification_record?(record:, verification_id:, **)
            return false unless record.is_a?(Hash) && record[:schema_version] == 2 && record[:record_kind] == 'managed_qualification'
            return false unless managed_record_integrity?(record: record, verification_id: verification_id)

            binding = record[:binding]
            return false unless binding.is_a?(Hash)

            custody = resolve_project_custody(project_ref: binding[:project_ref], request_ref: binding[:request_ref])
            return false unless custody[:success] && binding.except(:custody, :origin).all? { |key, value| custody[:original][key] == value }
            return false unless binding[:custody] == project_custody_identity(custody: custody)

            original = managed_request_status(project_ref: binding[:project_ref], request_ref: binding[:request_ref], task_context: custody[:task_context])
            original == record[:terminal] && original[:assessment] == record[:assessment]
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :read_managed_qualification)
            false
          end

          def managed_record_integrity?(record:, verification_id:, **)
            record[:verification_id] == verification_id && managed_record_digest(value: record.except(:verification_id)) == verification_id &&
              !record.key?(:approved) && !record.key?(:approval) && record[:qualified] == true &&
              managed_grade_passed?(artifact: record.dig(:assessment, :artifact) || {})
          end

          def managed_record_digest(value:, **)
            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: value)
          end

          def managed_reference_pair?(value:, **)
            value.is_a?(Hash) && value.keys.sort == %i[digest reference] && managed_reference?(reference: value[:reference], checksum: value[:digest])
          end

          def managed_reference?(reference:, checksum:, **)
            reference.is_a?(String) && !reference.empty? && reference.bytesize <= 512 && checksum?(value: checksum)
          end

          def managed_qualification_hold(reason:, **)
            { success: false, status: :held, qualified: false, reason: reason }
          end
        end
      end
    end
  end
end
