# frozen_string_literal: true

require 'prism'
require 'legion/extensions/mind_growth/helpers/sibling_comparison_input'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Versioned negative observation: remove one noncallable declaration
        # from native sibling evidence without changing the B assignment.
        class SiblingLiteralComparisonInput < SiblingComparisonInput
          MECHANISM = 'sibling_literal_exclusion_v1'
          DECLARATION = /\Adef (?:self\.)?([a-z_]\w*[!?]?)(?:\s|\(|=|$)/

          def self.declaration_delta?(before:, after:, declaration:)
            return false unless before.is_a?(Hash) && after.is_a?(Hash) && declaration.is_a?(String)
            return false unless DECLARATION.match?(declaration)

            old_api = before.dig(:evidence, :sibling_api)
            api = after.dig(:evidence, :sibling_api)
            return false unless old_api.is_a?(String) && api.is_a?(String)
            return false unless old_api.lines(chomp: true).count(declaration) == 1
            return false if json_dump(after).include?(json_dump(declaration)[1...-1])

            stripped = old_api.lines.reject { |line| line.chomp == declaration }.join
            before.merge(evidence: before[:evidence].merge(sibling_api: stripped)) == after
          end

          # A deliberately small static domain: one module containing literal
          # constants and explicit singleton methods. Dynamic APIs are unproven.
          def self.unavailable_literal_call?(declaration:, facts:)
            return false unless declaration.is_a?(String) && facts.is_a?(Hash)

            match = DECLARATION.match(declaration)
            siblings = facts[:siblings]
            return false unless match && siblings.is_a?(Array) && siblings.one? && siblings.first.is_a?(Hash)

            owner = static_module(source: siblings.first[:source])
            return false unless owner && literal_declaration?(body: owner[:body], declaration: declaration, name: match[1].to_sym)

            client_calls?(code: facts[:code], owner: owner[:name], name: match[1].to_sym)
          end

          def self.static_module(source:)
            return unless source.is_a?(String)

            parsed = Prism.parse(source)
            statements = parsed.value.statements&.body
            return unless parsed.errors.empty? && statements.is_a?(Array) && statements.one?

            owner = statements.first
            return unless owner.is_a?(Prism::ModuleNode) && owner.constant_path.is_a?(Prism::ConstantReadNode)

            return unless owner.body.is_a?(Prism::StatementsNode)

            body = owner.body.body
            return unless body.all? do |node|
              case node
              when Prism::ConstantWriteNode then node.value.is_a?(Prism::StringNode)
              when Prism::DefNode then node.receiver.is_a?(Prism::SelfNode)
              else false
              end
            end

            { name: owner.constant_path.name, body: body }
          end
          private_class_method :static_module

          def self.literal_declaration?(body:, declaration:, name:)
            return false if ::Module.public_method_defined?(name)
            return false if body.grep(Prism::DefNode).any? { |node| [name, :method_missing, :respond_to_missing?].include?(node.name) }

            body.grep(Prism::ConstantWriteNode).any? do |node|
              node.value.unescaped.lines.any? { |line| line.strip == declaration }
            end
          end
          private_class_method :literal_declaration?

          def self.client_calls?(code:, owner:, name:)
            return false unless code.is_a?(String)

            client = Prism.parse(code)
            return false unless client.errors.empty?

            call = client.value.breadth_first_search do |node|
              node.is_a?(Prism::CallNode) && node.name == name && node.receiver.is_a?(Prism::ConstantReadNode) && node.receiver.name == owner
            end
            !call.nil?
          end
          private_class_method :client_calls?

          private

          def delta_rejection(before:, after:, facts:)
            removed = before.dig(:evidence, :sibling_api).lines(chomp: true) - after.dig(:evidence, :sibling_api).lines(chomp: true)
            return :comparison_obligations_changed unless removed.one? && self.class.declaration_delta?(
              before: before, after: after, declaration: removed.first
            )
            return :noncausal_comparison_input unless self.class.unavailable_literal_call?(declaration: removed.first, facts: facts)

            nil
          end
        end
      end
    end
  end
end
