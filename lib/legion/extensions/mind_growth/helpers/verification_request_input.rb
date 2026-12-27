# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
require 'legion/extensions/mind_growth/helpers/permitted_local_context'
require 'legion/extensions/mind_growth/helpers/selected_baseline_custody'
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
            verification_input(parent: parent, scope: scope, selected_baseline_current: true, observation: false)
          end

          def probe_verification_input(parent:, scope:, **)
            policy = settings[:local_verification]
            return input_held(reason: :repair_disabled) unless policy.is_a?(Hash) && policy[:successor].is_a?(Hash)

            verification_input(parent: parent, scope: scope, selected_baseline_current: false, observation: true)
          end

          def verification_input(parent:, scope:, selected_baseline_current:, observation:)
            policy = settings[:local_verification]
            return input_held(reason: :repair_disabled) unless verification_repair_enabled?(policy: policy)
            return input_held(reason: :unapproved_repair_scope) unless json_dump(scope) == json_dump(policy[:repair][:scope])

            proof = resolved_parent_proof(parent: parent, policy: policy)
            return input_held(reason: :invalid_parent_verification) unless proof

            sources = proof[:sources].transform_keys(&:to_s)
            points = verification_points(proof: proof, scope: scope, sources: sources)
            return input_held(reason: :unsupported_repair_scope) unless points

            context = prepare_verification_context(
              parent: parent, proof: proof, scope: scope, sources: sources, points: points,
              selected_baseline_current: selected_baseline_current
            )
            return context if context

            request = verification_request_bytes(policy: policy)
            return request unless request[:success]

            verification_result(bytes: request[:bytes], invocation: request[:invocation], observation: observation)
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :verification_request_input)
            input_held(reason: :invalid_request_input)
          end

          def resolved_parent_proof(parent:, policy:)
            proof = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.execution_evidence(**parent)

            proof if proof && json_dump(proof[:request]) == json_dump(policy[:request])
          end

          private

          def verification_repair_enabled?(policy:)
            policy[:enabled] == true && policy[:repair][:enabled] == true
          end

          def verification_points(proof:, scope:, sources:)
            points = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new.descriptors(
              sources: sources, scope: scope
            )
            points if points && scope[:task] == proof[:scope][:objective]
          end

          def prepare_verification_context(parent:, proof:, scope:, sources:, points:, selected_baseline_current:)
            preparation = verified_preparation_invocation(proof: proof, scope: scope, sources: sources, points: points)
            return input_held(reason: :unverified_preparation_invocation) unless preparation
            return input_held(reason: :invalid_selected_baseline) unless prepare_selected_input(
              proof: proof, current: selected_baseline_current
            )
            return input_held(reason: :invalid_local_context) unless prepare_permitted_local_context(
              scope: scope, point: points.first
            )

            context = prepare_optional_context(parent: parent, proof: proof, scope: scope)
            context unless context[:success]
          end

          def verification_request_bytes(policy:)
            return { success: true, bytes: request_input, invocation: nil } unless policy[:successor].is_a?(Hash)

            invocation = verified_request_invocation
            return input_held(reason: :unverified_request_invocation) unless invocation

            { success: true, bytes: invocation[:input], invocation: invocation }
          end

          def verification_result(bytes:, invocation:, observation:)
            document = json_load(bytes)
            return input_held(reason: :invalid_request_input) unless document.is_a?(Hash)
            return input_held(reason: :repair_input_too_large) if bytes.bytesize > @limits[:input_bytes]

            preserved = verified_context_input_status(document: document)
            return preserved unless preserved[:success]
            return enrolled_verification_input(invocation: invocation, document: document, observation: observation) if invocation

            result = { success: true, input: bytes, mechanism: verification_input_mechanism }
            result[:observation] = true if observation
            result
          end

          # Only the actual nested call on this Canary can earn invocation credit.
          # Keep the process identity out of the deterministic admission binding.
          def verified_request_invocation
            owners = { request_input: Canary, location_input: CanaryPractice, feedback_input: RevisionFeedback }
            order = owners.keys.map { |name| [:call, name] } + owners.keys.reverse.map { |name| [:return, name] }
            invocation = { pid: ::Process.pid, calls: {} }
            @feedback_digest = nil
            trace = TracePoint.new(:call, :return) do |event|
              name = event.method_id
              next unless event.self.equal?(self) && owners.key?(name)

              unless event.defined_class == owners[name] && order.shift == [event.event, name] && invocation[:pid] == ::Process.pid
                invocation[:invalid] = true
                next
              end
              if event.event == :call
                invocation[:calls][name] = verification_call_entry(event: event)
              else
                verification_call_return(event: event, invocation: invocation)
              end
            end
            invocation[:input] = trace.enable(target_thread: Thread.current) { request_input }
            invocation if order.empty? && !invocation[:invalid]
          end

          def verification_call_entry(event:)
            row = { owner: event.defined_class.name, method: event.method_id.to_s, path: event.path, line: event.lineno,
                    sha256: Digest::SHA256.file(event.path).hexdigest }
            if event.method_id == :feedback_input
              row.merge(input_sha256: verification_digest(value: event.binding.local_variable_get(:context)), direct_grade: @direct_grade,
                        scope_sha256: verification_digest(value: @scope), parent_sha256: verification_digest(value: @parent),
                        feedback_sha256: verification_digest(value: @feedback), external_feedback_sha256: verification_digest(value: @external_feedback))
            else
              state = [@scope, @location, @block, @target_statement, @sources, @contract, @evidence, @parent,
                       @feedback, @direct_grade, @limits, @decision, @permitted_local_context]
              row.merge(input_sha256: verification_digest(value: state))
            end
          end

          def verification_call_return(event:, invocation:)
            row = invocation[:calls][event.method_id]
            output = event.return_value
            unless row && output.is_a?(String) && event.path == row[:path] && Digest::SHA256.file(event.path).hexdigest == row[:sha256]
              invocation[:invalid] = true
              return
            end

            row[:output_sha256] = Digest::SHA256.hexdigest(output)
            return unless event.method_id == :feedback_input

            row[:feedback_digest] = @feedback_digest
            invocation[:feedback] = json_load(output)
          end

          def enrolled_verification_input(invocation:, document:, observation:)
            calls = invocation[:calls]
            bytes = invocation[:input]
            sha256 = Digest::SHA256.hexdigest(bytes)
            feedback = calls[:feedback_input]
            unless calls[:request_input][:output_sha256] == sha256 && calls[:location_input][:output_sha256] == sha256 &&
                   feedback[:feedback_digest] == @direct_grade && feedback[:direct_grade] == @direct_grade &&
                   feedback[:feedback_sha256] == feedback[:external_feedback_sha256] &&
                   invocation[:feedback].is_a?(Hash) && document[:counterexample] == @external_feedback
              return input_held(reason: :unverified_request_invocation)
            end

            mechanism = verification_input_mechanism(calls: calls)
            result = { success: true, input: bytes, mechanism: mechanism, pid: invocation[:pid], input_sha256: sha256 }
            result[:observation] = true if observation
            ApprovedSourceSet.deep_freeze(result)
          end

          def verification_digest(value:)
            Digest::SHA256.hexdigest(json_dump(value))
          end

          def prepare_selected_input(proof:, current:)
            @selected_baseline_metadata = nil
            return true unless proof[:request].key?(:selected_baseline)

            snapshot = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.snapshot(
              reference: proof[:request][:selected_baseline], current: current
            )
            metadata = Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.metadata(snapshot: snapshot)
            return false unless metadata && ApprovedSourceSet.canonical(metadata) == ApprovedSourceSet.canonical(proof[:selected_baseline])

            @selected_baseline_metadata = metadata
            true
          end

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
            feedback = bounded_verification_feedback(proof: proof)
            @external_feedback = feedback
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
            valid_keys = [%i[span], %i[span structural_symbol_keys]]
            return false unless permission.is_a?(Hash) && valid_keys.include?(permission.keys.sort)

            @permitted_local_context = Legion::Extensions::MindGrowth::Helpers::PermittedLocalContext.new.build(
              source: @sources.fetch(scope[:path]), path: scope[:path], source_sha256: scope[:source_sha256],
              method_name: point[:method], statement: point[:statement], span: permission[:span],
              input_byte_limit: @limits[:input_bytes], structural_symbol_keys: permission.fetch(:structural_symbol_keys, true)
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

          def verification_input_mechanism(calls: nil)
            mechanism = calls || %i[request_input location_input feedback_input].to_h do |name|
              path, line = method(name).source_location
              [name, { path: path, line: line, sha256: Digest::SHA256.file(path).hexdigest }]
            end
            mechanism[:prepare_verification_input] = @preparation_invocation if @preparation_invocation
            mechanism[:rejected_history] = @rejected_history_metadata if @rejected_history_metadata
            mechanism[:selected_baseline] = @selected_baseline_metadata if @selected_baseline_metadata
            mechanism[:task_context] = @task_context_metadata if @task_context_metadata
            return mechanism unless @permitted_local_context

            path, line = Legion::Extensions::MindGrowth::Helpers::PermittedLocalContext.instance_method(:build).source_location
            mechanism.merge(permitted_local_context: {
                              schema_version: @permitted_local_context[:schema_version],
                              facts_sha256:   Digest::SHA256.hexdigest(json_dump(@permitted_local_context)),
                              producer:       { path: path, line: line, sha256: Digest::SHA256.file(path).hexdigest }
                            })
          end

          # Observe the preparation separately because it precedes the nested
          # request/location/feedback call chain. Never execute it twice.
          def verified_preparation_invocation(proof:, scope:, sources:, points:)
            @preparation_invocation = nil
            order = %i[call return]
            pid = ::Process.pid
            entry = nil
            invalid = false
            trace = TracePoint.new(:call, :return) do |event|
              next unless event.self.equal?(self) && event.method_id == :prepare_verification_input

              if event.defined_class != VerificationRequestInput || order.shift != event.event || pid != ::Process.pid
                invalid = true
                next
              end
              if event.event == :call
                entry = { owner: event.defined_class.name, method: event.method_id.to_s, path: event.path, line: event.lineno,
                          sha256: Digest::SHA256.file(event.path).hexdigest,
                          input_sha256: verification_digest(value: [proof, scope, sources, points]), pid: pid }
              else
                invalid ||= !entry || event.path != entry[:path] || Digest::SHA256.file(event.path).hexdigest != entry[:sha256]
                entry[:output_sha256] = verification_digest(value: @external_feedback) if entry
              end
            end
            trace.enable(target_thread: Thread.current) do
              prepare_verification_input(proof: proof, scope: scope, sources: sources, points: points)
            end
            @preparation_invocation = entry if order.empty? && !invalid
          end

          def input_held(reason:)
            { success: false, reason: reason }
          end
        end
      end
    end
  end
end
