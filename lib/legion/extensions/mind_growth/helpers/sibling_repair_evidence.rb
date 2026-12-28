# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Use the same read-only public declaration and proposal checks as
        # Codegen's existing-file repair. Resolve both only after cold selection.
        module SiblingRepairEvidence
          def self.project(code:, siblings:)
            require 'legion/extensions/codegen/helpers/sibling_context'
            require 'legion/extensions/codegen/helpers/sibling_validation'

            { sibling_api:     Legion::Extensions::Codegen::Helpers::SiblingContext.sibling_api_contract(siblings: siblings),
              missing_methods: Legion::Extensions::Codegen::Helpers::SiblingValidation.cross_file_api_mismatches(code: code, siblings: siblings) }
          end
        end
      end
    end
  end
end
