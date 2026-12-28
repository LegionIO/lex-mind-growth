# frozen_string_literal: true

require 'legion/json/helper'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Protocol constants for the codegen_sibling_v1 transfer contract.
        # The child entry below the $PROGRAM_NAME guard uses these definitions
        # and additionally loads Codegen modules in the isolated process.
        module SiblingTransferEntry
          FEATURE_SET = 'codegen_sibling_v1'
          A_PATH = 'lib/legion/extensions/codegen/helpers/sibling_context.rb'
          A_OWNER = 'Legion::Extensions::Codegen::Helpers::SiblingContext'
          A_METHOD = 'defined_method_lines'
          A_ENTRY_METHOD = 'sibling_api_contract'
          B_PATH = 'lib/legion/extensions/codegen/helpers/sibling_validation.rb'
          B_OWNER = 'Legion::Extensions::Codegen::Helpers::SiblingValidation'
          B_METHOD = 'defined_method_names'
          B_ENTRY_METHOD = 'cross_file_api_mismatches'
          EVIDENCE_PATH = 'lib/legion/extensions/mind_growth/helpers/sibling_repair_evidence.rb'
          MAX_SIBLINGS = 16

          def self.valid_task?(task:)
            siblings = task[:public_siblings]
            return false unless siblings.is_a?(Array) && !siblings.empty? && siblings.size <= MAX_SIBLINGS
            return false unless siblings.all? do |s|
              s.is_a?(Hash) && s[:path].is_a?(String) && !s[:path].empty? &&
              s[:source].is_a?(String) && !s[:source].empty?
            end

            task[:source].is_a?(String) && !task[:source].empty?
          end

          extend Legion::JSON::Helper

          module_function

          def run
            request = json_load($stdin.read)
            task = request.fetch(:task)
            implementation_sha256 = request.fetch(:implementation_sha256)
            input_limit = request.fetch(:input_bytes)
            source = task.fetch(:source)
            siblings = task.fetch(:public_siblings)

            raise IOError, 'invalid sibling transfer source' unless Digest::SHA256.hexdigest(source) == task.fetch(:raw_source_sha256)
            raise IOError, 'invalid sibling task' unless valid_task?(task: task)

            verify_implementation!(implementation_sha256: implementation_sha256)
            verify_loaded_sources!

            trace = SiblingInvocationTrace.new
            evidence = trace.enable do
              Legion::Extensions::MindGrowth::Helpers::SiblingRepairEvidence.project(code: source, siblings: siblings)
            end

            raise IOError, 'invalid sibling trace' unless trace.valid?
            raise IOError, 'invalid sibling evidence' unless evidence.is_a?(Hash) &&
                                                             evidence[:sibling_api].is_a?(String) && evidence[:missing_methods].is_a?(Array)

            input = build_input(task: task, evidence: evidence)
            raise IOError, 'sibling input exceeds limit' unless input.bytesize <= input_limit

            mechanism = trace.mechanism(input: input, implementation_sha256: implementation_sha256, task: task)
            { success: true, input: input, mechanism: mechanism }
          rescue KeyError, ArgumentError, IOError, Legion::JSON::ParseError => e
            warn "operation=sibling_transfer_entry reason=#{e.class} message=#{e.message}"
            nil
          end

          def build_input(task:, evidence:)
            feedback = { source:          'independent_execution',
                         parent:          { kind: 'comparison_baseline', id: task.fetch(:id) },
                         counts:          task.fetch(:counts),
                         failed_checks:   task.fetch(:failed_checks),
                         retained_checks: task.fetch(:retained_checks) }
            data = { objective:       task.fetch(:objective),
                     code:            task.fetch(:source),
                     evidence:        feedback.merge(sibling_api:     evidence[:sibling_api],
                                                     missing_methods: evidence[:missing_methods]),
                     counterexample:  feedback.slice(:source, :parent, :counts, :failed_checks),
                     retained_checks: task.fetch(:retained_checks),
                     failed_checks:   task.fetch(:failed_checks),
                     location:        { path: task.fetch(:path) } }
            json_dump(data)
          end

          def verify_implementation!(implementation_sha256:)
            loaded = $LOADED_FEATURES.select { |f| f.end_with?('/sibling_validation.rb') }
            raise IOError, 'sibling validation not uniquely loaded' unless loaded.size == 1

            actual = Digest::SHA256.file(loaded.first).hexdigest
            raise IOError, 'invalid sibling implementation' unless actual == implementation_sha256
          end

          def verify_loaded_sources!
            codegen_dir = File.realpath(File.join(__dir__, '..', '..', 'codegen', 'helpers'))
            verify_staged(basename: 'sibling_context.rb', expected_path: File.join(codegen_dir, 'sibling_context.rb'))
            verify_staged(basename: 'sibling_validation.rb', expected_path: File.join(codegen_dir, 'sibling_validation.rb'))
            verify_staged(basename: 'sibling_repair_evidence.rb', expected_path: File.realpath(File.join(__dir__, 'sibling_repair_evidence.rb')))
          end

          def verify_staged(basename:, expected_path:)
            loaded = $LOADED_FEATURES.select { |f| f.end_with?("/#{basename}") && File.realpath(f) == expected_path }
            raise IOError, "sibling source #{basename} not loaded from staged path" unless loaded.size == 1
          end

          class SiblingInvocationTrace
            include Legion::JSON::Helper

            ORDER = [
              %i[call sibling_api_contract],
              %i[return sibling_api_contract],
              %i[call cross_file_api_mismatches],
              %i[return cross_file_api_mismatches]
            ].freeze

            def initialize
              @owners = {
                sibling_api_contract:      Legion::Extensions::Codegen::Helpers::SiblingContext,
                cross_file_api_mismatches: Legion::Extensions::Codegen::Helpers::SiblingValidation
              }.freeze
              @events = {}
              @invalid = false
              @order = ORDER.dup
            end

            def enable(&)
              trace = TracePoint.new(:call, :return) do |event|
                name = event.method_id
                next unless @owners.key?(name)

                expected = @order.first
                unless expected && expected == [event.event, name] && event.defined_class == @owners[name]
                  @invalid = true
                  next
                end
                @order.shift

                if event.event == :call
                  @events[name] = {
                    owner: event.defined_class.name, method: event.method_id.to_s,
                    path: event.path, line: event.lineno,
                    sha256: Digest::SHA256.file(event.path).hexdigest
                  }
                else
                  record_return(event: event)
                end
              end
              trace.enable(target_thread: Thread.current, &)
            end

            def valid?
              !@invalid && @order.empty?
            end

            def mechanism(input:, implementation_sha256:, task:)
              sibling_digests = task.fetch(:public_siblings).map do |s|
                { path: s[:path], sha256: Digest::SHA256.hexdigest(s[:source]) }
              end
              { pid: ::Process.pid, implementation_sha256: implementation_sha256,
                input_sha256: Digest::SHA256.hexdigest(input), schema_version: 3,
                code_sha256: task.fetch(:raw_source_sha256), sibling_digests: sibling_digests,
                sibling_api_contract: @events[:sibling_api_contract],
                cross_file_api_mismatches: @events[:cross_file_api_mismatches] }
            end

            private

            def record_return(event:)
              current = @events[event.method_id]
              unless current && event.path == current[:path] &&
                     Digest::SHA256.file(event.path).hexdigest == current[:sha256]
                @invalid = true
                return
              end
              output = event.return_value
              serialized = output.is_a?(String) ? output : json_dump(output)
              current[:output_sha256] = Digest::SHA256.hexdigest(serialized)
            end
          end
        end
      end
    end
  end
end

# Codegen is loaded only by the staged executable, never by host discovery.
return unless $PROGRAM_NAME == __FILE__

response_stream = $stdout
$stdout = $stderr
require 'digest/sha2'
require 'legion/json'
require 'legion/extensions/codegen/helpers/sibling_context'
require 'legion/extensions/codegen/helpers/sibling_validation'
require 'legion/extensions/mind_growth/helpers/sibling_repair_evidence'

result = Legion::Extensions::MindGrowth::Helpers::SiblingTransferEntry.run
exit 1 unless result

response_stream.write(Legion::Extensions::MindGrowth::Helpers::SiblingTransferEntry.json_dump(result))
