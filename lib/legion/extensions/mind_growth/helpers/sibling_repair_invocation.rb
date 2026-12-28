# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Observe the real Codegen methods nested inside the native request.
        # The source selected for editing is not necessarily the proposer.
        class SiblingRepairInvocation
          include Legion::JSON::Helper

          OWNERS = { defined_method_lines: 'Legion::Extensions::Codegen::Helpers::SiblingContext',
                     defined_method_names: 'Legion::Extensions::Codegen::Helpers::SiblingValidation' }.freeze
          RESULTS = {
            sibling_api_contract:      { owner: OWNERS.fetch(:defined_method_lines), field: :sibling_api },
            cross_file_api_mismatches: { owner: OWNERS.fetch(:defined_method_names), field: :missing_methods }
          }.freeze

          def self.capture(scope:, observer: nil, &)
            return yield unless scope.is_a?(Hash) && scope.key?(:sibling_evidence)

            (observer || new).capture(facts: scope[:sibling_evidence], &)
          end

          def capture(facts:, &)
            @packet = nil
            @invalid = false
            return refused unless facts in { code: String, siblings: [{ path: String, source: String, **nil }], **nil }

            @source = facts[:siblings].first[:source]
            @pid = ::Process.pid
            @thread = Thread.current
            @calls = {}
            @observed = {}
            @order = OWNERS.keys.flat_map { |name| [[:call, name], [:return, name]] }
            observer = TracePoint.new(:call, :return) { |event| observe(event: event) }
            packet = observer.enable(target_thread: Thread.current, &)
            return packet unless packet[:success]

            fields = RESULTS.values.map { |result| result.fetch(:field) }
            return refused if @invalid || @order.any? || @observed.keys.sort != fields.sort

            document = json_load(packet.fetch(:input))
            evidence = document[:evidence]
            return refused unless evidence.is_a?(Hash) && evidence.slice(*fields) == @observed && evidence[:sibling_client] == facts[:code]

            projection = { schema_version: 1, facts_sha256: digest(facts), projection_sha256: digest(@observed) }
            updated = packet.merge(mechanism: packet.fetch(:mechanism).merge(@calls).merge(sibling_evidence: projection))
            @packet = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.deep_freeze(updated)
          end

          # Only the process-local observer can bind a real returned value to
          # the exact packet that consumed it. Serialized traces are not proof.
          def evidence(packet:, feature:, **)
            return unless @packet && packet.equal?(@packet) && @pid == ::Process.pid && @thread == Thread.current

            call = @calls[feature.fetch(:method).to_sym]
            call if call && call[:owner] == feature[:owner]
          end

          private

          def observe(event:)
            name = event.method_id
            result = RESULTS[name]
            if result && event.event == :return
              key = result.fetch(:field)
              @invalid = true if event.defined_class.name != result[:owner] || @observed.key?(key)
              @observed[key] = event.return_value
            end
            return unless OWNERS.key?(name)

            unless event.defined_class.name == OWNERS[name] && @order.shift == [event.event, name]
              @invalid = true
              return
            end
            event.event == :call ? record_call(event: event) : record_return(event: event)
          end

          def record_call(event:)
            source = event.binding.local_variable_get(:source)
            @invalid = true unless source == @source
            @calls[event.method_id] = { owner: event.defined_class.name, method: event.method_id.to_s,
                                        path: File.realpath(event.path), line: event.lineno, pid: ::Process.pid,
                                        sha256: Digest::SHA256.file(event.path).hexdigest, input_sha256: digest(source) }
          end

          def record_return(event:)
            row = @calls[event.method_id]
            output = event.return_value
            unless row && output.is_a?(Array) && output.all?(String) && row[:pid] == ::Process.pid &&
                   row[:path] == File.realpath(event.path) && row[:sha256] == Digest::SHA256.file(event.path).hexdigest
              @invalid = true
              return
            end
            row[:output_sha256] = digest(output)
          end

          def digest(value) = Digest::SHA256.hexdigest(json_dump(value))
          def refused = { success: false, reason: :unverified_sibling_evidence }
        end
      end
    end
  end
end
