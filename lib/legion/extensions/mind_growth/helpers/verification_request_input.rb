# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
require 'legion/extensions/mind_growth/helpers/permitted_local_context'
require 'legion/extensions/mind_growth/helpers/rejected_repair_history'
require 'legion/extensions/mind_growth/helpers/task_method_context'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Local construction from actual independent execution evidence. This
        # writes no Canary proposal, admission or static assessment receipt.
        module VerificationRequestInput
          def verification_request_input(parent:, scope:, **)
            policy = settings[:local_verification]
            return input_held(reason: :repair_disabled) unless policy[:enabled] == true && policy[:repair][:enabled] == true
            return input_held(reason: :unapproved_repair_scope) unless json_dump(scope) == json_dump(policy[:repair][:scope])

            proof = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.execution_evidence(**parent)
            return input_held(reason: :invalid_parent_verification) unless proof && json_dump(proof[:request]) == json_dump(policy[:request])

            sources = proof[:sources].transform_keys(&:to_s)
            points = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new.descriptors(sources: sources, scope: scope)
            return input_held(reason: :unsupported_repair_scope) unless points && scope[:task] == proof[:scope][:objective]

            prepare_verification_input(proof: proof, scope: scope, sources: sources, points: points)
            return input_held(reason: :invalid_local_context) unless prepare_permitted_local_context(scope: scope, point: points.first)

            context = prepare_optional_context(parent: parent, proof: proof, scope: scope)
            return context unless context[:success]

            bytes = request_input
            document = json_load(bytes)
            return input_held(reason: :invalid_request_input) unless document.is_a?(Hash)
            return input_held(reason: :repair_input_too_large) if bytes.bytesize > @limits[:input_bytes]

            preserved = verified_context_input_status(document: document)
            return preserved unless preserved[:success]

            { success: true, input: bytes, mechanism: verification_input_mechanism }
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :verification_request_input)
            input_held(reason: :invalid_request_input)
          end

          private

          def prepare_optional_context(parent:, proof:, scope:)
            history = prepare_rejected_history(parent: parent, proof: proof)
            return history unless history[:success]

            prepare_task_context(proof: proof, scope: scope)
          end

          def verified_context_input_status(document:)
            if @task_context_projection
              return input_held(reason: :task_context_displaces_feedback) unless @feedback_digest == @direct_grade
              return input_held(reason: :task_context_not_preserved) unless document.dig(:evidence, :task_context) == @task_context_projection
            end
            rejected_history_input_status(document: document)
          end

          def rejected_history_input_status(document:)
            return { success: true } unless @rejected_history_context
            return input_held(reason: :rejected_history_displaces_feedback) unless @feedback_digest == @direct_grade
            return input_held(reason: :rejected_history_not_preserved) unless document.dig(:evidence, :rejected_history) == @rejected_history_context

            { success: true }
          end

          def prepare_task_context(proof:, scope:)
            @task_context_projection = @task_context_metadata = nil
            return { success: true } unless proof[:request].key?(:task_context)
            return input_held(reason: :invalid_task_context) unless proof[:request][:mode] == 'baseline' &&
                                                                    proof[:request][:source_layout] == 'canonical' &&
                                                                    proof[:request][:path] == scope[:path]

            projection = Legion::Extensions::MindGrowth::Helpers::TaskMethodContext.new.build(
              sources: @sources, scope: scope, grant: proof[:request][:task_context]
            )
            return input_held(reason: :invalid_task_context) unless projection

            encoded = json_dump(projection)
            return input_held(reason: :task_context_too_large) if encoded.bytesize > @limits[:input_bytes]

            @task_context_projection = projection
            @task_context_metadata = projection.except(:excerpt).merge(projection_sha256: Digest::SHA256.hexdigest(encoded))
            @evidence[:task_context] = projection
            @feedback_digest = nil
            { success: true }
          end

          def prepare_verification_input(proof:, scope:, sources:, points:)
            point = points.first
            @sources = sources
            @location = { path: scope[:path], line: point[:statement][:line] }
            @scope = proof[:scope].merge(objective: scope[:task], location: @location)
            @limits = settings[:canary_limits].dup
            @block = point[:region]
            @target_statement = point[:statement]
            @decision = {}
            @member_edits = nil
            @contract = { requirements: { scope: 'Preserve every byte outside the approved statements.', task: scope[:task] } }
            @external_feedback = bounded_verification_feedback(proof: proof)
            @evidence = @external_feedback.slice(:source, :parent, :counts)
            @evidence[:editable_statements] = points.map { |entry| entry[:statement].slice(:line, :text).merge(path: scope[:path], method: entry[:method]) }
            @parent = { proof[:kind].to_sym => proof[:id], failed_checks: @external_feedback[:failed_checks] }
            @feedback = @external_feedback
            @direct_grade = proof[:id]
          end

          def prepare_permitted_local_context(scope:, point:)
            @permitted_local_context = nil
            return true unless scope.key?(:local_context)

            permission = scope[:local_context]
            return false unless permission.is_a?(Hash) && permission.keys.sort == %i[span structural_symbol_keys]

            @permitted_local_context = Legion::Extensions::MindGrowth::Helpers::PermittedLocalContext.new.build(
              source: @sources.fetch(scope[:path]), path: scope[:path], source_sha256: scope[:source_sha256],
              method_name: point[:method], statement: point[:statement], span: permission[:span],
              input_byte_limit: @limits[:input_bytes], structural_symbol_keys: permission[:structural_symbol_keys]
            )
            !@permitted_local_context.nil?
          end

          def bounded_verification_feedback(proof:)
            rows = Array(proof.dig(:execution, :stages, :specs, :evidence, :examples))
            { source: 'independent_execution', parent: { kind: proof[:kind], id: proof[:id] }, counts: proof[:counts],
              failed_checks: rows.select { |row| row[:status] == 'failed' }.map { |row| row[:id] },
              retained_checks: rows.select { |row| row[:status] == 'passed' }.map { |row| row[:id] } }
          end

          def prepare_rejected_history(parent:, proof:)
            @rejected_history_context = @rejected_history_metadata = nil
            return { success: true } unless proof[:request].key?(:rejected_history)

            reference = proof[:request][:rejected_history]
            projection = Legion::Extensions::MindGrowth::Helpers::RejectedRepairHistory.new.read(reference: reference, parent: parent)
            return input_held(reason: :invalid_rejected_history) unless projection.is_a?(Hash) && projection[:reference] == reference

            encoded = json_dump(projection)
            return input_held(reason: :rejected_history_too_large) if encoded.bytesize > @limits[:input_bytes]

            @rejected_history_context = projection
            @rejected_history_metadata = reference.merge(projection_sha256: Digest::SHA256.hexdigest(encoded))
            @evidence[:rejected_history] = projection
            @feedback_digest = nil
            { success: true }
          end

          def verification_input_mechanism
            mechanism = %i[request_input location_input feedback_input].to_h do |name|
              path, line = method(name).source_location
              [name, { path: path, line: line, sha256: Digest::SHA256.file(path).hexdigest }]
            end
            mechanism[:rejected_history] = @rejected_history_metadata if @rejected_history_metadata
            mechanism[:task_context] = @task_context_metadata if @task_context_metadata
            return mechanism unless @permitted_local_context

            path, line = Legion::Extensions::MindGrowth::Helpers::PermittedLocalContext.instance_method(:build).source_location
            mechanism.merge(permitted_local_context: {
                              schema_version: @permitted_local_context[:schema_version],
                              facts_sha256:   Digest::SHA256.hexdigest(json_dump(@permitted_local_context)),
                              producer:       { path: path, line: line, sha256: Digest::SHA256.file(path).hexdigest }
                            })
          end

          def input_held(reason:)
            { success: false, reason: reason }
          end
        end
      end
    end
  end
end
