# frozen_string_literal: true

require 'digest/sha2'
require 'prism'
require 'legion/json/helper'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Unranked syntax facts only. This helper neither chooses a binding nor
        # serializes context into a model request.
        class PermittedLocalContext
          def build(**arguments)
            Legion::Extensions::MindGrowth::Helpers::PermittedLocalContext::Snapshot.new(inputs: arguments).context
          end

          class Snapshot
            include Legion::JSON::Helper

            READS = %i[local_variable_read_node instance_variable_read_node].freeze
            WRITES = %i[local_variable_write_node local_variable_target_node instance_variable_write_node instance_variable_target_node].freeze
            UPDATES = %i[local_variable_and_write_node local_variable_or_write_node local_variable_operator_write_node
                         instance_variable_and_write_node instance_variable_or_write_node instance_variable_operator_write_node].freeze
            LITERALS = %i[integer_node float_node rational_node imaginary_node string_node interpolated_string_node
                          regular_expression_node interpolated_regular_expression_node match_last_line_node
                          interpolated_match_last_line_node x_string_node interpolated_x_string_node symbol_node
                          interpolated_symbol_node true_node false_node nil_node source_file_node source_line_node
                          source_encoding_node].freeze

            def initialize(inputs:, **)
              @source = inputs[:source]
              @path = inputs[:path]
              @source_sha256 = inputs[:source_sha256]
              @method_name = inputs[:method_name]
              @statement = inputs[:statement]
              @span = inputs[:span]
              @input_byte_limit = inputs[:input_byte_limit]
              @structural_symbol_keys = inputs.fetch(:structural_symbol_keys, false)
              @scopes = []
              @statements = []
              @selected = []
            end

            def context(**)
              return unless valid_input?

              parsed = Prism.parse(@source)
              return unless parsed.success?

              definition = selected_method(program: parsed.value)
              return unless definition && approved_method?(definition: definition)

              scope = add_scope(node: definition, parent_id: nil, kind: 'method')
              collect(node: definition.body, scope_id: scope[:id])
              return unless @selected.one?

              immutable(
                schema_version: 1,
                source: { path: @path, sha256: @source_sha256, span: @span.slice(:first_line, :last_line),
                          byte_span: byte_span(node: definition) },
                selection: { statement_id: @selected.first[:id] }, scopes: @scopes, statements: @statements,
                constraints: { input_byte_limit: @input_byte_limit },
                permissions: { structural_symbol_keys: @structural_symbol_keys }
              )
            end

            private

            def valid_input?
              return false unless @source.is_a?(String) && @source.valid_encoding? && @path.is_a?(String)
              return false unless @path.match?(%r{\A(?:[\w-]+/)*[\w-]+\.rb\z})
              return false unless @source_sha256.is_a?(String) && Digest::SHA256.hexdigest(@source) == @source_sha256
              return false unless @method_name.is_a?(String) && !@method_name.empty?
              return false unless @statement in { id: String, line: Integer, text: String }
              return false unless @span in { first_line: Integer, last_line: Integer }
              return false unless @input_byte_limit.is_a?(Integer) && @input_byte_limit.positive?
              return false unless [true, false].include?(@structural_symbol_keys)

              valid_span?
            end

            def valid_span?
              @span[:first_line].positive? && @span[:last_line] >= @span[:first_line] &&
                @statement[:line].between?(@span[:first_line], @span[:last_line])
            end

            def selected_method(program:)
              definitions = []
              program.breadth_first_search do |node|
                definitions << node if node.is_a?(Prism::DefNode) && node.name.to_s == @method_name
                false
              end
              definitions.first if definitions.one?
            end

            def approved_method?(definition:)
              location = definition.location
              definition.body && location.start_line == @span[:first_line] && location.end_line == @span[:last_line]
            end

            def collect(node:, scope_id:)
              return unless node

              case node
              when Prism::StatementsNode
                node.body.each do |entry|
                  add_statement(node: entry, scope_id: scope_id)
                  collect(node: entry, scope_id: scope_id)
                end
              when Prism::BlockNode, Prism::LambdaNode
                kind = node.is_a?(Prism::BlockNode) ? 'block' : 'lambda'
                scope = add_scope(node: node, parent_id: scope_id, kind: kind)
                collect(node: node.body, scope_id: scope[:id])
              when Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode
                nil
              else
                node.compact_child_nodes.each { |child| collect(node: child, scope_id: scope_id) }
              end
            end

            def add_scope(node:, parent_id:, kind:)
              names = node.locals.map(&:to_s).reject { |name| %w[* ** &].include?(name) }.uniq.sort
              row = { id: identity(kind: 'scope', node: node), parent_id: parent_id, kind: kind,
                      declared_names: names, byte_span: byte_span(node: node) }
              @scopes << row
              row
            end

            def add_statement(node:, scope_id:)
              facts = names_in(node: node)
              row = { id: identity(kind: 'statement', node: node), line: node.location.start_line, scope_id: scope_id,
                      byte_span: byte_span(node: node), read_names: facts[:reads], write_names: facts[:writes],
                      source_text: permitted_text(node: node) }
              @statements << row
              location = node.location
              return unless location.start_line == @statement[:line] && location.end_line == @statement[:line] && node.slice == @statement[:text]

              @selected << row
            end

            def names_in(node:)
              reads = []
              writes = []
              return { reads: reads, writes: writes } if scope_boundary?(node: node)

              each_node(node: node, stop_at_scopes: true) do |entry, _parent, _grandparent|
                reads << entry.name.to_s if READS.include?(entry.type) || UPDATES.include?(entry.type)
                writes << entry.name.to_s if WRITES.include?(entry.type) || UPDATES.include?(entry.type)
              end
              { reads: reads.uniq.sort, writes: writes.uniq.sort }
            end

            def permitted_text(node:)
              permitted = true
              each_node(node: node) do |entry, parent, grandparent|
                permitted = false if scope_boundary?(node: entry)
                next unless LITERALS.include?(entry.type)

                permitted = false unless permitted_symbol_key?(node: entry, parent: parent, grandparent: grandparent)
              end
              node.slice if permitted
            end

            def permitted_symbol_key?(node:, parent:, grandparent:)
              return false unless @structural_symbol_keys && node.is_a?(Prism::SymbolNode)
              return false unless node.unescaped.match?(/\A[[:alpha:]_][[:alnum:]_]*[!?]?\z/)
              return true if parent.is_a?(Prism::AssocNode) && parent.key.equal?(node)
              return false unless parent.is_a?(Prism::ArgumentsNode) && parent.arguments.first.equal?(node)

              grandparent.is_a?(Prism::CallNode) && %i[[] []=].include?(grandparent.name)
            end

            def each_node(node:, stop_at_scopes: false)
              queue = [[node, nil, nil]]
              queue.each do |entry, parent, grandparent|
                next if stop_at_scopes && !entry.equal?(node) && scope_boundary?(node: entry)

                yield entry, parent, grandparent
                entry.compact_child_nodes.each { |child| queue << [child, entry, parent] }
              end
            end

            def scope_boundary?(node:)
              node.is_a?(Prism::DefNode) || node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode) ||
                node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode) || node.is_a?(Prism::SingletonClassNode)
            end

            def identity(kind:, node:)
              Digest::SHA256.hexdigest(json_dump([@path, @source_sha256, kind, node.location.start_offset, node.location.end_offset]))
            end

            def byte_span(node:)
              { start: node.location.start_offset, length: node.location.end_offset - node.location.start_offset }
            end

            def immutable(value)
              case value
              when Hash then value.to_h { |key, item| [immutable(key), immutable(item)] }.freeze
              when Array then value.map { |item| immutable(item) }.freeze
              when String then value.dup.freeze
              else value
              end
            end
          end
        end
      end
    end
  end
end
