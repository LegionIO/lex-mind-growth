# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module ProjectAssessment
          private

          def run_project_assessment(trace:, project_ref:, request_ref:, **)
            require 'legion/extensions/mind_growth/helpers/contract_preparation'
            return failure(trace, :project_request_pair_required) unless [project_ref, request_ref].none?(&:nil?)
            return failure(trace, :disabled) unless settings[:enabled] == true
            return failure(trace, :project_custody_unavailable) unless assessment_owners_available?

            owner = Legion::Extensions::Developer::Helpers::ProjectRequest
            original = owner.resolve_request(project_ref: project_ref, request_ref: request_ref)
            return failure(trace, original[:reason] || :project_custody_unavailable) unless original[:success]

            declaration, operation_id = technical_need_material(original: original)
            return failure(trace, :technical_need_material_required) unless declaration && operation_id

            material = owner.read_material(scope_ref: original[:scope_ref], operation_id: operation_id,
                                           reference: declaration[:reference], digest: declaration[:sha256], role: 'technical_need', task_context: nil)
            return failure(trace, material[:reason] || :evidence_unavailable) unless material[:success]

            need = decode_technical_need(bytes: material[:material])
            return failure(trace, :project_scope_mismatch) unless scoped_technical_need?(need: need, original: original)

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return failure(trace, workspace[:error]) unless workspace[:success]

            preparation = Legion::Extensions::MindGrowth::Helpers::ContractPreparation.new(root: workspace[:path])
            snapshot = preparation.inventory_for_request(request: need)
            return failure(trace, snapshot[:reason]) unless snapshot[:success]

            binding = original.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref).merge(
              operation_id: operation_id, material_ref: declaration[:reference], material_digest: declaration[:sha256], material_bytes: material[:material]
            )
            prepared = prepare_growth_candidates(preparation: preparation, candidates: [], contracts: [], dispositions: {}, retained_parents: [], trace: trace,
                                                 request: need, inventory: snapshot[:inventory], original_request: binding)
            { success: prepared[:success], status: :recorded, assessment: prepared[:assessment], project_ref: project_ref, request_ref: request_ref,
              request_revision: original[:request_revision], request_digest: original[:request_digest], trace: trace }
          rescue Legion::JSON::ParseError, Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_project_technical_need)
            failure(trace, :evidence_unavailable)
          end

          def decode_technical_need(bytes:, **)
            limits = settings[:assessment_limits]
            Legion::Extensions::MindGrowth::Helpers::AssessmentInput.decode(bytes: bytes, max_bytes: limits[:request_bytes], max_depth: limits[:json_depth])
          end

          def assessment_owners_available?(**)
            defined?(Legion::Extensions::Developer::Helpers::ProjectRequest) && defined?(Legion::Extensions::Catalog::Registry)
          end

          def scoped_technical_need?(need:, original:, **)
            need.is_a?(Hash) && need[:scope_ref] == original[:scope_ref]
          end

          def technical_need_material(original:, **)
            request = original[:request]
            return unless request.is_a?(Hash) && request[:materials].is_a?(Array) && request[:operations].is_a?(Hash)

            declarations = request[:materials].select { |row| row.is_a?(Hash) && row[:role] == 'technical_need' }
            return unless declarations.one?

            declaration = declarations.first
            matches = request[:operations].select do |_id, operation|
              operation.is_a?(Hash) && [operation[:input_ref], *operation.fetch(:materials, []),
                                        *operation.fetch(:outputs, {}).values.map { |row| row[:reference] }].include?(declaration[:reference])
            end
            [declaration, matches.keys.first.to_s] if matches.one?
          end

          def retained_assessment_status(**)
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return { success: false, reason: workspace[:error], count: nil, records: [] } unless workspace[:success]

            require 'legion/extensions/mind_growth/helpers/contract_preparation'

            Legion::Extensions::MindGrowth::Helpers::ContractPreparation.new(root: workspace[:path]).assessment_records
          end

          def retained_canary_status(**)
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return { success: false, status: :held, reason: workspace[:error], generated: false } unless workspace[:success]

            require 'legion/extensions/mind_growth/helpers/canary_receipts'

            Legion::Extensions::MindGrowth::Helpers::CanaryReceipts.new.read
          end
        end
      end
    end
  end
end
