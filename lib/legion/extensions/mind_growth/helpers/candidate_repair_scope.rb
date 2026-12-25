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

          def initialize(**)
            @editor = Legion::Extensions::Codegen::Client.new
          end

          def descriptors(sources:, scope:, **)
            return unless scope.is_a?(Hash) && scope.keys.sort == %i[path source_sha256 statements task]
            return unless scope[:task].is_a?(String) && !scope[:task].strip.empty?

            source = sources[scope[:path]]
            return unless source.is_a?(String) && Digest::SHA256.hexdigest(source) == scope[:source_sha256]
            return unless scope[:statements].is_a?(Array) && scope[:statements].any?

            points = scope[:statements].map { |selector| descriptor(sources: sources, path: scope[:path], selector: selector) }
            points if points.none?(nil) && points.map { |point| [point[:method], point[:region][:id], point[:statement][:line]] }.uniq.size == points.size
          end

          def allowed?(sources:, candidate:, edits:, scope:, **)
            points = descriptors(sources: sources, scope: scope)
            return false unless points && edits.is_a?(Array) && edits.any?

            checked = edits.map { |edit| checked_edit(sources: sources, points: points, edit: edit, path: scope[:path]) }
            return false if checked.any?(nil)

            result = @editor.apply_proposal(sources: sources, edits: checked)
            result[:success] == true && result[:sources] == candidate
          end

          private

          def descriptor(sources:, path:, selector:)
            return unless selector.is_a?(Hash) && selector.keys.sort == %i[line method sha256]
            return unless selector[:method].is_a?(String) && selector[:line].is_a?(Integer) && selector[:line].positive?

            point = @editor.statement_at(sources: sources, path: path, line: selector[:line])
            return unless point[:success] && Digest::SHA256.hexdigest(point[:statement][:text]) == selector[:sha256]
            return unless within_method?(source: sources.fetch(path), name: selector[:method], line: selector[:line])

            point.merge(method: selector[:method])
          end

          def within_method?(source:, name:, line:)
            parsed = Prism.parse(source)
            return false unless parsed.success?

            methods = []
            parsed.value.breadth_first_search do |node|
              methods << node if node.is_a?(Prism::DefNode) && node.name.to_s == name
              false
            end
            methods.size == 1 && methods.first.body && line.between?(methods.first.body.location.start_line, methods.first.body.location.end_line)
          end

          def checked_edit(sources:, points:, edit:, path:)
            return unless edit.is_a?(Hash) && edit[:path] == path && edit[:before].is_a?(String) && edit[:after].is_a?(String)

            point = points.find { |entry| entry[:statement][:text] == edit[:before] }
            return unless point && restricted?(before: edit[:before], after: edit[:after])

            result = @editor.edit_statement(sources: sources, region: point[:region], statement_id: point[:statement][:id],
                                            operation: 'replace', code: edit[:after])
            result[:edit] if result[:success]
          end

          def restricted?(before:, after:)
            original = Prism.parse(before)
            proposed = Prism.parse(after)
            return false unless original.success? && proposed.success?

            allowed_calls = PURE_CALLS + nodes(root: original.value, type: Prism::CallNode).map(&:name)
            allowed_constants = nodes(root: original.value, type: Prism::ConstantReadNode).map(&:name)
            allowed_paths = nodes(root: original.value, type: Prism::ConstantPathNode).map(&:slice)
            allowed_variables = nodes(root: original.value, type: Prism::InstanceVariableReadNode).map(&:name)
            references = { constants: allowed_constants, paths: allowed_paths, variables: allowed_variables }
            invalid = false
            proposed.value.breadth_first_search do |node|
              invalid = true if forbidden_node?(node: node)
              invalid = true if node.is_a?(Prism::CallNode) && !allowed_call?(node: node, allowed: allowed_calls)
              invalid = true if forbidden_reference?(node: node, allowed: references)
              false
            end
            !invalid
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
