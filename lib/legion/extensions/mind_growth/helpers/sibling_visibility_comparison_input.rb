# frozen_string_literal: true

require 'prism'
require 'legion/extensions/mind_growth/helpers/sibling_literal_comparison_input'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Shares the exact declaration-removal envelope, not the literal predicate.
        # Only standalone extend-self modules with static visibility are admitted.
        class SiblingVisibilityComparisonInput < Legion::Extensions::MindGrowth::Helpers::SiblingLiteralComparisonInput
          MECHANISM = 'sibling_visibility_exclusion_v1'
          VISIBILITIES = %i[private protected public].freeze
          DYNAMIC_NAMES = %i[method_missing respond_to_missing? method_added singleton_method_added
                             private protected public extend initialize initialize_copy initialize_clone initialize_dup].freeze

          def self.unavailable_visibility_call?(declaration:, facts:, **)
            return false unless declaration.is_a?(String) && facts.is_a?(Hash)

            siblings = facts[:siblings]
            return false unless siblings.is_a?(Array) && siblings.one? && siblings.first.is_a?(Hash)

            owner = visibility_module(source: siblings.first[:source])
            return false unless owner

            definitions = owner[:body].grep(Prism::DefNode)
            target = definitions.find { |node| node.receiver.nil? && node.slice.lines.first.strip == declaration }
            return false unless target && definitions.none? { |node| node.receiver && node.name == target.name }
            return false unless nonpublic_definition?(body: owner[:body], target: target)

            visibility_client_call?(code: facts[:code], owner: owner[:name], name: target.name)
          end

          def self.visibility_module(source:)
            return unless source.is_a?(String)

            parsed = Prism.parse(source)
            statements = parsed.value.statements&.body
            return unless parsed.success?
            return unless statements in [Prism::ModuleNode => owner]
            return unless owner.constant_path.is_a?(Prism::ConstantReadNode)
            return unless owner.body.is_a?(Prism::StatementsNode)

            body = owner.body.body
            extension = body.first
            return unless extension.is_a?(Prism::CallNode) && extension.name == :extend && extension.receiver.nil? && extension.block.nil?
            return unless extension.arguments&.arguments in [Prism::SelfNode]

            members = body.drop(1)
            return unless visibility_members?(body: members)

            { name: owner.constant_path.name, body: members }
          end
          private_class_method :visibility_module

          def self.visibility_members?(body:)
            methods = []
            body.all? do |node|
              case node
              when Prism::DefNode
                valid = (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)) && !DYNAMIC_NAMES.include?(node.name)
                identity = [node.receiver.nil?, node.name]
                valid && !methods.include?(identity) && methods.push(identity)
              when Prism::CallNode
                node.receiver.nil? && node.arguments.nil? && node.block.nil? && VISIBILITIES.include?(node.name)
              else false
              end
            end
          end
          private_class_method :visibility_members?

          def self.nonpublic_definition?(body:, target:)
            visibility = :public
            body.each do |node|
              visibility = node.name if node.is_a?(Prism::CallNode)
              return visibility != :public if node.equal?(target)
            end
            false
          end
          private_class_method :nonpublic_definition?

          def self.visibility_client_call?(code:, owner:, name:)
            return false unless code.is_a?(String)

            parsed = Prism.parse(code)
            statements = parsed.value.statements&.body
            return false unless parsed.success? && statements.is_a?(Array) && statements.one?

            call = statements.first
            call = client_entry_call(node: call, owner: owner) if call.is_a?(Prism::ModuleNode)

            call.is_a?(Prism::CallNode) && call.name == name && call.arguments.nil? && call.block.nil? &&
              call.receiver.is_a?(Prism::ConstantReadNode) && call.receiver.name == owner
          end
          private_class_method :visibility_client_call?

          def self.client_entry_call(node:, owner:)
            return unless node.constant_path.is_a?(Prism::ConstantReadNode) && node.constant_path.name != owner
            return unless node.body.is_a?(Prism::StatementsNode) && node.body.body.one?

            entry = node.body.body.first
            return unless entry.is_a?(Prism::DefNode) && entry.receiver.is_a?(Prism::SelfNode) && entry.parameters.nil?
            return if DYNAMIC_NAMES.include?(entry.name)
            return unless entry.body.is_a?(Prism::StatementsNode) && entry.body.body.one?

            entry.body.body.first
          end
          private_class_method :client_entry_call

          private

          def delta_rejection(before:, after:, facts:)
            removed = before.dig(:evidence, :sibling_api).lines(chomp: true) - after.dig(:evidence, :sibling_api).lines(chomp: true)
            return :comparison_obligations_changed unless removed.one? && self.class.declaration_delta?(
              before: before, after: after, declaration: removed.first
            )
            return :noncausal_comparison_input unless self.class.unavailable_visibility_call?(declaration: removed.first, facts: facts)

            nil
          end
        end
      end
    end
  end
end
