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
          end

          module_function

          def run
            request = json_load($stdin.read)
            task = request.fetch(:task)
            implementation_sha256 = request.fetch(:implementation_sha256)
            input_limit = request.fetch(:input_bytes)
            source = task.fetch(:source)
            raise IOError, 'invalid transfer source' unless Digest::SHA256.hexdigest(source) == task.fetch(:raw_source_sha256)

            b_path = File.expand_path('revision_feedback.rb', __dir__)
            raise IOError, 'invalid transfer implementation' unless implementation_sha256 == Digest::SHA256.file(b_path).hexdigest

            verify_loaded_sources!

            point = statement_point(source: source, path: task.fetch(:path), method: task.fetch(:method))
            raise IOError, 'invalid transfer method boundary' unless point.is_a?(Hash) && point[:success] == true

            probe = Probe.new
            initialize_probe(probe: probe, task: task, point: point, input_limit: input_limit)
            trace = InvocationTrace.new(probe: probe)
            input = trace.enable { probe.send(:location_input) }
            raise IOError, 'invalid transfer invocation' unless trace.valid? && trace.feedback_seen? &&
                                                                probe.instance_variable_get(:@feedback_digest) == task.fetch(:id)
            raise IOError, 'invalid transfer input' unless input.is_a?(String) && input.bytesize <= input_limit

            mechanism = trace.mechanism(input: input, implementation_sha256: implementation_sha256)
            { success: true, input: input, mechanism: mechanism }
          rescue KeyError, ArgumentError, IOError, Legion::JSON::ParseError => e
            warn "operation=transfer_worker_entry reason=#{e.class} message=#{e.message}"
            nil
          end

          def verify_loaded_sources!
            expected = %w[canary_practice.rb revision_feedback.rb].to_h do |name|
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
            def initialize(probe:)
              @probe = probe
              @events = []
              @invalid = false
              @depth = 0
            end

            def enable(&)
              trace = TracePoint.new(:call, :return) do |event|
                next unless event.self.equal?(@probe) && %i[location_input feedback_input].include?(event.method_id)

                if event.event == :call
                  @invalid = true unless @depth.zero? || (@depth == 1 && event.method_id == :feedback_input)
                  @depth += 1
                  @events << row(event: event)
                else
                  @depth -= 1
                  @invalid = true if @depth.negative?
                  current = @events.reverse.find { |entry| entry[:method] == event.method_id.to_s && !entry.key?(:output_sha256) }
                  @invalid = true unless current && event.return_value.is_a?(String)
                  current[:output_sha256] = Digest::SHA256.hexdigest(event.return_value) if current
                  current[:feedback_digest] = @probe.instance_variable_get(:@feedback_digest) if current && event.method_id == :feedback_input
                end
              end
              trace.enable(&)
            end

            def valid?
              !@invalid && @depth.zero? && @events.map { |row| row[:method] } == %w[location_input feedback_input]
            end

            def feedback_seen?
              @events.any? { |row| row[:method] == 'feedback_input' }
            end

            def mechanism(input:, implementation_sha256:)
              rows = @events.to_h { |row| [row[:method].to_sym, row] }
              { pid: ::Process.pid, implementation_sha256: implementation_sha256, input_sha256: Digest::SHA256.hexdigest(input),
                location_input: rows.fetch(:location_input), feedback_input: rows.fetch(:feedback_input) }
            end

            private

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
