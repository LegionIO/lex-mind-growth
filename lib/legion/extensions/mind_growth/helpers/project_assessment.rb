# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/project_custody'
require 'legion/extensions/mind_growth/helpers/managed_handoff'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module ProjectAssessment
          include Legion::Extensions::MindGrowth::Helpers::ProjectCustody
          include Legion::Extensions::MindGrowth::Helpers::ManagedHandoff

          MANAGED_REQUEST_KEYS = %i[project_ref request_ref request_revision request_digest scope_ref operation_id].freeze

          private

          def run_retained_managed_observation(trace:, legacy:, **)
            return unless legacy.except(:force).values.all?(&:nil?) && legacy[:force] == false
            return if independent_growth_request?
            return unless Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.assessment_references?(root: settings[:base_path])
            return failure(trace, :disabled) unless settings[:enabled] == true
            return failure(trace, :shutting_down) if Legion::Settings.dig(:client, :shutting_down)

            assessments = retained_assessment_status
            return failure(trace, assessments[:reason] || :evidence_unavailable) unless assessments[:success] == true

            observed = managed_assessment_status(records: assessments[:records])
            trace[:steps] << { step: :managed_observation, result: observed }
            trace[:completed_at] = Time.now.utc
            { success: observed[:success], status: observed[:success] ? :recorded : :held, managed_requests: observed, trace: trace }
          end

          def independent_growth_request?(**)
            settings[:canary] || settings.dig(:local_verification, :enrollment) || settings.dig(:contract_preparation, :route) ||
              approved_build_requested? || local_rollback_requested? || local_verification_requested?
          end

          def run_managed_cycle(trace:, project_ref:, request_ref:, legacy:, **)
            return failure(trace, :managed_request_pair_only) unless legacy.except(:force).values.all?(&:nil?) && legacy[:force] == false

            observed = observe_existing_managed_cycle(trace: trace, project_ref: project_ref, request_ref: request_ref)
            return observed if observed

            run_contract_intake(trace: trace, growth: settings, project_ref: project_ref, request_ref: request_ref)
          end

          def observe_existing_managed_cycle(trace:, project_ref:, request_ref:, **)
            return failure(trace, :disabled) unless settings[:enabled] == true

            reader = developer_status_reader
            return unless reader

            custody = resolve_project_custody(project_ref: project_ref, request_ref: request_ref)
            return failure(trace, custody[:reason]) unless custody[:success]

            status = reader.read(project_ref: project_ref, request_ref: request_ref, task_context: custody[:task_context])
            return failure(trace, :developer_status_unavailable) unless status.is_a?(Hash)
            return if status[:success] == false && status[:reason] == :submission_unavailable
            return failure(trace, status[:reason] || :developer_status_unavailable) unless status[:success] == true
            return failure(trace, :developer_status_mismatch) unless managed_binding_matches?(value: status, binding: custody[:original])
            return if managed_current_origin?(status: status)

            binding = managed_observation_binding(custody: custody, status: status)
            return failure(trace, :developer_status_mismatch) unless binding

            observed = reconcile_managed_root(status: status, binding: binding)
            trace[:steps] << { step: :managed_observation, result: observed }
            trace[:completed_at] = Time.now.utc
            observed.merge(trace: trace)
          end

          def managed_observation_binding(custody:, status:, **)
            original = custody[:original]
            return unless status[:root_task_id].is_a?(Integer) && status[:root_task_id].positive?

            operation = status[:operation_id]
            operation ||= original.dig(:request, :initial_assignment, :operation_id) unless status[:status].to_s == 'task.completed'
            operations = original.dig(:request, :operations)
            return unless operation.is_a?(String) && operations.is_a?(Hash) && operations.keys.one? { |key| key.to_s == operation }

            original.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref).merge(
              operation_id: operation, custody: project_custody_identity(custody: custody)
            )
          end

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

            resolve_project_custody(project_ref: project_ref, request_ref: request_ref)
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
              material_digest: material[:declaration][:sha256], material_bytes: material[:material][:material],
              custody: project_custody_identity(custody: request)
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
            return result unless %w[repair create].include?(result.dig(:assessment, :disposition))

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
            bindings = Array(records).filter_map { |record| managed_request_binding(value: record[:original_request]) }.uniq
            return { success: true, status: :empty, count: 0, records: [] } if bindings.empty?

            reader = developer_status_reader
            return { success: false, status: :held, reason: :developer_status_unavailable, count: bindings.size, records: [] } unless reader

            entries = bindings.map do |binding|
              observe_managed_request(reader: reader, binding: binding)
            end
            { success: entries.all? { |entry| entry[:success] == true }, status: :observed, count: entries.size, records: entries }
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_managed_growth_status)
            { success: false, status: :held, reason: :developer_status_unavailable, count: nil, records: [] }
          end

          def observe_managed_request(reader:, binding:, **)
            if binding.key?(:custody)
              custody = project_request_reader
              unless custody[:success] && binding[:custody] == project_custody_identity(custody: custody)
                return binding.merge(success: false, status: :held, reason: :project_custody_mismatch)
              end
            end

            status = reader.read(project_ref: binding[:project_ref], request_ref: binding[:request_ref], task_context: project_request_context)
            managed_status_projection(status: status, binding: binding)
          end

          def retained_canary_status(**)
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return { success: false, status: :held, reason: workspace[:error], generated: false } unless workspace[:success]

            require 'legion/extensions/mind_growth/helpers/canary_receipts'

            Legion::Extensions::MindGrowth::Helpers::CanaryReceipts.new.read
          end

          # Optional Developer releases before RequestStatus retain their
          # original readers; managed observation waits for this owner API.
          def developer_status_reader(**)
            return unless developer_project_request

            helpers = Legion::Extensions::Developer::Helpers
            require 'legion/extensions/developer/helpers/request_status' unless helpers.const_defined?(:RequestStatus, false)
            helpers.const_get(:RequestStatus, false)
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :load_managed_growth_status)
            nil
          end

          def submit_managed_request(original:, project_ref:, request_ref:, operation_id:, **)
            binding = managed_request_binding(value: original.merge(operation_id: operation_id))
            return managed_hold(reason: :project_custody_unavailable) unless binding

            reader = developer_status_reader
            return managed_hold(reason: :developer_status_unavailable) unless reader

            current = reader.read(project_ref: project_ref, request_ref: request_ref, task_context: project_request_context)
            return admit_managed_local_origin(binding: binding) if current[:success] == false && current[:reason] == :submission_unavailable
            return managed_hold(reason: current[:reason] || :developer_status_unavailable) unless current[:success] == true
            return managed_hold(reason: :developer_submission_mismatch) unless managed_binding_matches?(value: current, binding: binding)
            if current[:root_task_id].is_a?(Integer) && current[:root_task_id].positive? && !managed_current_origin?(status: current)
              return reconcile_managed_root(status: current, binding: binding)
            end
            return reconcile_managed_root(status: current, binding: binding) if current[:status].to_s == 'task.completed'
            return admit_managed_local_origin(binding: binding) unless project_request_context[:entry_binding].is_a?(Hash)

            managed_native_handoff(binding: binding)
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :submit_managed_growth_request)
            managed_hold(reason: :developer_submission_unavailable)
          end

          def managed_current_origin?(status:, **)
            context = project_request_context
            status[:root_task_id] == context[:task_id] && status[:entry_binding].is_a?(Hash) &&
              status[:entry_binding] == context[:entry_binding] && status[:entry_binding][:root_function_id] == context[:function_id]
          end

          def reconcile_managed_root(status:, binding:, **)
            result = managed_status_projection(status: status, binding: binding).merge(task_id: status[:root_task_id])
            return result.merge(status: :pending) unless status[:status].to_s == 'task.completed'

            assessment = status[:assessment]
            return result.merge(status: :recorded) unless assessment.is_a?(Hash)

            verification = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.import_assessment(
              project_ref: binding[:project_ref], request_ref: binding[:request_ref],
              assessment_ref: assessment[:reference], assessment_digest: assessment[:digest]
            )
            observed = result.merge(status: :recorded, verification: verification)
            adoption = select_managed_qualification(verification: verification)
            adoption ? observed.merge(adoption: adoption) : observed
          end

          def select_managed_qualification(verification:, **)
            policy = settings[:local_adoption]
            return unless verification[:qualified] == true && policy[:enabled] == true && policy[:mode] == 'explicit'
            return unless policy[:verification_id] == verification[:verification_id]

            adoption = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new
            selected = adoption.pending_selection
            return { success: false, status: :held, reason: :explicit_reselection_required } if selected[:rolled_back_from]

            adoption.select(verification_id: verification[:verification_id])
          end

          def managed_status_projection(status:, binding:, **)
            return binding.merge(success: false, status: :held, reason: :developer_status_unavailable) unless status.is_a?(Hash) && status[:success] == true
            unless managed_binding_matches?(value: status, binding: binding)
              return binding.merge(success: false, status: :held, reason: :developer_status_mismatch)
            end

            status.slice(:success, :status, :receipt_ref, :receipt_digest, :outcome, :reason, :result, :effect, :assessment,
                         :root_task_id, :root_status, :graph_revision, :entry_binding).merge(
                           binding
                         ).merge(result_binding: status.slice(:scope_ref, :operation_id, :input_ref, :input_digest))
          end

          def managed_request_binding(value:, **)
            return unless managed_request_shape?(value: value)
            return unless managed_request_identifiers?(value: value)
            return unless managed_request_revision?(value: value)

            value.slice(*MANAGED_REQUEST_KEYS, :custody)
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
            value.is_a?(Hash) && binding.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref).all? do |key, expected|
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
