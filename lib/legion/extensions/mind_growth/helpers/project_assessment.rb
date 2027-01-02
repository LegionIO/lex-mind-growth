# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module ProjectAssessment
          MANAGED_REQUEST_KEYS = %i[project_ref request_ref request_revision request_digest scope_ref operation_id].freeze

          private

          def run_project_assessment(trace:, project_ref:, request_ref:, **)
            require 'legion/extensions/mind_growth/helpers/contract_preparation'
            request = project_assessment_request(project_ref: project_ref, request_ref: request_ref)
            return failure(trace, request[:reason]) unless request[:success]

            material = project_technical_need(request: request)
            return failure(trace, material[:reason]) unless material[:success]

            prepared = project_demand_assessment(request: request, material: material, trace: trace)
            return failure(trace, prepared[:reason]) unless prepared[:success]

            project_assessment_response(request: request, material: material, prepared: prepared, trace: trace)
          rescue Legion::JSON::ParseError, Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_project_technical_need)
            failure(trace, :evidence_unavailable)
          end

          def project_assessment_request(project_ref:, request_ref:, **)
            return { success: false, reason: :project_request_pair_required } if [project_ref, request_ref].any?(&:nil?)
            return { success: false, reason: :disabled } unless settings[:enabled] == true
            return { success: false, reason: :project_custody_unavailable } unless assessment_owners_available?

            reader = project_request_reader
            return { success: false, reason: reader[:reason] } unless reader[:success]

            owner = reader[:owner]
            original = owner.resolve_request(project_ref: project_ref, request_ref: request_ref, task_context: reader[:task_context])
            return { success: false, reason: original[:reason] || :project_custody_unavailable } unless original[:success]

            { success: true, owner: owner, original: original, project_ref: project_ref, request_ref: request_ref,
              task_context: reader[:task_context], custody: reader[:custody] }
          end

          def project_technical_need(request:, **)
            declaration, operation_id = technical_need_material(original: request[:original])
            return { success: false, reason: :technical_need_material_required } unless declaration && operation_id

            material = request[:owner].read_material(
              scope_ref:    request[:original][:scope_ref],
              operation_id: operation_id,
              reference:    declaration[:reference],
              digest:       declaration[:sha256],
              role:         'technical_need',
              task_context: request[:task_context]
            )
            return { success: false, reason: material[:reason] || :evidence_unavailable } unless material[:success]

            need = decode_technical_need(bytes: material[:material])
            return { success: false, reason: :project_scope_mismatch } unless scoped_technical_need?(need: need, original: request[:original])

            { success: true, declaration: declaration, operation_id: operation_id, material: material, need: need }
          end

          def project_demand_assessment(request:, material:, trace:, **)
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return { success: false, reason: workspace[:error] } unless workspace[:success]

            preparation = Legion::Extensions::MindGrowth::Helpers::ContractPreparation.new(root: workspace[:path])
            snapshot = preparation.inventory_for_request(request: material[:need])
            return { success: false, reason: snapshot[:reason] } unless snapshot[:success]

            binding = request[:original].slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref).merge(
              operation_id: material[:operation_id], material_ref: material[:declaration][:reference],
              material_digest: material[:declaration][:sha256], material_bytes: material[:material][:material]
            )
            prepared = prepare_growth_candidates(preparation: preparation, candidates: [], contracts: [], dispositions: {}, retained_parents: [], trace: trace,
                                                 request: material[:need], inventory: snapshot[:inventory], original_request: binding)
            { success: true, prepared: prepared }
          end

          def project_assessment_response(request:, material:, prepared:, trace:, **)
            original = request[:original]
            result = { success: prepared[:prepared][:success], status: :recorded, assessment: prepared[:prepared][:assessment],
                       project_ref: request[:project_ref], request_ref: request[:request_ref], request_revision: original[:request_revision],
                       request_digest: original[:request_digest], trace: trace }
            return result unless result.dig(:assessment, :status) == 'assessed'

            admission = submit_managed_request(original: original, project_ref: request[:project_ref], request_ref: request[:request_ref],
                                               operation_id: material[:operation_id])
            admission[:success] == true ? result.merge(admission) : result.merge(success: false, status: :held, reason: admission[:reason])
          end

          def decode_technical_need(bytes:, **)
            limits = settings[:assessment_limits]
            Legion::Extensions::MindGrowth::Helpers::AssessmentInput.decode(bytes: bytes, max_bytes: limits[:request_bytes], max_depth: limits[:json_depth])
          end

          def assessment_owners_available?(**)
            !developer_project_request.nil? && Legion::Extensions.const_defined?(:Catalog, false) &&
              Legion::Extensions::Catalog.const_defined?(:Registry, false)
          end

          def project_request_reader(**)
            context = project_request_context
            if local_project_context?(context: context)
              owner = developer_local_project_request
              unless owner.respond_to?(:local_candidate?) && owner.local_candidate?(task_context: context)
                return { success: false,
                         reason:  :local_project_custody_unavailable }
              end
              return { success: false, reason: :local_project_custody_unavailable } unless owner.respond_to?(:local?) && owner.local?(task_context: context)

              return { success: true, owner: owner, task_context: context, custody: :local }
            end

            return { success: false, reason: :tenant_scope_unavailable } unless fleet_project_context?(context: context)

            owner = developer_project_request
            return { success: false, reason: :project_custody_unavailable } unless owner

            { success: true, owner: owner, task_context: context, custody: :fleet }
          end

          def project_request_context(**)
            context = Legion::Context.current_task_context if defined?(Legion::Context)
            context.is_a?(Hash) ? context : {}
          end

          def local_project_context?(context:, **)
            context.is_a?(Hash) && context[:tenant_id].nil? &&
              %i[entry_binding relationship_id chain_id parent_id master_id].all? { |key| context[key].nil? }
          end

          def fleet_project_context?(context:, **)
            context.is_a?(Hash) && context[:tenant_id].is_a?(String) && !context[:tenant_id].strip.empty?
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

          def managed_assessment_status(records:, **)
            bindings = Array(records).filter_map { |record| managed_request_binding(value: record[:original_request]) }
            return { success: true, status: :empty, count: 0, records: [] } if bindings.empty?

            requests = developer_requests_runner
            return { success: false, status: :held, reason: :developer_requests_unavailable, count: bindings.size, records: [] } unless requests

            entries = bindings.map do |binding|
              status = requests.status(project_ref: binding[:project_ref], request_ref: binding[:request_ref])
              managed_status_projection(status: status, binding: binding)
            end
            { success: entries.all? { |entry| entry[:success] == true }, status: :observed, count: entries.size, records: entries }
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_managed_growth_status)
            { success: false, status: :held, reason: :developer_status_unavailable, count: nil, records: [] }
          end

          def retained_canary_status(**)
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return { success: false, status: :held, reason: workspace[:error], generated: false } unless workspace[:success]

            require 'legion/extensions/mind_growth/helpers/canary_receipts'

            Legion::Extensions::MindGrowth::Helpers::CanaryReceipts.new.read
          end

          def developer_project_request(**)
            return unless Legion::Extensions.const_defined?(:Developer, false)

            developer = Legion::Extensions.const_get(:Developer, false)
            return unless developer.const_defined?(:Helpers, false)

            helpers = developer.const_get(:Helpers, false)
            helpers.const_get(:ProjectRequest, false) if helpers.const_defined?(:ProjectRequest, false)
          end

          def developer_local_project_request(**)
            return unless Legion::Extensions.const_defined?(:Developer, false)

            developer = Legion::Extensions.const_get(:Developer, false)
            return unless developer.const_defined?(:Helpers, false)

            helpers = developer.const_get(:Helpers, false)
            require 'legion/extensions/developer/helpers/local_project_request' unless helpers.const_defined?(:LocalProjectRequest, false)
            helpers.const_get(:LocalProjectRequest, false) if helpers.const_defined?(:LocalProjectRequest, false)
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :load_local_project_request)
            nil
          end

          def developer_requests_runner(**)
            return unless Legion::Extensions.const_defined?(:Developer, false)

            developer = Legion::Extensions.const_get(:Developer, false)
            return unless developer.const_defined?(:Runners, false)

            runners = developer.const_get(:Runners, false)
            runners.const_get(:Requests, false) if runners.const_defined?(:Requests, false)
          end

          def submit_managed_request(original:, project_ref:, request_ref:, operation_id:, **)
            binding = managed_request_binding(value: original.merge(operation_id: operation_id))
            return managed_hold(reason: :project_custody_unavailable) unless binding

            requests = developer_requests_runner
            return managed_hold(reason: :developer_requests_unavailable) unless requests

            submitted = requests.submit(project_ref: project_ref, request_ref: request_ref)
            managed_submission_projection(submitted: submitted, binding: binding)
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :submit_managed_growth_request)
            managed_hold(reason: :developer_submission_unavailable)
          end

          def managed_submission_projection(submitted:, binding:, **)
            return managed_hold(reason: :developer_submission_unavailable) unless submitted.is_a?(Hash) && submitted[:success] == true
            return managed_hold(reason: :developer_submission_mismatch) unless managed_binding_matches?(value: submitted, binding: binding)
            return managed_hold(reason: :developer_submission_unavailable) unless %w[accepted pending].include?(submitted[:status].to_s)
            return managed_hold(reason: :developer_task_missing) unless submitted[:task_id].is_a?(Integer) && submitted[:task_id].positive?

            submitted.slice(:success, :status, :project_ref, :request_ref, :request_revision, :task_id, :reason).merge(operation_id: binding[:operation_id])
          end

          def managed_status_projection(status:, binding:, **)
            return binding.merge(success: false, status: :held, reason: :developer_status_unavailable) unless status.is_a?(Hash) && status[:success] == true
            unless managed_binding_matches?(value: status, binding: binding)
              return binding.merge(success: false, status: :held, reason: :developer_status_mismatch)
            end

            status.slice(:success, :status, :receipt_ref, :receipt_digest, :outcome, :reason).merge(binding)
          end

          def managed_request_binding(value:, **)
            return unless managed_request_shape?(value: value)
            return unless managed_request_identifiers?(value: value)
            return unless managed_request_revision?(value: value)

            value.slice(*MANAGED_REQUEST_KEYS)
          end

          def managed_request_shape?(value:, **)
            value.is_a?(Hash) && MANAGED_REQUEST_KEYS.all? { |key| value.key?(key) }
          end

          def managed_request_identifiers?(value:, **)
            %i[project_ref request_ref scope_ref operation_id].all? do |key|
              value[key].is_a?(String) && !value[key].empty?
            end
          end

          def managed_request_revision?(value:, **)
            value[:request_revision].is_a?(Integer) && value[:request_revision].positive? &&
              value[:request_digest].is_a?(String) && value[:request_digest].match?(/\A[0-9a-f]{64}\z/)
          end

          def managed_binding_matches?(value:, binding:, **)
            value.is_a?(Hash) && binding.slice(:project_ref, :request_ref, :request_revision, :request_digest).all? do |key, expected|
              value[key] == expected
            end
          end

          def managed_hold(reason:, **)
            { success: false, status: :held, reason: reason }
          end
        end
      end
    end
  end
end
