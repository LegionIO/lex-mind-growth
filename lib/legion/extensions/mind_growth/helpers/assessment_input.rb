# frozen_string_literal: true

require 'strscan'
require 'legion/json'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Check the original byte boundary before the native JSON decoder
        # creates a Hash, where duplicate members would already be lost.
        module AssessmentInput
          extend Legion::JSON::Helper

          STRING = %r{"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"}m

          CLOSING = { '}' => '{', ']' => '[' }.freeze

          class Rejected < StandardError
            attr_reader :reason

            def initialize(message:, reason: :invalid_request, **)
              @reason = reason
              super(message)
            end
          end

          module_function

          def validate(value:, max_bytes:, max_depth:, symbol_keys: false, symbol_values: false, **)
            budget = { bytes: max_bytes, limit: max_bytes, depth: max_depth, symbol_keys: symbol_keys, symbol_values: symbol_values }
            visit(value: value, budget: budget, depth: 0)
            true
          end

          def visit(value:, budget:, depth:, **)
            raise Rejected.new(message: 'Assessment depth limit exceeded', reason: :resource_limit) if depth > budget[:depth]
            if (value.is_a?(Hash) || value.is_a?(Array)) && value.size > 256
              raise Rejected.new(message: 'Assessment collection limit exceeded', reason: :resource_limit)
            end

            validate_keys(value: value, symbols: budget[:symbol_keys]) if value.is_a?(Hash)
            budget[:bytes] -= encoded_size(value: value, limit: budget[:limit])
            raise Rejected.new(message: 'Assessment byte limit exceeded', reason: :resource_limit) if budget[:bytes].negative?

            case value
            when Hash then value.each_value { |item| visit(value: item, budget: budget, depth: depth + 1) }
            when Array then value.each { |item| visit(value: item, budget: budget, depth: depth + 1) }
            else validate_scalar(value: value, symbol_values: budget[:symbol_values])
            end
          end

          def validate_keys(value:, symbols:, **)
            valid = value.keys.all? { |key| key.is_a?(Symbol) || (!symbols && key.is_a?(String)) }
            valid &&= value.keys.map(&:to_s).uniq.size == value.size
            raise Rejected.new(message: 'Invalid or ambiguous assessment keys') unless valid
          end

          def encoded_size(value:, limit:, **)
            case value
            when String then value.bytesize + 2
            when Hash then 2 + value.size + value.keys.sum { |key| key.to_s.bytesize + 3 }
            when Array then value.size + 2
            when Integer then value.bit_length > limit * 4 ? limit + 1 : value.to_s.bytesize
            else 8
            end
          end

          def validate_scalar(value:, symbol_values:, **)
            case value
            when String
              unless value.encoding.ascii_compatible? && value.dup.force_encoding(Encoding::UTF_8).valid_encoding?
                raise Rejected.new(message: 'Invalid assessment UTF-8')
              end
            when Float then raise Rejected.new(message: 'Non-JSON assessment number') unless value.finite?
            when Symbol then raise Rejected.new(message: 'Non-JSON assessment value') unless symbol_values
            when Integer, true, false, nil then nil
            else raise Rejected.new(message: 'Non-JSON assessment value')
            end
          end

          def decode(bytes:, max_bytes:, max_depth:, **)
            unless bytes.is_a?(String) && max_bytes.is_a?(Integer) && max_bytes.positive? && max_depth.is_a?(Integer) && max_depth.positive?
              raise Rejected.new(message: 'Invalid bounded JSON input')
            end
            raise Rejected.new(message: 'JSON byte limit exceeded', reason: :resource_limit) if bytes.bytesize > max_bytes

            source = bytes.dup.force_encoding(Encoding::UTF_8)
            raise Rejected.new(message: 'JSON input must be valid UTF-8') unless source.valid_encoding?

            preflight(source: source, max_depth: max_depth)
            json_load(source)
          end

          def preflight(source:, max_depth:, **)
            scanner = StringScanner.new(source)
            containers = []
            until scanner.eos?
              next if scanner.skip(/[ \t\r\n]+/)

              case scanner.peek(1)
              when '"'
                string_member(scanner: scanner, container: containers.last)
              when '{', '['
                raise Rejected.new(message: 'JSON depth limit exceeded', reason: :resource_limit) if containers.size >= max_depth

                containers << { kind: scanner.getch, keys: {} }
              when '}', ']'
                ending = scanner.getch
                container = containers.pop
                raise Rejected.new(message: 'Unbalanced JSON containers') unless container && CLOSING[ending] == container[:kind]
              else
                scanner.getch
              end
            end
            raise Rejected.new(message: 'Unbalanced JSON containers') unless containers.empty?
          end

          def string_member(scanner:, container:, **)
            token = scanner.scan(STRING)
            raise Rejected.new(message: 'Invalid JSON string') unless token
            return unless container && container[:kind] == '{' && scanner.check(/[ \t\r\n]*:/)

            key = json_load(token)
            raise Rejected.new(message: 'Duplicate JSON member') if container[:keys].key?(key)

            container[:keys][key] = true
          end
          private_class_method :preflight, :string_member, :visit, :validate_keys, :encoded_size, :validate_scalar
        end
      end
    end
  end
end
