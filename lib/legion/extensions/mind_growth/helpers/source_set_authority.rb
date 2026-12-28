# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/retained_repair_use'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # A context locates the original verifier; it never substitutes a saved
        # approval. Every read authenticates the native record in that workspace.
        class SourceSetAuthority
          def initialize(parent_context: nil, **)
            @local = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
            @parent_context = parent_context
            @contexts = {}
          end

          def register(verification_id:, context:)
            previous = @contexts[verification_id]
            raise ArgumentError, 'Conflicting source verification contexts' if previous && previous != context

            @contexts[verification_id] = context
          end

          def verified(verification_id:, **)
            context = @contexts[verification_id]
            unless context
              record = @local.verified(verification_id: verification_id)
              return record if record || !@parent_context

              context = @parent_context
            end
            Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.with_verification_context(context: context) do
              Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verified(verification_id: verification_id)
            end
          end
        end
      end
    end
  end
end
