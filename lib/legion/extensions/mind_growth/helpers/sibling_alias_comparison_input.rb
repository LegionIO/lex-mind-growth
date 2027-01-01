# frozen_string_literal: true

require 'prism'
require 'legion/extensions/mind_growth/helpers/sibling_comparison_input'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # The original execution and binding proofs still belong to the base.
        # This episode admits only a static singleton alias in one isolated module.
        class SiblingAliasComparisonInput < Legion::Extensions::MindGrowth::Helpers::SiblingComparisonInput
          MECHANISM = 'sibling_alias_declaration_v1'
          DECLARATION = /\Aalias ([a-z_]\w*[!?]?) ([a-z_]\w*[!?]?)\z/
          DYNAMIC_NAMES = %i[method_missing respond_to_missing? method_added singleton_method_added
                             inherited included extended prepend append_features extend_object initialize
                             initialize_copy initialize_clone initialize_dup private protected public].freeze
          STATIC_VALUES = [Prism::TrueNode, Prism::FalseNode, Prism::NilNode, Prism::IntegerNode,
                           Prism::FloatNode, Prism::StringNode, Prism::SymbolNode].freeze

          def self.declaration_delta?(before:, after:, declaration:, facts:, **)
            return false unless declaration_inputs?(before: before, after: after, declaration: declaration, facts: facts)

            names = DECLARATION.match(declaration)
            return false unless names

            owner = static_alias(source_facts: facts, declaration: declaration, destination: names[1], original: names[2])
            return false unless owner && alias_client_call?(code: facts[:code], owner: owner[:name], name: names[1].to_sym)

            evidence = before[:evidence]
            updated = after[:evidence]
            return false unless evidence.is_a?(Hash) && updated.is_a?(Hash)
            return false unless evidence[:sibling_client] == facts[:code] && evidence[:missing_methods] == [names[1]]

            return false unless original_api?(api: evidence[:sibling_api], owner: owner)
            return false if disclosed_alias?(document: before, destination: names[1], original: names[2])

            api = updated[:sibling_api]
            return false unless api.is_a?(String) && api.lines(chomp: true).count(declaration) == 1

            stripped = api.lines.reject { |line| line.chomp == declaration }.join
            after.merge(evidence: updated.merge(sibling_api: stripped)) == before
          end

          def self.declaration_inputs?(before:, after:, declaration:, facts:)
            before.is_a?(Hash) && after.is_a?(Hash) && declaration.is_a?(String) && facts.is_a?(Hash)
          end
          private_class_method :declaration_inputs?

          def self.original_api?(api:, owner:)
            api.is_a?(String) && api.lines(chomp: true).count("Sibling file: #{owner[:path]}") == 1 &&
              api.lines(chomp: true).count(owner[:definition]) == 1
          end
          private_class_method :original_api?

          def self.static_alias(source_facts:, declaration:, destination:, original:)
            sibling = single_sibling(facts: source_facts)
            return unless sibling

            owner = singleton_owner(source: sibling[:source])
            return unless owner

            singleton = owner.body.body.first
            return unless singleton.body&.body in [Prism::DefNode => definition, Prism::AliasMethodNode => binding]
            return unless static_definition?(definition: definition, original: original)
            return unless static_binding?(binding: binding, definition: definition, declaration: declaration,
                                          destination: destination, original: original)
            return unless sibling_path?(path: sibling[:path], owner: owner.constant_path.name)

            { name: owner.constant_path.name, path: sibling[:path], definition: definition.slice.lines.first.strip }
          end
          private_class_method :static_alias

          def self.single_sibling(facts:)
            siblings = facts[:siblings]
            return unless siblings.is_a?(Array) && siblings.one? && siblings.first.is_a?(Hash)

            sibling = siblings.first
            sibling if sibling.keys.sort == %i[path source] && sibling[:source].is_a?(String) && sibling[:path].is_a?(String)
          end
          private_class_method :single_sibling

          def self.singleton_owner(source:)
            parsed = Prism.parse(source)
            return unless parsed.success?
            return unless parsed.value.statements&.body in [Prism::ModuleNode => owner]
            return unless owner.constant_path.is_a?(Prism::ConstantReadNode)
            return unless owner.body&.body in [Prism::SingletonClassNode => singleton]

            owner if singleton.expression.is_a?(Prism::SelfNode)
          end
          private_class_method :singleton_owner

          def self.static_definition?(definition:, original:)
            definition.receiver.nil? && definition.parameters.nil? && definition.name.to_s == original &&
              !DYNAMIC_NAMES.include?(definition.name) && definition.body&.body&.one? &&
              STATIC_VALUES.any? { |type| definition.body.body.first.is_a?(type) }
          end
          private_class_method :static_definition?

          def self.static_binding?(binding:, definition:, declaration:, destination:, original:)
            return false if DYNAMIC_NAMES.include?(destination.to_sym) || destination == original
            return false if ::Module.method_defined?(destination) || ::Module.private_method_defined?(destination)
            return false unless binding.new_name.is_a?(Prism::SymbolNode) && binding.new_name.slice == destination
            return false unless binding.old_name.is_a?(Prism::SymbolNode) && binding.old_name.slice == original

            binding.slice == declaration && binding.location.start_line == binding.location.end_line &&
              definition.location.end_line < binding.location.start_line
          end
          private_class_method :static_binding?

          def self.sibling_path?(path:, owner:)
            basename = owner.to_s.gsub(/([a-z\d])([A-Z])/, '\\1_\\2').downcase
            path.match?(%r{\Alib/(?:[a-z_]\w*/)*[a-z_]\w*\.rb\z}) && File.basename(path) == "#{basename}.rb"
          end
          private_class_method :sibling_path?

          def self.alias_client_call?(code:, owner:, name:)
            return false unless code.is_a?(String)

            parsed = Prism.parse(code)
            return false unless parsed.success? && parsed.value.statements&.body&.one?

            client = parsed.value.statements.body.first
            return false unless client_owner?(client: client, owner: owner)
            return false unless client.body&.body in [Prism::DefNode => entry]
            return false unless client_entry?(entry: entry)
            return false unless entry.body&.body in [Prism::CallNode => call]

            alias_target_call?(call: call, name: name, owner: owner)
          end
          private_class_method :alias_client_call?

          def self.alias_target_call?(call:, name:, owner:)
            call.name == name && call.receiver.is_a?(Prism::ConstantReadNode) && call.receiver.name == owner &&
              call.arguments.nil? && call.block.nil? && call.call_operator_loc&.slice == '.'
          end
          private_class_method :alias_target_call?

          def self.client_owner?(client:, owner:)
            client.is_a?(Prism::ModuleNode) && client.constant_path.is_a?(Prism::ConstantReadNode) && client.constant_path.name != owner
          end
          private_class_method :client_owner?

          def self.client_entry?(entry:)
            entry.receiver.is_a?(Prism::SelfNode) && entry.parameters.nil? && !DYNAMIC_NAMES.include?(entry.name)
          end
          private_class_method :client_entry?

          def self.disclosed_alias?(document:, destination:, original:)
            text = json_dump(document)
            destination, original = [destination, original].map { |name| Regexp.escape(name) }
            text.match?(/\balias(?:_method)?[ \t]+:?#{destination}(?:[ \t]*,[ \t]*|[ \t]+):?#{original}(?![\w!?])/)
          end
          private_class_method :disclosed_alias?

          private

          def delta_rejection(before:, after:, facts:)
            old_api = before.dig(:evidence, :sibling_api)
            api = after.dig(:evidence, :sibling_api)
            return :comparison_obligations_changed unless old_api.is_a?(String) && api.is_a?(String)

            added = api.lines(chomp: true) - old_api.lines(chomp: true)
            return :comparison_obligations_changed unless added.one? && self.class.declaration_delta?(
              before: before, after: after, declaration: added.first, facts: facts
            )

            nil
          end
        end
      end
    end
  end
end
