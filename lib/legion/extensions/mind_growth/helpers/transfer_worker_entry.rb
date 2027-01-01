# frozen_string_literal: true

# Extension discovery requires every helper. Only the staged executable
# owns stdin and may load this arm's isolated practice and feedback files.
return unless $PROGRAM_NAME == __FILE__

response_stream = $stdout
$stdout = $stderr
require 'digest/sha2'
require 'legion/json'
require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/mind_growth/helpers/canary_practice'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Native child entry for one bounded B request. It has no model router,
        # controls, credentials or host settings and only receives public case data.
        module TransferWorkerEntry
          extend Legion::JSON::Helper
          extend Legion::Extensions::Codegen::Helpers::StatementEditor

          class Probe
            include Legion::JSON::Helper
            include Legion::Extensions::MindGrowth::Helpers::CanaryPractice

            def initialize(input_bytes:)
              @probe_settings = { canary_limits: { input_bytes: input_bytes }.freeze }.freeze
            end

            private

            def settings = @probe_settings
          end

          module_function

          # Supported A/B contract probes:
          #   v1: location_input / feedback_input (CanaryPractice)
          #   v3: prepare_verification_input / feedback_input (VerificationRequestInput + CanaryPractice)
          # Unsupported: Factory run_pipeline/measure — no probe modules in this gem.
          SUPPORTED_CONTRACTS = {
            %w[location_input feedback_input]             => :v1,
            %w[prepare_verification_input feedback_input] => :v3
          }.freeze

          def run
            request = json_load($stdin.read)
            task = request.fetch(:task)
            implementation_sha256 = request.fetch(:implementation_sha256)
            input_limit = request.fetch(:input_bytes)
            a_method = request.fetch(:a_method, 'location_input')
            b_method = request.fetch(:b_method, 'feedback_input')
            source = task.fetch(:source)
            raise IOError, 'invalid transfer source' unless Digest::SHA256.hexdigest(source) == task.fetch(:raw_source_sha256)

            contract_version = SUPPORTED_CONTRACTS[[a_method, b_method]]
            unless contract_version
              warn 'operation=transfer_worker_entry reason=incompatible_transfer_contract ' \
                   "a_method=#{a_method} b_method=#{b_method} held=true"
              return nil
            end

            b_path = File.expand_path('revision_feedback.rb', __dir__)
            raise IOError, 'invalid transfer implementation' unless implementation_sha256 == Digest::SHA256.file(b_path).hexdigest

            if contract_version == :v3
              require 'legion/settings/helper'
              require 'legion/extensions/mind_growth/helpers/verification_request_input'
            end

            verify_loaded_sources!(contract_version: contract_version)

            point = statement_point(source: source, path: task.fetch(:path), method: task.fetch(:method))
            raise IOError, 'invalid transfer method boundary' unless point.is_a?(Hash) && point[:success] == true

            probe = Probe.new(input_bytes: input_limit)
            probe.extend(Legion::Extensions::MindGrowth::Helpers::VerificationRequestInput) if contract_version == :v3
            initialize_probe(probe: probe, task: task, point: point, input_limit: input_limit)
            trace = InvocationTrace.new(probe: probe, contract_version: contract_version)
            input = run_traced_invocation(trace: trace, probe: probe, task: task, point: point,
                                          contract_version: contract_version)
            raise IOError, 'invalid transfer invocation' unless trace.valid? && trace.feedback_seen? &&
                                                                probe.instance_variable_get(:@feedback_digest) == task.fetch(:id)
            raise IOError, 'invalid transfer input' unless input.is_a?(String) && input.bytesize <= input_limit

            mechanism = trace.mechanism(input: input, implementation_sha256: implementation_sha256)
            { success: true, input: input, mechanism: mechanism }
          rescue KeyError, ArgumentError, IOError, Legion::JSON::ParseError => e
            warn "operation=transfer_worker_entry reason=#{e.class} message=#{e.message}"
            nil
          end

          def run_traced_invocation(trace:, probe:, task:, point:, contract_version:)
            trace.enable do
              if contract_version == :v3
                # v3: prepare_verification_input sets state, then location_input produces the input.
                # Trace captures prepare_verification_input and the nested feedback_input.
                probe.send(:prepare_verification_input, proof:   v3_proof(task: task),
                                                        scope:   v3_scope(task: task, point: point),
                                                        sources: { task.fetch(:path) => task.fetch(:source) },
                                                        points:  [{ statement: point.fetch(:statement), region: point.fetch(:region),
                                      method: task.fetch(:method) }])
              end
              probe.send(:location_input)
            end
          end

          def v3_proof(task:)
            { kind: 'comparison_baseline', id: task.fetch(:id),
              scope: { objective: task.fetch(:objective) },
              counts: task.fetch(:counts),
              execution: { stages: { specs: { evidence: { examples:
                                                                    task.fetch(:failed_checks).map { |id| { id: id, status: 'failed' } } +
                                                                      task.fetch(:retained_checks).map { |id| { id: id, status: 'passed' } } } } } } }
          end

          def v3_scope(task:, point:)
            { path: task.fetch(:path), source_sha256: task.fetch(:raw_source_sha256), task: task.fetch(:objective),
              statements: [{ method: task.fetch(:method), line: point.fetch(:statement).fetch(:line),
                             sha256: Digest::SHA256.hexdigest(point[:statement][:text]) }] }
          end

          def verify_loaded_sources!(contract_version: :v1)
            names = %w[canary_practice.rb revision_feedback.rb]
            names << 'verification_request_input.rb' if contract_version == :v3
            expected = names.to_h do |name|
              path = File.realpath(File.join(__dir__, name))
              [name, $LOADED_FEATURES.select { |loaded| loaded.end_with?("/#{name}") && File.realpath(loaded) == path }]
            end
            raise IOError, 'invalid transfer source loading' unless expected.values.all? { |paths| paths.size == 1 }
          end

          def statement_point(source:, path:, method:)
            parsed = Prism.parse(source)
            return unless parsed.success?

            definitions = []
            parsed.value.breadth_first_search do |node|
              definitions << node if node.is_a?(Prism::DefNode) && node.name.to_s == method
              false
            end
            return unless definitions.one? && definitions.first.body&.body&.any?

            line = definitions.first.body.body.first.location.start_line
            statement_at(sources: { path => source }, path: path, line: line)
          end

          def initialize_probe(probe:, task:, point:, input_limit:)
            source = task.fetch(:source)
            path = task.fetch(:path)
            objective = task.fetch(:objective)
            feedback = { source: 'independent_execution', parent: { kind: 'comparison_baseline', id: task.fetch(:id) },
                         counts: task.fetch(:counts), failed_checks: task.fetch(:failed_checks), retained_checks: task.fetch(:retained_checks) }
            scope = { source: 'operator', comparison: 'static_public_interface', objective: objective,
                      location: { path: path, line: point.fetch(:statement).fetch(:line) }, diagnostic: nil }
            probe.instance_variable_set(:@scope, scope)
            probe.instance_variable_set(:@sources, { path => source })
            probe.instance_variable_set(:@location, scope[:location])
            probe.instance_variable_set(:@target_statement, point.fetch(:statement))
            probe.instance_variable_set(:@block, point.fetch(:region))
            probe.instance_variable_set(:@evidence, feedback.merge(method_source:       point.dig(:region, :before),
                                                                   editable_statements: [{ path: path, method: task.fetch(:method),
                                                                                            line: point[:statement][:line], text: point[:statement][:text] }]))
            probe.instance_variable_set(:@contract, { requirements: { objective: objective } })
            probe.instance_variable_set(:@decision, {})
            probe.instance_variable_set(:@limits, { input_bytes: input_limit })
            probe.instance_variable_set(:@parent, { comparison_baseline: task.fetch(:id), failed_checks: task.fetch(:failed_checks) })
            probe.instance_variable_set(:@feedback, feedback)
            probe.instance_variable_set(:@external_feedback, feedback)
            probe.instance_variable_set(:@direct_grade, task.fetch(:id))
            probe.instance_variable_set(:@feedback_digest, nil)
            probe.instance_variable_set(:@member_edits, nil)
          end

          class InvocationTrace
            include Legion::JSON::Helper

            def initialize(probe:, contract_version:)
              @probe = probe
              @contract_version = contract_version
              @owners = { location_input: CanaryPractice, feedback_input: RevisionFeedback }
              @order = [%i[call location_input], %i[call feedback_input], %i[return feedback_input], %i[return location_input]]
              if contract_version == :v3
                @owners[:prepare_verification_input] = VerificationRequestInput
                @order.unshift(%i[call prepare_verification_input], %i[return prepare_verification_input])
              end
              @events = {}
              @invalid = false
            end

            def enable(&)
              trace = TracePoint.new(:call, :return) do |event|
                name = event.method_id
                next unless event.self.equal?(@probe) && @owners.key?(name)

                unless event.defined_class == @owners[name] && @order.shift == [event.event, name]
                  @invalid = true
                  next
                end
                if event.event == :call
                  @events[name] = row(event: event)
                else
                  record_return(event: event)
                end
              end
              trace.enable(target_thread: Thread.current, &)
            end

            def valid?
              !@invalid && @order.empty?
            end

            def feedback_seen?
              @events.key?(:feedback_input)
            end

            def mechanism(input:, implementation_sha256:)
              mechanism = { pid: ::Process.pid, implementation_sha256: implementation_sha256, input_sha256: Digest::SHA256.hexdigest(input) }
              mechanism[:schema_version] = 2 if @contract_version == :v3
              mechanism.merge(@events)
            end

            private

            def record_return(event:)
              current = @events[event.method_id]
              unless current && event.path == current[:path] && Digest::SHA256.file(event.path).hexdigest == current[:sha256]
                @invalid = true
                return
              end
              output = if event.method_id == :prepare_verification_input
                         json_dump(@probe.instance_variable_get(:@external_feedback))
                       else
                         event.return_value
                       end
              unless output.is_a?(String)
                @invalid = true
                return
              end
              current[:output_sha256] = Digest::SHA256.hexdigest(output)
              current[:feedback_digest] = @probe.instance_variable_get(:@feedback_digest) if event.method_id == :feedback_input
            end

            def row(event:)
              identity = { owner: event.defined_class.name, method: event.method_id.to_s, path: event.path, line: event.lineno,
                           sha256: Digest::SHA256.file(event.path).hexdigest }
              return identity unless event.method_id == :feedback_input

              identity.merge(direct_grade: @probe.instance_variable_get(:@direct_grade),
                             parent: @probe.instance_variable_get(:@parent), scope: @probe.instance_variable_get(:@scope),
                             feedback: @probe.instance_variable_get(:@feedback), external_feedback: @probe.instance_variable_get(:@external_feedback))
            end
          end
        end
      end
    end
  end
end

result = Legion::Extensions::MindGrowth::Helpers::TransferWorkerEntry.run
exit 1 unless result

response_stream.write(Legion::Extensions::MindGrowth::Helpers::TransferWorkerEntry.json_dump(result))
