# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/assessment_input'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module ProjectUseReceipts
          private

          def use_effect(custody:, operation_id:, operation:, **)
            read = custody[:owner].effect(scope_ref: custody[:original][:scope_ref], operation_id: operation_id, task_context: custody[:task_context])
            return unless read[:success] && read[:state].to_s == 'completed'

            receipt = read[:receipt]
            payload = receipt.is_a?(Hash) && receipt[:payload]
            return unless payload.is_a?(Hash) && receipt[:reference] == operation[:effect_receipt_ref]

            schema = Legion::Extensions::Developer::Helpers::ProjectSchema
            return unless schema.digest(bytes: schema.bytes(value: payload)) == receipt[:digest]
            return unless use_identity?(value: payload[:request], original: custody[:original])
            return unless payload[:action] == operation[:action] && payload[:destination] == operation[:destination]
            return unless payload.dig(:input, :reference) == operation[:input_ref] && use_checksum?(value: payload.dig(:input, :digest))
            return unless payload.dig(:effect, :task_id).is_a?(Integer) && payload[:effect][:task_id].positive?

            receipt
          end

          def use_record(custody:, operation_id:, reference:, checksum:, role:, **)
            return unless reference.is_a?(String) && use_checksum?(value: checksum)

            material = custody[:owner].read_material(scope_ref: custody[:original][:scope_ref], operation_id: operation_id,
                                                     reference: reference, digest: checksum, role: role, task_context: custody[:task_context])
            return unless material[:success] && material[:material].is_a?(String)

            bytes = material[:material]
            return unless Digest::SHA256.hexdigest(bytes) == checksum

            limits = settings[:assessment_limits]
            record = Legion::Extensions::MindGrowth::Helpers::AssessmentInput.decode(bytes: bytes, max_bytes: limits[:result_bytes],
                                                                                     max_depth: limits[:json_depth])
            record if record.is_a?(Hash)
          end

          def use_assignment(custody:, operation_id:, operation:, effect:, **)
            record = use_record(custody: custody, operation_id: operation_id, reference: operation[:input_ref],
                                checksum: effect.dig(:payload, :input, :digest), role: 'assignment')
            record if record && use_identity?(value: record, original: custody[:original]) && record[:operation_id] == operation_id &&
                      record[:action] == operation[:action] && record[:destination] == operation[:destination]
          end

          def use_identity?(value:, original:, **)
            value.is_a?(Hash) && original.slice(:project_ref, :request_ref, :request_revision, :request_digest).all? { |key, item| value[key] == item }
          end

          def use_checksum?(value:, **)
            value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
          end

          def selected_use_descriptor(**)
            adoption = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new
            ready = adoption.load_selected
            return unless ready[:success] && ready[:descriptor_ready] == true

            snapshot = adoption.snapshot(reference: ready[:reference], current: true)
            ready[:execution_descriptor] if snapshot && snapshot[:reference] == ready[:reference]
          end

          def authenticated_use_observation(envelope:, descriptor:, assignment:, **)
            return unless envelope.is_a?(Hash) && envelope[:success] == true && envelope[:status].to_s == 'observed'

            observation = envelope[:observation]
            execution = envelope[:execution]
            return unless use_execution_matches?(observation: observation, execution: execution, descriptor: descriptor)
            return unless observation[:unchanged] == true && observation[:input_digest] == assignment[:public_input_digest]

            source = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: descriptor[:manifest])
            return unless source.valid?(limits: descriptor[:limits], adapter: descriptor.dig(:runtime, :adapter))
            return unless source.source_set_digest == descriptor[:source_set_digest]
            return unless use_invocation_matches?(observation: observation, execution: execution, source: source, descriptor: descriptor)
            return unless use_output_matches?(observation: observation, execution: execution)

            observation
          end

          def use_execution_matches?(observation:, execution:, descriptor:, **)
            observation.is_a?(Hash) && execution.is_a?(Hash) && observation[:execution] == execution &&
              execution[:started] == true && execution[:terminal] == true && execution[:exit_code].is_a?(Integer) &&
              execution[:exit_code].zero? && execution[:signal].nil? && execution[:start_id].is_a?(String) &&
              !execution[:start_id].empty? && execution[:runtime] == descriptor[:runtime] && execution[:limits] == descriptor[:execution_limits]
          end

          def use_invocation_matches?(observation:, execution:, source:, descriptor:, **)
            expected = { schema_version: 1, implementation_digest: source.implementation_digest(runtime: descriptor[:runtime]),
                         source_set_digest: source.source_set_digest, entry: descriptor[:manifest][:entry], receiver: descriptor[:manifest][:receiver],
                         method: descriptor[:manifest][:method], calling_convention: descriptor[:manifest][:calling_convention],
                         input_digest: observation[:input_digest] }
            expected.all? { |key, value| observation[key] == value } && execution[:invocation] == expected &&
              Legion::Extensions::Exec::Helpers::SourceManifest.digest(value: observation.except(:observation_digest)) == observation[:observation_digest]
          end

          def use_output_matches?(observation:, execution:, **)
            output = observation[:output]
            return false unless output.is_a?(String) && output.encoding == Encoding::UTF_8 && output.valid_encoding?
            return false unless Digest::SHA256.hexdigest(output) == observation[:raw_string_sha256]

            bytes = Base64.strict_decode64(execution[:stdout_base64].to_s)
            decoder = Legion::Extensions::Exec::Helpers::StrictJson.new(bytes: bytes)
            raw = decoder.call
            raw.is_a?(Hash) && raw[:unchanged] == true && raw[:output] == output &&
              Digest::SHA256.hexdigest(decoder.members.fetch(:output)) == observation[:output_digest]
          rescue ArgumentError, Legion::Extensions::Exec::Helpers::StrictJson::Invalid => e
            handle_exception(e, level: :warn, operation: :read_project_use_output)
            false
          end
        end
      end
    end
  end
end
