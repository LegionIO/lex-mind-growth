# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/assessment_input'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # One bounded calculation over already retained original contract
        # records. It returns inactive native data, never a dispatch plan.
        class TypedComposition
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          SCOPE_KEYS = %i[need_ref need_revision scope_ref scope_revision].freeze
          INDEPENDENT_SOURCES = %w[human external_evaluator operation_owner].freeze
          PURPOSE_SOURCES = %w[human requester local_owner].freeze
          EDGE_DIMENSIONS = %i[meaning_ref units state_order effects disclosure resources].freeze

          def initialize(limits:, **)
            @limits = limits
          end

          def suggest(inventory:, evidence:, **)
            reason = input_reason(inventory: inventory, evidence: evidence)
            return unavailable(reason: reason) if reason

            @inventory = inventory
            @evidence = evidence
            @purpose = evidence[:purpose].is_a?(Hash) && evidence[:purpose][:record].is_a?(Hash) && evidence[:purpose][:record][:payload]
            return unavailable(reason: 'independent_criteria_required') unless valid_purpose?(purpose: evidence[:purpose])

            @operations = inventory[:operations].to_h { |operation| [subject_key(operation: operation), operation] }
            @contracts = evidence[:contracts].filter_map do |contract|
              [contract[:subject_key], contract] if valid_contract?(contract: contract)
            end.to_h
            return unavailable(reason: 'evidence_unavailable') unless @contracts.size == evidence[:contracts].size
            return unavailable(reason: 'semantic_evidence_required') if @contracts.empty?

            suggestions = collect_suggestions
            { success: true, suggestions: suggestions, count: suggestions.size,
              reason: suggestions.empty? ? 'composition_evidence_required' : 'composition_fit' }
          rescue Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected => e
            handle_exception(e, level: :warn, operation: :suggest_typed_compositions)
            unavailable(reason: e.reason.to_s)
          end

          private

          def input_reason(inventory:, evidence:, **)
            return 'evidence_unavailable' unless inventory && evidence
            return 'unsupported_schema' unless inventory.is_a?(Hash) && inventory[:version] == 1
            return 'evidence_unavailable' unless evidence.is_a?(Hash) && evidence[:schema_version] == 1 && evidence[:contracts].is_a?(Array)
            return 'stale_inventory' unless evidence[:inventory_revision] == inventory[:catalog_revision]

            reason = collection_reason(inventory: inventory, evidence: evidence)
            return reason if reason

            bounded_value(value: evidence)
            bounded_value(value: inventory)
            'resource_limit' if json_dump(evidence).bytesize > @limits[:request_bytes]
          end

          def collection_reason(inventory:, evidence:, **)
            operations = inventory[:operations]
            return 'incomplete_inventory' unless operations.is_a?(Array)
            return 'invalid_request' unless operations.all? { |operation| operation.is_a?(Hash) && operation[:source].is_a?(Hash) }
            return 'invalid_request' unless evidence.fetch(:proof_records, []).is_a?(Array) && evidence.fetch(:counterexamples, []).is_a?(Array)
            return 'resource_limit' if operations.size > @limits[:inventory_operations] || evidence[:contracts].size > @limits[:proof_refs]

            nil
          end

          def collect_suggestions(**)
            suggestions = []
            bytes = 128
            keys = @contracts.keys.sort
            keys.each do |left|
              keys.each do |right|
                next if left == right

                suggestion = derive(source: @contracts[left], target: @contracts[right])
                next unless suggestion

                bytes += json_dump(suggestion).bytesize
                if bytes > @limits[:result_bytes] || suggestions.size >= @limits[:evidence_rows]
                  raise AssessmentInput::Rejected.new(message: 'Composition result limit exceeded', reason: :resource_limit)
                end

                suggestions << suggestion
              end
            end
            suggestions
          end

          def bounded_value(value:, **)
            Legion::Extensions::MindGrowth::Helpers::AssessmentInput.validate(value: value, max_bytes: @limits[:result_bytes],
                                                                              max_depth: @limits[:json_depth], symbol_values: true)
          end

          def canonical(value:, **)
            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: value)
          end

          def subject_key(operation:, **)
            source = operation[:source] || {}
            canonical(value: [operation[:extension], operation[:runner], operation[:function], source[:gem], source[:revision], source[:digest]])
          end

          def valid_contract?(contract:, **)
            return false unless contract.is_a?(Hash)

            operation = @operations[contract[:subject_key]]
            return false unless operation && operation.dig(:availability, :dispatchable) == true && operation.dig(:availability, :registered) == true
            return false unless contract[:source_digest] == operation.dig(:source, :digest)
            return false unless native_triple(operation: operation)

            record = contract[:record]
            return false unless independent_record?(record: record, reference: contract[:reference], kind: 'operation_contract')

            payload = record[:payload]
            payload[:subject_key] == contract[:subject_key] && payload[:source_digest] == contract[:source_digest] &&
              payload[:input_object].is_a?(Hash) && payload[:output_objects].is_a?(Array) && payload[:output_objects].size <= @limits[:composition_links]
          end

          def independent_record?(record:, reference:, kind:, sources: INDEPENDENT_SOURCES, **)
            return false unless record.is_a?(Hash) && reference.is_a?(Hash) && reference[:sha256] == record[:record_sha256] &&
                                reference[:reference].is_a?(String) && canonical(value: record.except(:record_sha256)) == record[:record_sha256]
            return false unless record[:schema_version] == 1 && record[:record_kind] == kind && record[:payload].is_a?(Hash)
            return false unless SCOPE_KEYS.all? { |key| record[key] == @evidence[key] }

            record_source?(record: record, sources: sources)
          end

          def record_source?(record:, sources:, **)
            sources.include?(record.dig(:source, :kind)) && record.dig(:source, :reference).is_a?(String) &&
              record.dig(:source, :owner).is_a?(String) && record[:proof_sha256] == canonical(value: record[:payload]) &&
              record.dig(:source, :sha256) == record[:proof_sha256]
          end

          def derive(source:, target:, **)
            input = target[:record][:payload][:input_object]
            return unless native_keywords?(operation: @operations[target[:subject_key]], input: input)

            outputs = source[:record][:payload][:output_objects].select { |output| compatible?(output: output, input: input) }
            return unless outputs.one?

            output = outputs.first
            return unless purpose_fit?(source: output, target: input)

            return unless literal_output?(output: output)

            negative = counterexample(source: source, output: output, input: input)
            return unless negative

            derived_definition(source: source, target: target, output: output, negative: negative)
          end

          def literal_output?(output:, **)
            path = output[:path]
            return false unless path.is_a?(Array) && path.all? { |key| key.is_a?(String) && key.match?(/\A[a-zA-Z_]\w*\z/) }

            predicate = output[:condition]
            (predicate || output[:admitted_results] == 'all') && (predicate.nil? || valid_condition?(condition: predicate))
          end

          def derived_definition(source:, target:, output:, negative:, **)
            vector = [source, target].map { |contract| contract.slice(:subject_key, :source_digest) }.sort_by { |member| member[:subject_key] }
            transformation = ['$', 'results', *output[:path]].join('.')
            predicate = output[:condition]
            trigger = native_triple(operation: @operations[source[:subject_key]])
            action = native_triple(operation: @operations[target[:subject_key]])
            link = { from: source[:subject_key], to: target[:subject_key], mapping: transformation, condition: predicate }
            proposal = canonical(value: { members: vector.map { |member| member[:subject_key] }, links: [link], source_vector: vector })
            references = [@evidence[:purpose][:reference], source[:reference], target[:reference], *negative[:proof_refs]].uniq
            if references.size > @limits[:proof_refs]
              raise AssessmentInput::Rejected.new(message: 'Composition reference limit exceeded', reason: :resource_limit)
            end

            { schema_version: 1,
              definition: { name: "growth-composition-#{proposal[0, 16]}", version: 1, active: false,
                            relationships: [{ name: 'evidenced-object', trigger: trigger, action: action, active: false, conditions: predicate,
                                              transformation: transformation, engine: 'jsonpath', delay: 0, allow_new_chains: false }] },
              source_vector: vector, evidence_refs: references,
              counterexample: negative.slice(:source_ref, :changed_dimension, :expected, :proof_refs),
              origination: { kind: 'deterministic_contract_join', inventory_revision: @inventory[:catalog_revision], evidence_refs: references,
                             pairing_supplied: @evidence.key?(:pairing), mapping_supplied: @evidence.key?(:mapping) } }
          end

          def native_keywords?(operation:, input:, **)
            return false unless input[:path] == []

            parameters = operation[:args]
            return false unless parameters.is_a?(Array) && parameters.all?(Array)

            required = parameters.select { |kind, _| kind.to_s == 'keyreq' }.map { |_, name| name.to_s }.sort
            return false if parameters.any? { |kind, _| %w[req opt rest].include?(kind.to_s) }
            return false unless (required - Array(input.dig(:schema, :required)).map(&:to_s)).empty?

            native_properties?(parameters: parameters, input: input, required: required)
          end

          def native_properties?(parameters:, input:, required:, **)
            optional = parameters.select { |kind, _| kind.to_s == 'key' }.map { |_, name| name.to_s }
            properties = input.dig(:schema, :properties)
            keyrest = parameters.any? { |kind, _| kind.to_s == 'keyrest' }
            properties.is_a?(Hash) && (keyrest || ((properties.keys.map(&:to_s) - required - optional).empty? && input.dig(:schema,
                                                                                                                           :additionalProperties) != true))
          end

          def native_triple(operation:, **)
            destination = operation[:native_destination]
            unless destination.is_a?(Hash) && destination[:verified] == true && operation[:function_id].is_a?(Integer) && operation[:function_id].positive?
              return
            end
            return unless destination.dig(:function, :id) == operation[:function_id]

            rows = destination.values_at(:extension, :runner, :function)
            return unless rows.all? { |row| row.is_a?(Hash) && row[:active] == true && row[:name].is_a?(String) }

            { extension: rows[0][:name], runner: rows[1][:name], function: rows[2][:name] }
          end

          def compatible?(output:, input:, **)
            return false unless output.is_a?(Hash) && input.is_a?(Hash)
            return false unless EDGE_DIMENSIONS.all? { |key| output.key?(key) && input.key?(key) && output[key] == input[key] }
            return false unless semantic_reference?(value: output[:meaning_ref]) && output[:units] && output[:state_order]

            object_compatible?(left: output[:schema], right: input[:schema])
          end

          def object_compatible?(left:, right:, **)
            return false unless closed_output?(left: left, right: right)
            return false unless left.except(:properties, :required, :additionalProperties) == right.except(:properties, :required, :additionalProperties)

            available = left[:properties].to_h { |key, value| [key.to_s, value] }
            needed = right[:properties].to_h { |key, value| [key.to_s, value] }
            return false unless required_properties?(schema: left, properties: available) && required_properties?(schema: right, properties: needed)
            return false unless (Array(right[:required]).map(&:to_s) - Array(left[:required]).map(&:to_s)).empty?
            return false unless right[:additionalProperties] == true || (available.keys - needed.keys).empty?

            available.all? do |key, actual|
              specification = needed[key]
              next true if specification.nil? && right[:additionalProperties] == true

              property_compatible?(actual: actual, expected: specification)
            end
          end

          def required_properties?(schema:, properties:, **)
            return false unless schema[:required].nil? || schema[:required].is_a?(Array)

            required = Array(schema[:required])
            required.all?(String) && required.uniq == required && (required - properties.keys).empty?
          end

          def closed_output?(left:, right:, **)
            left.is_a?(Hash) && right.is_a?(Hash) && left[:type] == 'object' && right[:type] == 'object' &&
              left[:additionalProperties] == false && left[:properties].is_a?(Hash) && right[:properties].is_a?(Hash)
          end

          def property_compatible?(actual:, expected:, **)
            actual.is_a?(Hash) && expected.is_a?(Hash) && actual == expected && semantic_reference?(value: actual[:meaning_ref]) && actual[:units]
          end

          def semantic_reference?(value:, **)
            value.is_a?(String) && !value.empty? && value.bytesize <= 256
          end

          def counterexample(source:, output:, input:, **)
            rows = @evidence[:counterexamples]
            return unless rows.is_a?(Array) && rows.size <= @limits[:evidence_rows]

            rows.find do |row|
              counterexample_shape?(row: row, subject: source[:subject_key], output: output) &&
                counterexample_source?(row: row) && !compatible?(output: row[:output_object], input: input) && counterexample_proofs?(row: row)
            end
          end

          def counterexample_shape?(row:, subject:, output:, **)
            return false unless row.is_a?(Hash) && row[:changed_dimension].is_a?(String) && EDGE_DIMENSIONS.map(&:to_s).include?(row[:changed_dimension])
            return false unless row[:subject_key] == subject && row[:expected] == 'incompatible' && row[:source_ref].is_a?(Hash)
            return false unless row[:proof_refs].is_a?(Array) && row[:proof_refs].any? && row[:output_object].is_a?(Hash)

            changed = row[:changed_dimension].to_sym
            row[:output_object].except(changed) == output.except(changed) && row[:output_object][changed] != output[changed]
          end

          def counterexample_proofs?(row:, **)
            row[:proof_refs].all? do |reference|
              @evidence.fetch(:proof_records, []).any? do |record|
                independent_record?(record: record, reference: reference, kind: 'composition_counterexample') &&
                  record[:payload] == row.slice(:source_ref, :changed_dimension, :expected, :output_object)
              end
            end
          end

          def counterexample_source?(row:, **)
            @contracts.values.any? do |contract|
              contract[:reference] == row[:source_ref] && contract[:record][:payload][:output_objects].include?(row[:output_object])
            end
          end

          def valid_condition?(condition:, **)
            binary = %w[equal not_equal greater_than less_than greater_or_equal less_or_equal between contains starts_with ends_with matches in_set not_in_set
                        size_equal]
            unary = %w[nil not_nil is_false is_true is_string is_array is_integer empty not_empty]
            condition.is_a?(Hash) && (condition.keys - %i[all any]).empty? && condition.size == 1 && condition.values.all? do |rows|
              rows.is_a?(Array) && rows.size <= @limits[:composition_links] && rows.all? do |row|
                row.is_a?(Hash) && row[:fact].is_a?(String) && row[:fact].match?(/\Aresults(?:\.[a-zA-Z_]\w*)+\z/) &&
                  ((binary.include?(row[:operator]) && row.keys.sort == %i[fact operator
                                                                           value]) || (unary.include?(row[:operator]) && row.keys.sort == %i[fact operator]))
              end
            end
          end

          def valid_purpose?(purpose:, **)
            purpose.is_a?(Hash) && independent_record?(record: purpose[:record], reference: purpose[:reference], kind: 'composition_purpose',
                                                       sources: PURPOSE_SOURCES)
          end

          def purpose_fit?(source:, target:, **)
            return false unless %i[meaning_ref units state_order].all? { |key| @purpose[key] && source[key] == @purpose[key] && target[key] == @purpose[key] }
            return false unless %i[effects disclosure].all? do |key|
              @purpose[key].is_a?(Array) && source[key].is_a?(Array) && target[key].is_a?(Array) && ((source[key] + target[key]) - @purpose[key]).empty?
            end

            purpose_resources?(source: source, target: target)
          end

          def purpose_resources?(source:, target:, **)
            resources = @purpose[:resources]
            return false unless resources.is_a?(Hash) && source[:resources].is_a?(Hash) && target[:resources].is_a?(Hash)
            if resources[:state] == 'not_applicable' && resources[:reason].is_a?(String)
              return resources == source[:resources] && resources == target[:resources]
            end

            keys = (source[:resources].keys + target[:resources].keys).uniq
            keys.all? do |key|
              values = [source[:resources].fetch(key, 0), target[:resources].fetch(key, 0), resources[key]]
              values.all? { |value| value.is_a?(Numeric) && value.finite? && !value.negative? } && values[0] + values[1] <= values[2]
            end
          end

          def unavailable(reason:, **)
            { success: false, suggestions: [], count: 0, reason: reason }
          end
        end
      end
    end
  end
end
