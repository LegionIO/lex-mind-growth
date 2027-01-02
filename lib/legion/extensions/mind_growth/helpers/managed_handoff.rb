# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Describe the already installed native successor. Tasker alone creates
        # and delivers the next job after the tracked Growth invocation returns.
        module ManagedHandoff
          private

          def admit_managed_local_origin(binding:, **)
            custody = project_request_reader
            return managed_hold(reason: :managed_origin_required) unless custody[:success] && custody[:custody] == :local

            owner = custody[:owner]
            saved = owner.saved_origin(project_ref: binding[:project_ref], request_ref: binding[:request_ref], task_context: custody[:task_context])
            return managed_hold(reason: saved[:reason] || :managed_origin_unavailable) unless saved[:success]

            origin = saved.slice(:invocation_ref, :invocation_digest)
            unless origin[:invocation_ref].is_a?(Integer) && origin[:invocation_ref].positive? && origin[:invocation_digest] == binding[:request_digest]
              return managed_hold(reason: :managed_origin_unavailable)
            end

            require 'legion/ingress'
            return recover_managed_local_origin(binding: binding, origin: origin, saved: saved) if saved[:association]

            args = binding.slice(:project_ref, :request_ref)
            prepared = Legion::Ingress.prepare_admitted_local_root(args: args, source: 'owner', origin: origin)
            return managed_hold(reason: prepared[:reason] || :managed_origin_unavailable) unless prepared[:success]
            return managed_hold(reason: :managed_origin_mismatch) unless prepared[:root_function_id] == custody[:task_context][:function_id]

            frozen = owner.freeze_origin(invocation_ref: origin[:invocation_ref], invocation_digest: origin[:invocation_digest],
                                         function_id: prepared[:root_function_id], args: args, idempotency_key: prepared[:idempotency_key],
                                         entry_binding: prepared[:entry_binding], task_context: custody[:task_context])
            return managed_hold(reason: frozen[:reason] || :managed_origin_unavailable) unless frozen[:success]

            submit_managed_local_origin(binding: binding, origin: origin, function_id: prepared[:root_function_id])
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :admit_managed_growth_origin)
            managed_hold(reason: :managed_origin_unavailable)
          end

          def recover_managed_local_origin(binding:, origin:, saved:, **)
            association = saved[:association]
            context = project_request_context
            unless association[:function_id] == context[:function_id] && association[:args] == binding.slice(:project_ref, :request_ref)
              return managed_hold(reason: :managed_origin_owned_elsewhere)
            end

            submit_managed_local_origin(binding: binding, origin: origin, function_id: association[:function_id])
          end

          def submit_managed_local_origin(binding:, origin:, function_id:, **)
            submitted = Legion::Ingress.submit_admitted_local_root(function_id: function_id, args: binding.slice(:project_ref, :request_ref),
                                                                   source: 'owner', origin: origin)
            unless submitted[:success] && submitted[:task_id].is_a?(Integer) && submitted[:task_id].positive?
              return managed_hold(reason: submitted[:reason] || :managed_origin_unavailable)
            end

            binding.merge(success: true, status: :pending, task_id: submitted[:task_id], reason: :native_origin_pending)
          end

          def managed_native_handoff(binding:, **)
            context = project_request_context
            return managed_hold(reason: :managed_origin_required) unless managed_origin_context?(context: context, request: binding)

            target = managed_requests_destination
            return managed_hold(reason: :developer_destination_unavailable) unless target

            require 'legion/extensions/tasker/runners/task_manager'
            proof = Legion::Extensions::Tasker::Runners::TaskManager.next_assignment(task_id: context[:task_id], function_id: target[:function_id])
            return managed_hold(reason: :managed_relationship_unavailable) unless managed_handoff_proof?(proof: proof, context: context, target: target)
            return managed_hold(reason: :developer_destination_changed) unless managed_requests_destination == target

            binding.merge(success: true, status: :pending, task_id: context[:task_id],
                          next: binding.slice(:project_ref, :request_ref), reason: :native_relationship_pending)
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :read_managed_growth_handoff)
            managed_hold(reason: :managed_relationship_unavailable)
          end

          def managed_origin_context?(context:, request:, **)
            binding = context[:entry_binding]
            context[:task_id].is_a?(Integer) && context[:task_id].positive? && context[:function_id].is_a?(Integer) &&
              context[:chain_id].is_a?(Integer) && binding.is_a?(Hash) && binding[:chain_id] == context[:chain_id] &&
              binding[:root_function_id] == context[:function_id] && binding[:graph_revision].is_a?(String) &&
              %i[scope_ref request_revision request_digest].all? { |key| binding[key] == request[key] }
          end

          def managed_requests_destination(**)
            return unless Legion::Extensions.const_defined?(:Catalog, false) && Legion::Extensions::Catalog.const_defined?(:Registry, false)

            snapshot = Legion::Extensions::Catalog::Registry.operation_snapshot(scope: { kind: 'owner', owner: 'lex-developer' })
            return unless snapshot.is_a?(Hash) && snapshot[:version] == 1 && snapshot[:operations].is_a?(Array)

            matches = snapshot[:operations].select do |operation|
              operation[:runner_class].to_s == 'Legion::Extensions::Developer::Runners::Requests' && operation[:function] == 'submit' &&
                operation[:function_id].is_a?(Integer) && operation[:function_id].positive? &&
                operation.dig(:availability, :registered) == true && operation.dig(:availability, :dispatchable) == true &&
                operation.dig(:native_destination, :verified) == true
            end
            matches.first if matches.one?
          end

          def managed_handoff_proof?(proof:, context:, target:, **)
            return false unless proof.is_a?(Hash) && proof[:success] == true

            binding = context[:entry_binding]
            relationship = proof[:relationship]
            proof[:task_id] == context[:task_id] && proof[:tenant_id] == context[:tenant_id] && proof[:chain_id] == context[:chain_id] &&
              proof[:entry_binding] == binding && proof[:graph_revision] == binding[:graph_revision] && relationship.is_a?(Hash) &&
              relationship[:trigger_id] == context[:function_id] && relationship[:action_id] == target[:function_id] &&
              relationship[:engine] == 'jsonpath' && relationship[:transformation] == '$.results.next'
          end
        end
      end
    end
  end
end
