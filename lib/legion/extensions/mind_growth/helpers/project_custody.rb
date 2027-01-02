# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Read original Developer custody with the authentic current context.
        # No caller flag can select a different owner or manufacture a tenant.
        module ProjectCustody
          private

          # This distinguishes an existing native project job from independent
          # legacy calls. No business keyword or caller flag supplies this proof.
          def managed_project_effect_boundary(**)
            return unless defined?(Legion::Context) && Legion::Context.respond_to?(:current_task_context)

            context = project_request_context
            original = context[:entry_binding]
            return unless original.is_a?(Hash) && original[:scope_kind].to_s == 'project'
            unless defined?(Legion::Runner::Status) && Legion::Runner::Status.respond_to?(:verified_entry_binding)
              return { success: false, status: :held, reason: :project_origin_unavailable }
            end

            binding = Legion::Runner::Status.verified_entry_binding(task_context: context)
            return { success: false, status: :held, reason: :project_origin_unavailable } unless binding.is_a?(Hash) && binding == original

            operation = project_origin_operation(function_id: binding[:root_function_id])
            return { success: false, status: :held, reason: :project_origin_unavailable } unless operation

            owner = project_origin_owner(operation: operation)
            return { success: false, status: :held, reason: :project_origin_unavailable } if owner == :unknown
            return unless owner == 'Legion::Extensions::Developer::Helpers::ProjectRequest'

            { success: false, status: :held, reason: :shared_construction_required }
          end

          def project_origin_operation(function_id:, **)
            return unless Legion::Extensions.const_defined?(:Catalog, false) && Legion::Extensions::Catalog.const_defined?(:Registry, false)

            snapshot = Legion::Extensions::Catalog::Registry.operation_snapshot(scope: { kind: 'local' })
            return unless snapshot.is_a?(Hash) && snapshot[:operations].is_a?(Array)

            matches = snapshot[:operations].select do |operation|
              operation[:function_id] == function_id && operation.dig(:availability, :registered) == true &&
                operation.dig(:native_destination, :verified) == true
            end
            matches.first if matches.one?
          end

          def project_origin_owner(operation:, **)
            declaration = operation[:entry_binding]
            return if declaration.nil?
            return :unknown unless declaration.is_a?(Hash)
            return unless declaration.key?(:origin_resolver)

            resolver = declaration[:origin_resolver]
            return :unknown unless resolver.is_a?(Hash) && resolver[:owner].is_a?(String) && !resolver[:owner].empty?

            resolver[:owner]
          end

          def resolve_project_custody(project_ref:, request_ref:, **)
            return { success: false, reason: :project_request_pair_required } if [project_ref, request_ref].any?(&:nil?)

            reader = project_request_reader
            return reader unless reader[:success]

            original = reader[:owner].resolve_request(project_ref: project_ref, request_ref: request_ref, task_context: reader[:task_context])
            return { success: false, reason: original[:reason] || :project_custody_unavailable } unless original[:success]
            return { success: false, reason: :project_custody_mismatch } unless original[:project_ref] == project_ref && original[:request_ref] == request_ref

            reader.merge(original: original, project_ref: project_ref, request_ref: request_ref)
          end

          def project_request_reader(**)
            context = project_request_context
            if local_project_context?(context: context)
              owner = developer_local_project_request
              unless owner.respond_to?(:local_candidate?) && owner.local_candidate?(task_context: context) &&
                     owner.respond_to?(:local?) && owner.local?(task_context: context)
                return { success: false, reason: :local_project_custody_unavailable }
              end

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

          def project_custody_identity(custody:, **)
            context = custody[:task_context]
            return { kind: 'fleet', tenant_id: context[:tenant_id] } if custody[:custody] == :fleet

            { kind: 'local', principal_id: context[:principal_id], principal_type: context[:principal_type].to_s,
              principal_source: context[:principal_source].to_s }
          end

          def local_project_context?(context:, **)
            return false unless context.is_a?(Hash) && context[:tenant_id].nil?
            return true if %i[entry_binding relationship_id chain_id parent_id master_id].all? { |key| context[key].nil? }

            # The existing Developer owner authenticates its complete native
            # bound-LOCAL contract. Never remove lineage or copy an API context
            # to make a chain look like an unbound local request.
            owner = developer_local_project_request
            owner&.bound_local_operation?(task_context: context) == true
          end

          def fleet_project_context?(context:, **)
            context.is_a?(Hash) && context[:tenant_id].is_a?(String) && !context[:tenant_id].strip.empty?
          end

          def developer_project_request(**)
            return unless Legion::Extensions.const_defined?(:Developer, false)

            developer = Legion::Extensions.const_get(:Developer, false)
            return unless developer.const_defined?(:Helpers, false)

            helpers = developer.const_get(:Helpers, false)
            helpers.const_get(:ProjectRequest, false) if helpers.const_defined?(:ProjectRequest, false)
          end

          def developer_local_project_request(**)
            return unless developer_project_request

            helpers = Legion::Extensions::Developer::Helpers
            require 'legion/extensions/developer/helpers/local_project_request' unless helpers.const_defined?(:LocalProjectRequest, false)
            helpers.const_get(:LocalProjectRequest, false)
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :load_local_project_request)
            nil
          end
        end
      end
    end
  end
end
