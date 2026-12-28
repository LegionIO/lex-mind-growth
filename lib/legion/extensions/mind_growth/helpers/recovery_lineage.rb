# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/settings'
require 'legion/extensions/mind_growth/helpers/retained_repair_use'
require 'legion/extensions/mind_growth/lineage'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Records the durable lineage events that a recovery or a retention
        # reselection performs. The generation chain keeps its chronological
        # order; an event points the next generation at the generation that
        # became active.
        class RecoveryLineage
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          ACTOR = 'growth-recovery-lineage'

          class << self
            include Legion::JSON::Helper
            include Legion::Logging::Helper

            # A later episode owns its measurements, not a new ancestry ledger.
            # Resolve through the same authenticated parent as native adoption.
            def ledger_path(root:)
              root_path = ::File.realpath(root)
              growth = Legion::Settings[:extensions]&.dig(:mind_growth)
              policy = growth&.fetch(:local_adoption, nil)
              if policy.is_a?(Hash) && policy[:retained_parent]
                raise IOError, 'Lineage workspace does not match its active policy' unless growth[:base_path] == root_path

                retained = Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.inherited_parent(root: root_path, policy: policy)
                root_path = ::File.realpath(retained.fetch(:store_root))
              end
              ::File.join(root_path, 'lineage.jsonl')
            rescue ArgumentError, KeyError => e
              raise IOError, "Retained lineage is unavailable: #{e.message}"
            end

            def rollback_event(root:, rolled_back_from:, restored_generation_id:,
                               selection_ref:, approval_ref:, restart_proof_ref:, actor: ACTOR)
              append_event(
                root: root, event: 'rollback',
                target_generation_id: restored_generation_id,
                identity_payload: { event: 'rollback', target_generation_id: restored_generation_id,
                                    rolled_back_from: rolled_back_from, selection_ref: selection_ref.to_s,
                                    approval_ref: approval_ref.to_s },
                selection_ref: selection_ref.to_s,
                approval_ref: approval_ref.to_s,
                restart_proof_ref: restart_proof_ref.to_s,
                actor: actor
              )
            end

            def reselection_event(root:, reselected_generation_id:, selection_ref:, approval_ref:, actor: ACTOR)
              append_event(
                root: root, event: 'reselection',
                target_generation_id: reselected_generation_id,
                identity_payload: { event: 'reselection', target_generation_id: reselected_generation_id,
                                    selection_ref: selection_ref.to_s, approval_ref: approval_ref.to_s },
                selection_ref: selection_ref.to_s,
                approval_ref: approval_ref.to_s,
                restart_proof_ref: selection_ref.to_s,
                actor: actor
              )
            end

            private

            def append_event(root:, event:, target_generation_id:, identity_payload:,
                             selection_ref:, approval_ref:, restart_proof_ref:, actor:)
              ledger_path = self.ledger_path(root: root)
              ledger = Legion::Extensions::MindGrowth::Lineage::Ledger.new(path: ledger_path)
              records = ledger.read

              target_record = records.find { |r| r[:generation_id] == target_generation_id }
              return rejected(:generation_not_in_chain) unless target_record

              generation_id = Digest::SHA256.hexdigest(json_dump(identity_payload))
              existing = records.find { |r| r[:generation_id] == generation_id }
              return { success: true, status: :already_recorded, event_hash: existing[:record_hash], path: ledger_path } if existing

              previous = records.last
              record_hash = ledger.append_record(
                generation_id:        generation_id,
                parent_generation_id: previous[:generation_id],
                base_snapshot_digest: target_record[:base_snapshot_digest],
                selection_ref:        selection_ref,
                approval_ref:         approval_ref,
                restart_proof_ref:    restart_proof_ref,
                rollback_target:      target_generation_id,
                actor:                actor,
                event:                event
              )
              { success: true, status: :recorded, event_hash: record_hash, path: ledger_path }
            rescue Legion::Extensions::MindGrowth::Lineage::Record::RecordError,
                   Legion::Extensions::MindGrowth::Lineage::ChainIntegrityError,
                   IOError, SystemCallError, Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :record_recovery_lineage_event)
              rejected(:recovery_lineage_unavailable)
            end

            def rejected(reason)
              { success: false, status: :rejected, reason: reason }
            end
          end
        end
      end
    end
  end
end
