# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
require 'legion/extensions/mind_growth/helpers/permitted_local_context'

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

            bytes = request_input
            return input_held(reason: :invalid_request_input) unless json_load(bytes).is_a?(Hash)
            return input_held(reason: :repair_input_too_large) if bytes.bytesize > @limits[:input_bytes]

            { success: true, input: bytes, mechanism: verification_input_mechanism }
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :verification_request_input)
            input_held(reason: :invalid_request_input)
          end

          private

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

          def verification_input_mechanism
            mechanism = %i[request_input location_input feedback_input].to_h do |name|
              path, line = method(name).source_location
              [name, { path: path, line: line, sha256: Digest::SHA256.file(path).hexdigest }]
            end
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
