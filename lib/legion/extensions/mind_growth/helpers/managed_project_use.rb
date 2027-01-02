# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/project_custody'
require 'legion/extensions/mind_growth/helpers/project_use_receipts'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Read actual source execution and the original consumer evidence. This
        # neither invokes a job nor turns a native callable return into remote
        # provider receipt or personal benefit.
        module ManagedProjectUse
          include Legion::Extensions::MindGrowth::Helpers::ProjectCustody
          include Legion::Extensions::MindGrowth::Helpers::ProjectUseReceipts

          def project_use(project_ref:, request_ref:, operation_id:, receipt_ref:, receipt_digest:, **)
            custody = resolve_project_custody(project_ref: project_ref, request_ref: request_ref)
            return project_use_unknown(reason: custody[:reason]) unless custody[:success]
            return project_use_unknown(reason: :invalid_operation_reference) unless operation_id.is_a?(String) && operation_id.bytesize.between?(1, 256)

            operation = custody[:original].dig(:request, :operations, operation_id.to_sym)
            return project_use_unknown(reason: :observation_operation_required) unless operation.is_a?(Hash) && operation[:action] == 'observe'

            require 'base64'
            require 'legion/extensions/exec/helpers/source_manifest'
            require 'legion/extensions/exec/helpers/strict_json'
            producer = project_use_producer(custody: custody, operation_id: operation_id, operation: operation,
                                            receipt_ref: receipt_ref, receipt_digest: receipt_digest)
            return producer[:result] unless producer[:observation]

            project_use_consumer(custody: custody, operation: operation, producer: producer,
                                 receipt_ref: receipt_ref, receipt_digest: receipt_digest)
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :read_managed_project_use)
            project_use_unknown(reason: :exec_observation_unavailable)
          rescue Legion::JSON::ParseError, Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected, IOError, SystemCallError, SecurityError => e
            handle_exception(e, level: :warn, operation: :read_managed_project_use)
            project_use_unknown(reason: :project_use_unavailable)
          end

          private

          def project_use_producer(custody:, operation_id:, operation:, receipt_ref:, receipt_digest:, **)
            effect = use_effect(custody: custody, operation_id: operation_id, operation: operation)
            return { result: project_use_unknown(reason: :producer_effect_unavailable) } unless effect

            acknowledgement = effect.dig(:payload, :observed_result)
            unless acknowledgement.is_a?(Hash) && acknowledgement[:success] == true &&
                   acknowledgement[:reference] == receipt_ref && acknowledgement[:digest] == receipt_digest
              return { result: project_use_unknown(reason: :producer_receipt_mismatch) }
            end

            assignment = use_assignment(custody: custody, operation_id: operation_id, operation: operation, effect: effect)
            descriptor = selected_use_descriptor
            return { result: project_use_unknown(reason: :selected_source_unavailable) } unless assignment && descriptor

            envelope = use_record(custody: custody, operation_id: operation_id, reference: receipt_ref, checksum: receipt_digest, role: 'observation')
            observation = authenticated_use_observation(envelope: envelope, descriptor: descriptor, assignment: assignment)
            return { result: project_use_unknown(reason: :producer_observation_mismatch) } unless observation

            result = { success: true, use_state: :executed, request_ref: custody[:original][:request_ref], operation_id: operation_id,
                       invocation_ref: observation[:execution][:start_id], input_digest: observation[:input_digest],
                       raw_string_sha256: observation[:raw_string_sha256], output_digest: observation[:output_digest],
                       observation_digest: observation[:observation_digest], reason: :consumer_pending }
            { result: result, effect: effect, assignment: assignment, observation: observation }
          end

          def project_use_consumer(custody:, operation:, producer:, receipt_ref:, receipt_digest:, **)
            stage = operation[:next_stage]
            return producer[:result].merge(reason: :consumer_unassigned) unless stage.is_a?(String)

            consumer = custody[:original].dig(:request, :operations, stage.to_sym)
            return producer[:result].merge(reason: :consumer_unassigned) unless consumer.is_a?(Hash) && consumer[:action] == 'construct'

            effect = use_effect(custody: custody, operation_id: stage, operation: consumer)
            return producer[:result] unless effect

            assignment = use_assignment(custody: custody, operation_id: stage, operation: consumer, effect: effect)
            unless assignment && assignment[:predecessor_effect_ref] == producer[:effect][:reference] &&
                   assignment[:predecessor_effect_digest] == producer[:effect][:digest]
              return producer[:result].merge(reason: :consumer_predecessor_mismatch)
            end

            project_use_context(custody: custody, operation_id: stage, assignment: assignment, effect: effect, producer: producer,
                                receipt_ref: receipt_ref, receipt_digest: receipt_digest)
          end

          def project_use_context(custody:, operation_id:, assignment:, effect:, producer:, receipt_ref:, receipt_digest:, **)
            acknowledgement = effect.dig(:payload, :observed_result)
            return producer[:result].merge(reason: :consumer_receipt_unavailable) unless acknowledgement.is_a?(Hash)

            candidate = use_record(custody: custody, operation_id: operation_id, reference: acknowledgement[:reference],
                                   checksum: acknowledgement[:digest], role: 'candidate')
            return producer[:result].merge(reason: :consumer_receipt_unavailable) unless candidate && use_identity?(value:    candidate,
                                                                                                                    original: custody[:original])

            reference, checksum = candidate.values_at(:consumed_context_ref, :consumed_context_digest)
            context = use_record(custody: custody, operation_id: operation_id, reference: reference, checksum: checksum, role: 'consumed_context')
            return producer[:result].merge(reason: :consumer_receipt_unavailable) unless context && use_identity?(value: context, original: custody[:original])

            evidence = context[:consumption]
            result = producer[:result].merge(consumer_receipt_ref: reference, consumer_receipt_digest: checksum)
            return result.merge(reason: :cache_replay_no_fresh_use) if evidence.is_a?(Hash) && evidence.dig(:effective_input, :outcome).to_s == 'cache_replay'
            unless matched_project_context?(assignment: assignment, consumption: evidence, producer: producer, reference: receipt_ref, checksum: receipt_digest)
              return result.merge(reason: :consumer_context_unverified)
            end

            # Current chat evidence authenticates matching at the native callable
            # only. It supplies neither positive transport submission nor deployed
            # adapter conformance, so stronger consumed/measured credit stays held.
            result.merge(reason: :native_input_match_submission_unknown)
          end

          def matched_project_context?(assignment:, consumption:, producer:, reference:, checksum:, **)
            return false unless consumption.is_a?(Hash) && consumption[:effective_input].is_a?(Hash)
            return false unless consumption[:effective_input][:outcome].to_s == 'callable_completed'

            items = assignment.dig(:context, :items)
            ranges = consumption.dig(:effective_input, :ranges)
            return false unless items.is_a?(Array) && ranges.is_a?(Array)

            items.any? do |item|
              next false unless project_context_item_matches?(item: item, producer: producer, reference: reference, checksum: checksum)
              next false unless Array(consumption[:items]).include?(item)
              next false unless project_native_input_identity?(evidence: consumption[:effective_input])

              field = consumption[:effective_input][:field]
              ranges.any? do |range|
                project_input_range?(range: range, item: item, field: field)
              end
            end
          end

          def project_input_range?(range:, item:, field:, **)
            range.is_a?(Hash) && range[:path] == item[:label] && range[:sha256] == item[:digest] && range[:length] == item[:byte_length] &&
              range[:final_start].is_a?(Integer) && range[:final_start] >= 0 && range[:final_start] + range[:length] <= field[:bytes]
          end

          def project_context_item_matches?(item:, producer:, reference:, checksum:, **)
            return false unless item.is_a?(Hash) && item[:lineage].is_a?(Hash)

            raw = producer[:effect].dig(:payload, :observed_result, :context_output)
            unless raw.is_a?(Hash) && raw[:reference] == item[:reference] && raw[:digest] == item[:digest] && raw[:byte_length] == item[:byte_length]
              return false
            end

            observation = producer[:observation]
            expected = {
              producer: 'Legion::Extensions::Developer::Build::Runners::Construction.observe',
              task_id: producer[:effect].dig(:payload, :effect, :task_id),
              input_ref: producer[:assignment][:public_input_ref], input_digest: producer[:assignment][:public_input_digest],
              output_ref: raw[:reference], output_digest: raw[:digest], observation_ref: reference, observation_digest: checksum,
              raw_string_sha256: observation[:raw_string_sha256], serialized_output_digest: observation[:output_digest],
              source_set_digest: observation[:source_set_digest], implementation_digest: observation[:implementation_digest],
              execution_ref: observation.dig(:execution, :start_id)
            }
            expected.all? { |key, value| item[:lineage][key] == value } && item[:digest] == observation[:raw_string_sha256]
          end

          def project_native_input_identity?(evidence:, **)
            field = evidence[:field]
            %i[request_id execution_id].all? { |key| evidence[key].is_a?(String) && !evidence[key].empty? } &&
              %i[attempt tool_round].all? { |key| evidence[key].is_a?(Integer) && evidence[key] >= 0 } &&
              field.is_a?(Hash) && field[:path].is_a?(Array) && field[:encoding] == 'UTF-8' &&
              field[:bytes].is_a?(Integer) && field[:bytes].positive? && use_checksum?(value: field[:sha256])
          end

          def project_use_unknown(reason:, **)
            { success: false, use_state: :unknown, reason: reason }
          end
        end
      end
    end
  end
end
