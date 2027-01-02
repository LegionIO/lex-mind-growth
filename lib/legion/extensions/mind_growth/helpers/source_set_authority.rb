# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/retained_repair_use'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # A context locates the original verifier; it never substitutes a saved
        # approval. Every read authenticates the native record in that workspace.
        # Ancestor contexts are accepted only when they match the descriptor
        # chain derived from the authenticated parent context.
        class SourceSetAuthority
          include Legion::Settings::Helper

          def initialize(parent_context: nil, recovery: false, **)
            @local = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
            @local_context = Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.context(
              root: settings[:base_path]
            )
            @parent_context = parent_context
            @contexts = {}
            @ancestor_contexts = []
            @recovery = recovery
          end

          def register(verification_id:, context:)
            validate_known_context!(context: context)
            previous = @contexts[verification_id]
            raise SecurityError, 'Conflicting source verification contexts' if previous && previous != context

            @contexts[verification_id] = context
          end

          # Accept an ancestor context only if it matches the next expected
          # descriptor in the authenticated retained-parent chain. Each
          # accepted ancestor extends the chain for the following one.
          def register_ancestor(context:)
            return unless context.is_a?(Hash) && context[:root].is_a?(String)
            return if @local_context && context[:root] == @local_context[:root]
            return if @parent_context && context[:root] == @parent_context[:root]
            return if @ancestor_contexts.any? { |c| c[:root] == context[:root] }

            tail = @ancestor_contexts.last || @parent_context
            descriptor = tail&.dig(:growth, :local_adoption, :retained_parent)
            validate_ancestor_link!(context: context, descriptor: descriptor)
            @ancestor_contexts << context
          end

          def verified(verification_id:, recovery: @recovery, **)
            context = @contexts[verification_id]
            return search_in_context(verification_id: verification_id, context: context, recovery: recovery) if context

            record = source_record(verifier: @local, verification_id: verification_id, recovery: recovery)
            return record if record

            if @parent_context
              record = search_in_context(verification_id: verification_id, context: @parent_context, recovery: recovery)
              return record if record
            end

            found = nil
            @ancestor_contexts.each do |ctx|
              result = search_in_context(verification_id: verification_id, context: ctx, recovery: recovery)
              next unless result
              raise SecurityError, 'Ambiguous source verification authority' if found

              found = result
            end
            found
          end

          # Root-based matching: the same workspace can have different settings
          # across roles within a single pinned job, so saved verification
          # contexts are matched by workspace root identity, not full equality.
          def validate_known_context!(context:)
            return if @local_context && context[:root] == @local_context[:root]
            return if @parent_context && context[:root] == @parent_context[:root]
            return if @ancestor_contexts.any? { |c| c[:root] == context[:root] }

            raise SecurityError, 'The source verification context is outside the approved ancestry'
          end

          # The descriptor is the previous ancestor's (or parent's)
          # :growth → :local_adoption → :retained_parent. It pins the
          # expected root, worker, feature set, store root, and manifest
          # selection reference. A substituted or cyclic context is rejected.
          def validate_ancestor_link!(context:, descriptor:)
            store = ancestor_store_root
            ref = descriptor.is_a?(Hash) && descriptor[:reference]
            unless descriptor.is_a?(Hash) && descriptor[:schema_version] == 1 &&
                   descriptor[:root] == context[:root] &&
                   context.dig(:growth, :base_path) == context[:root] &&
                   File.realpath(context[:root]) == context[:root] &&
                   descriptor[:feature_set] == context.dig(:growth, :local_adoption, :feature_set) &&
                   ref.is_a?(Hash) && ref[:worker_id] == context.dig(:growth, :local_adoption, :worker_id) &&
                   store && descriptor[:store_root] == store
              raise SecurityError, 'The ancestor context does not match the authenticated descriptor chain'
            end
          end

          def ancestor_store_root
            descriptor = @parent_context&.dig(:growth, :local_adoption, :retained_parent)
            descriptor[:store_root] if descriptor.is_a?(Hash)
          end

          def search_in_context(verification_id:, context:, recovery: @recovery)
            Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.with_verification_context(context: context) do
              source_record(verifier: Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new, verification_id: verification_id, recovery: recovery)
            end
          end

          def source_record(verifier:, verification_id:, recovery: false, **)
            record = verifier.verified(verification_id: verification_id)
            if recovery && !record
              archived = verifier.verification(verification_id: verification_id)
              return verifier.source_verification(verification_id: verification_id) if archived && archived[:record_kind] == 'managed_qualification'
            end
            return record unless record && record[:record_kind] == 'managed_qualification'

            recovery ? verifier.source_verification(verification_id: verification_id) : verifier.source_verified(verification_id: verification_id)
          end
        end
      end
    end
  end
end
