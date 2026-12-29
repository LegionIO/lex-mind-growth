# frozen_string_literal: true

require 'digest/sha2'
require 'prism'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        class CandidateRepairScope
          PURE_CALLS = %i[merge slice fetch values_at keys values to_h transform_values select reject filter_map find find_index
                          take drop first last length size empty? include? map flat_map compact each each_with_index
                          reverse_each to_sym to_s uniq max min sort sort_by dig key?].freeze
          CONTEXT_CALLS = %i[json_dump json_load bytesize < <= > >= == != nil? []].freeze
          MUTATING_CALLS = %i[[]= << replace concat clear delete delete_if keep_if shift pop push unshift insert store update].freeze
          FRESH_CALLS = %i[merge except slice select reject transform_values map flat_map filter_map compact sort sort_by uniq json_load].freeze
          FORBIDDEN_CONTEXT_CALLS = %i[eval instance_eval class_eval module_eval send public_send __send__ method singleton_method
                                       define_method define_singleton_method const_get const_set remove_const autoload require
                                       require_relative load system exec spawn fork exit abort open read write unlink chdir popen trap
                                       at_exit feedback_input].freeze
          READ_CONTEXT_INSTRUCTIONS = <<~TEXT
            The authorized local_context capability supplies @permitted_local_context to the edited method at runtime.
            It is a deeply frozen Ruby Hash with Symbol keys at every Hash level, not a JSON String. It is nil without that capability.
            Schema: schema_version: Integer; source: {path: String, sha256: String, span: {first_line: Integer, last_line: Integer},
            byte_span: {start: Integer, length: Integer}}; selection: {statement_id: String};
            scopes: Array of {id: String, parent_id: String or nil, kind: String, declared_names: Array of Strings, byte_span: {start: Integer, length: Integer}};
            statements: Array of {id: String, line: Integer, scope_id: String, byte_span: {start: Integer, length: Integer},
            read_names: Array of Strings, write_names: Array of Strings, source_text: String or nil};
            constraints: {input_byte_limit: Integer}; permissions: {structural_symbol_keys: true or false}.
            selection.statement_id identifies a statements row. Scope kinds are method, block and lambda. Rows are unranked syntax facts.
            source_text is original permitted statement text or nil. structural_symbol_keys controls original source Symbol key literals,
            and does not change the Symbol keys of this API. No fact is automatically added to the request.
            The capability permits this datum read and authorized containing-method variable references. Calls are limited to the selected statement and explicit pure collection
            selectors plus json_dump(value), json_load(string), String#bytesize, nil? and comparisons < <= > >= == !=.
            json_dump takes one positional value; json_load returns Symbol-keyed Hashes. The input limit counts serialized String bytes.
            Protected state and the datum are read-only. New I/O, reflection, dependencies and instance/global/class/constant writes are forbidden.
            Mutating calls may only retain an existing selected local-container operation. A local later mutated by the existing method
            may only be rebound to itself or a fresh local container; protected state must not be aliased into it.
          TEXT

          def initialize(**)
            require 'legion/extensions/codegen'

            @editor = Legion::Extensions::Codegen::Client.new
          end

          def descriptors(sources:, scope:, **)
            return unless valid_scope_shape?(scope: scope)
            return unless scope[:task].is_a?(String) && !scope[:task].strip.empty?

            source = sources[scope[:path]]
            return unless source.is_a?(String) && Digest::SHA256.hexdigest(source) == scope[:source_sha256]
            return unless scope[:statements].is_a?(Array) && scope[:statements].any?

            points = scope[:statements].map { |selector| descriptor(sources: sources, path: scope[:path], selector: selector) }
            return unless points.none?(nil) && points.map { |point| [point[:method], point[:region][:id], point[:statement][:line]] }.uniq.size == points.size
            return unless valid_context_permission?(source: source, scope: scope, points: points)

            points
          end

          def read_context_instructions(scope:, sources:, **)
            return unless scope.is_a?(Hash) && scope.key?(:local_context)

            points = descriptors(sources: sources, scope: scope)
            return unless points

            definition = containing_method(source: sources.fetch(scope[:path]), name: points.first[:method])
            selected = points.map { |point| Prism.parse(point[:statement][:text], scopes: [definition.locals]).value }
            render_read_context(definition: definition, selected: selected)
          end

          def allowed?(sources:, candidate:, edits:, scope:, **)
            points = descriptors(sources: sources, scope: scope)
            return false unless points && edits.is_a?(Array) && edits.any?

            working = sources.transform_values(&:dup)
            edits.each do |edit|
              checked = checked_edit(sources: working, points: points, edit: edit, scope: scope)
              return false unless checked

              result = @editor.apply_proposal(sources: working, edits: [checked])
              return false unless result[:success]

              working = result[:sources]
            end
            working == candidate
          end

          private

          def display_names(values:)
            text = values.map(&:to_s).uniq.sort.join(', ')
            text.empty? ? '(none)' : text
          end

          def read_context_calls(selected:)
            calls = (PURE_CALLS + CONTEXT_CALLS + selected.flat_map { |root| nodes(root: root, type: Prism::CallNode).map(&:name) }).uniq
            calls.reject { |name| FORBIDDEN_CONTEXT_CALLS.include?(name) || MUTATING_CALLS.include?(name) || name.to_s.end_with?('!') }
          end

          def read_context_constants(selected:)
            selected.flat_map do |root|
              nodes(root: root, type: Prism::ConstantReadNode).map(&:name) + nodes(root: root, type: Prism::ConstantPathNode).map(&:slice)
            end
          end

          def read_context_mutators(selected:)
            selected.flat_map do |root|
              nodes(root: root, type: Prism::CallNode).filter_map do |call|
                "#{call.receiver.name}##{call.name}" if mutating_call?(node: call) && call.receiver.is_a?(Prism::LocalVariableReadNode)
              end
            end
          end

          def render_read_context(definition:, selected:)
            variables = nodes(root: definition, type: Prism::InstanceVariableReadNode).map(&:name) + [:@permitted_local_context]
            calls = read_context_calls(selected: selected)
            mutable = mutable_local_names(context: definition).uniq
            if mutable.any?
              # Callable does not imply a safe outer assignment. Both lists
              # come from the same rules that check the returned statement.
              rebinding = <<~TEXT
                Locals mutated by this method: #{display_names(values: mutable)}.
                A replacement may assign these only to themselves, a literal Array or Hash, or a call whose OUTERMOST name is one of:
                #{display_names(values: calls & FRESH_CALLS)}. Other admitted calls may occur inside the expression, not as its final result.
              TEXT
            end
            READ_CONTEXT_INSTRUCTIONS + <<~TEXT
              Existing local identifiers in this approved method: #{display_names(values: definition.locals)}.
              Authorized read-only instance variables: #{display_names(values: variables)}.
              Admitted non-mutating call names: #{display_names(values: calls)}.
              Existing constant references: #{display_names(values: read_context_constants(selected: selected))}.
              Selected local mutator operations retained by the grammar: #{display_names(values: read_context_mutators(selected: selected))}.
              #{rebinding}Each replacement must be one complete statement accepted by the native statement editor; only listed statements may change.
              Replacement code must contain no CR or LF characters, no semicolon, and no leading or trailing whitespace.
              New local temporaries are permitted. Existing signatures, all other source bytes and all protected state remain unchanged.
            TEXT
          end

          def valid_scope_shape?(scope:)
            return false unless scope.is_a?(Hash)

            required = %i[path source_sha256 statements task]
            scope.keys.sort == required || scope.keys.sort == (required + [:local_context]).sort
          end

          def context_permission?(permission:)
            permission.is_a?(Hash) && [%i[span], %i[span structural_symbol_keys]].include?(permission.keys.sort) &&
              [true, false].include?(permission.fetch(:structural_symbol_keys, true)) && permission[:span].is_a?(Hash) &&
              permission[:span].keys.sort == %i[first_line last_line] && permission[:span].values.all?(Integer)
          end

          def valid_context_permission?(source:, scope:, points:)
            return true unless scope.key?(:local_context)
            return false unless context_permission?(permission: scope[:local_context]) && points.map { |point| point[:method] }.uniq.one?

            definition = containing_method(source: source, name: points.first[:method])
            definition && scope[:local_context][:span].values_at(:first_line, :last_line) ==
              [definition.location.start_line, definition.location.end_line]
          end

          def descriptor(sources:, path:, selector:)
            return unless selector.is_a?(Hash) && selector.keys.sort == %i[line method sha256]
            return unless selector[:method].is_a?(String) && selector[:line].is_a?(Integer) && selector[:line].positive?

            nested = false
            point = @editor.statement_at(sources: sources, path: path, line: selector[:line])
            unless point[:success]
              point = @editor.statement_at(sources: sources, path: path, line: selector[:line], nested: true)
              nested = point[:success]
            end
            return unless point[:success] && Digest::SHA256.hexdigest(point[:statement][:text]) == selector[:sha256]
            return unless within_method?(source: sources.fetch(path), name: selector[:method], line: selector[:line])

            nested ? point.merge(method: selector[:method], nested: true) : point.merge(method: selector[:method])
          end

          def within_method?(source:, name:, line:)
            definition = containing_method(source: source, name: name)
            definition&.body && line.between?(definition.body.location.start_line, definition.body.location.end_line)
          end

          def containing_method(source:, name:)
            parsed = Prism.parse(source)
            return false unless parsed.success?

            methods = []
            parsed.value.breadth_first_search do |node|
              methods << node if node.is_a?(Prism::DefNode) && node.name.to_s == name
              false
            end
            methods.first if methods.one?
          end

          def checked_edit(sources:, points:, edit:, scope:)
            path = scope[:path]
            return unless edit.is_a?(Hash) && edit[:path] == path && edit[:before].is_a?(String) && edit[:after].is_a?(String)

            original = points.find { |entry| entry[:statement][:text] == edit[:before] }
            return unless original

            point = @editor.statement_at(sources: sources, path: path, line: original[:statement][:line],
                                         nested: original[:nested] == true)
            return unless point[:success] && point[:statement][:text] == edit[:before]

            context = containing_method(source: sources.fetch(path), name: original[:method]) if scope.key?(:local_context)
            return unless restricted?(before: edit[:before], after: edit[:after], context: context)

            result = @editor.edit_statement(sources: sources, region: point[:region], statement_id: point[:statement][:id],
                                            operation: 'replace', code: edit[:after], nested: original[:nested] == true)
            result[:edit] if result[:success]
          end

          def restricted?(before:, after:, context: nil)
            options = context ? { scopes: [context.locals] } : {}
            original = Prism.parse(before, **options)
            proposed = Prism.parse(after, **options)
            return false unless original.success? && proposed.success?

            reference = context || original.value
            allowed_calls = PURE_CALLS + nodes(root: original.value, type: Prism::CallNode).map(&:name)
            allowed_constants = nodes(root: original.value, type: Prism::ConstantReadNode).map(&:name)
            allowed_paths = nodes(root: original.value, type: Prism::ConstantPathNode).map(&:slice)
            allowed_variables = nodes(root: reference, type: Prism::InstanceVariableReadNode).map(&:name)
            if context
              allowed_calls += CONTEXT_CALLS
              allowed_variables += [:@permitted_local_context]
            end
            references = { constants: allowed_constants, paths: allowed_paths, variables: allowed_variables }
            invalid = false
            proposed.value.breadth_first_search do |node|
              invalid = true if forbidden_proposal_node?(node: node, allowed_calls: allowed_calls, references: references,
                                                         context: context, original: original.value)
              false
            end
            !invalid
          end

          def forbidden_proposal_node?(node:, allowed_calls:, references:, context:, original:)
            forbidden_node?(node: node) ||
              (node.is_a?(Prism::CallNode) && !allowed_call?(node: node, allowed: allowed_calls)) ||
              forbidden_reference?(node: node, allowed: references) ||
              (context && forbidden_context_operation?(node: node, original: original, context: context))
          end

          def mutating_call?(node:)
            node.is_a?(Prism::CallNode) && (MUTATING_CALLS.include?(node.name) || node.name.to_s.end_with?('!'))
          end

          def forbidden_context_operation?(node:, original:, context:)
            return true if node.is_a?(Prism::CallNode) && FORBIDDEN_CONTEXT_CALLS.include?(node.name)
            return forbidden_local_mutator?(node: node, original: original) if mutating_call?(node: node)

            forbidden_context_rebind?(node: node, context: context)
          end

          def forbidden_local_mutator?(node:, original:)
            return true unless node.receiver.is_a?(Prism::LocalVariableReadNode)

            nodes(root: original, type: Prism::CallNode).none? do |call|
              call.name == node.name && call.receiver.is_a?(Prism::LocalVariableReadNode) && call.receiver.name == node.receiver.name
            end
          end

          def mutable_local_names(context:)
            nodes(root: context, type: Prism::CallNode).select { |call| mutating_call?(node: call) }.filter_map do |call|
              call.receiver.name if call.receiver.is_a?(Prism::LocalVariableReadNode)
            end
          end

          def forbidden_context_rebind?(node:, context:)
            return false unless node.type.to_s.match?(/\Alocal_variable_.*(?:write|target)_node\z/)
            return false unless mutable_local_names(context: context).include?(node.name)
            return true unless node.is_a?(Prism::LocalVariableWriteNode)

            !fresh_local_value?(value: node.value, name: node.name)
          end

          def fresh_local_value?(value:, name:)
            (value.is_a?(Prism::LocalVariableReadNode) && value.name == name) || value.is_a?(Prism::HashNode) ||
              value.is_a?(Prism::ArrayNode) || (value.is_a?(Prism::CallNode) && FRESH_CALLS.include?(value.name))
          end

          def forbidden_node?(node:)
            node.type.to_s.match?(
              /global_variable|class_variable|instance_variable.*write|constant.*write|x_string|
                \A(?:class|module|def|self|return|break|next|redo|retry|yield|super|forwarding_super)_node\z/x
            )
          end

          def forbidden_reference?(node:, allowed:)
            (node.is_a?(Prism::ConstantReadNode) && !allowed[:constants].include?(node.name)) ||
              (node.is_a?(Prism::ConstantPathNode) && !allowed[:paths].include?(node.slice)) ||
              (node.is_a?(Prism::InstanceVariableReadNode) && !allowed[:variables].include?(node.name))
          end

          def nodes(root:, type:)
            matches = []
            root.breadth_first_search do |node|
              matches << node if node.is_a?(type)
              false
            end
            matches
          end

          def allowed_call?(node:, allowed:)
            return false unless allowed.include?(node.name)
            return true unless %i[[]= << merge! replace concat].include?(node.name)

            node.receiver.is_a?(Prism::LocalVariableReadNode)
          end
        end
      end
    end
  end
end
