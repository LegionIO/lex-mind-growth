# frozen_string_literal: true

require 'legion/extensions/mind_growth/contract/templates/pinned_materials'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_literals'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        # Compiled trusted descriptors for reusable parameterized packages.
        # Every entry is Ruby-defined; no caller or plugin registration.
        # ApprovedSourceSet resolves nonstatic feature_set lookups through
        # this catalog. Host fills trial identity deterministically after
        # checking matching trusted owner/method/path.
        class TemplateCatalog
          # Compiled builder modules. Each must define DEFINITION (frozen
          # Hash) and extend PinnedMaterials. Production templates are
          # registered here only when their DEFINITION is complete: all
          # source pins, grounding, causal evidence, and transfer cases
          # must be real sha256 strings, never placeholders.
          BUILDERS = [Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling,
                      Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingLiterals].freeze

          ENTRIES = begin
            entries = BUILDERS.map do |builder|
              definition = builder.const_get(:DEFINITION, false)
              { id:          definition.fetch(:id),
                feature_set: definition.fetch(:feature_set),
                repository:  definition.fetch(:repository),
                features:    definition.fetch(:features),
                builder:     builder }
            end
            entries.sort_by { |entry| [entry[:feature_set], entry[:id]] }.freeze
          end

          # Return all compiled template descriptors in stable order.
          # Each entry: {id:, feature_set:, repository:, features:, builder:}
          def self.entries = ENTRIES

          # Find the first builder whose DEFINITION matches the observed
          # weakness operation. Returns nil when no template supports it.
          def self.builder_for(weakness:)
            ENTRIES.find do |entry|
              feature = entry[:features]['context']
              weakness[:runner_class] == feature[:owner] &&
                weakness[:function] == feature[:method] &&
                weakness[:repository] == entry[:repository]
            end&.fetch(:builder)
          end
        end
      end
    end
  end
end
