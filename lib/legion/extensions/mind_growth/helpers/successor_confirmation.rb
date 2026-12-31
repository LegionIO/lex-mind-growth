# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'securerandom'
require 'legion/json/helper'
require 'legion/logging'
require 'time'
require 'legion/extensions/eval/helpers/comparison_store'
require 'legion/extensions/eval/helpers/comparison_codec'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/check_comparison_transfer'
require 'legion/extensions/mind_growth/helpers/comparison_baseline'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'
require 'legion/extensions/mind_growth/helpers/successor_outcome'
require 'legion/extensions/mind_growth/helpers/transfer_repair'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Confirms a native 3-case winner on disjoint additional cases using
        # the real TransferRepair→CheckComparisonTransfer→Eval pipeline.
        # Never generates a new first proposal, never modifies original
        # comparison artifacts, and never trusts caller-supplied scores.
        #
        # advance(parent:, enrollment:) performs at most one pending transfer
        # slot per call and returns a resumable status.
        #
        # read(parent:, enrollment:) is strictly read-only and returns only a
        # completely revalidated native result.
        class SuccessorConfirmation
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          CODEC = Legion::Extensions::Eval::Helpers::ComparisonCodec
          STORE = Legion::Extensions::Eval::Helpers::ComparisonStore
          ERRORS = [Legion::Extensions::Eval::Helpers::CheckComparisonError, Legion::JSON::ParseError,
                    ArgumentError, TypeError, KeyError, IOError, SystemCallError].freeze
          ARM_PREFIX = 'confirmation-arms'
          PRIVATE_ROOT_NAME = 'confirmation-private'
          PUBLIC_ROOT_NAME = 'confirmation'

          def initialize(root:)
            @root = root
            @bytes = Legion::Extensions::Eval.settings[:comparison][:record_bytes]
          end

          # --- Public interface ---

          def advance(parent:, enrollment:)
            context = authenticate_advance_context(parent: parent, enrollment: enrollment)
            return context unless context[:success]

            trial = context[:trial]
            private_store = context[:private_store]

            next_slot = pending_slot(trial: trial, private_store: private_store)
            return finalize(context: context) unless next_slot

            advance_slot(context: context, slot: next_slot)
          rescue *ERRORS => e
            handle_exception(e, level: :warn, operation: :advance_successor_confirmation)
            unavailable(reason: e.respond_to?(:reason) ? e.reason : :confirmation_unavailable)
          end

          def read(parent:, enrollment:)
            context = authenticate_read_context(parent: parent, enrollment: enrollment)
            return context unless context[:success]

            revalidate_result(context: context)
          rescue *ERRORS => e
            handle_exception(e, level: :warn, operation: :read_successor_confirmation)
            unassessed(reason: e.respond_to?(:reason) ? e.reason : :confirmation_unavailable)
          end

          private

          # --- Context authentication ---

          def authenticate_advance_context(parent:, enrollment:)
            return unavailable(reason: :invalid_confirmation_parent) unless parent_reference?(parent)
            return unavailable(reason: :invalid_confirmation_enrollment) unless enrollment.is_a?(Hash) && enrollment[:trial_id].is_a?(String)

            materials = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.retention_materials(enrollment: enrollment)
            rule = materials[:rule]
            rule_pin = materials[:rule_pin]
            cases = materials[:cases]

            unless rule.dig(:winner_confirmation, :planned) == true && cases.is_a?(Array) && !cases.empty?
              return unavailable(reason: :panel_unavailable_at_freeze, rule: rule, rule_pin: rule_pin)
            end

            additional_ids = Array(rule.dig(:winner_confirmation, :additional_case_ids)).sort
            panel_ids = cases.map { |row| row[:case_id] }.sort
            unless panel_ids == additional_ids && panel_ids.uniq.size == panel_ids.size
              return unavailable(reason: :confirmation_case_mismatch, rule: rule,
                                 rule_pin: rule_pin)
            end

            original_case_ids = Array(rule.dig(:native_path, :sealed_case_ids))
            return unavailable(reason: :confirmation_cases_overlap_original, rule: rule, rule_pin: rule_pin) if panel_ids.intersect?(original_case_ids)

            outcome = Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome.new(root: @root).winner(parent: parent)
            return unavailable(reason: :confirmation_requires_winner, rule: rule, rule_pin: rule_pin) unless outcome[:success] && outcome[:promotable]

            evidence = load_evidence(parent: parent)
            return unavailable(reason: :confirmation_evidence_unavailable, rule: rule, rule_pin: rule_pin) unless evidence

            private_store = STORE.new(root: private_root, bytes: @bytes)
            trial = load_or_create_trial(private_store: private_store, parent: parent, evidence: evidence,
                                         cases: cases, enrollment: enrollment, materials: materials)
            return trial.merge(rule: rule, rule_pin: rule_pin) if trial[:success] == false

            trial = normalize_trial(trial: trial)

            { success: true, trial: trial, private_store: private_store, evidence: evidence, outcome: outcome,
              cases: cases, rule: rule, rule_pin: rule_pin, parent: parent, enrollment: enrollment, materials: materials }
          end

          # Strictly read-only: never creates directories or stores.
          def authenticate_read_context(parent:, enrollment:)
            return unavailable(reason: :invalid_confirmation_parent) unless parent_reference?(parent)
            return unavailable(reason: :invalid_confirmation_enrollment) unless enrollment.is_a?(Hash) && enrollment[:trial_id].is_a?(String)

            materials = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.retention_materials(enrollment: enrollment)
            rule = materials[:rule]
            rule_pin = materials[:rule_pin]

            return unavailable(reason: :panel_unavailable_at_freeze, rule: rule, rule_pin: rule_pin) unless rule.dig(:winner_confirmation, :planned) == true

            # Authenticate the original winner still exists and is valid
            outcome = Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome.new(root: @root).winner(parent: parent)
            return unavailable(reason: :confirmation_requires_winner, rule: rule, rule_pin: rule_pin) unless outcome[:success] && outcome[:promotable]

            unless File.directory?(private_root) && File.directory?(public_root)
              return unassessed(reason: :confirmation_incomplete, rule: rule,
                                rule_pin: rule_pin)
            end

            private_store = STORE.read_only(root: private_root, bytes: @bytes)
            trial = normalize_trial(trial: private_store.read(name: 'trial.json')[:payload])
            alias_record = normalize_alias_record(record: private_store.read(name: 'alias-mapping.json')[:payload])
            evidence = load_evidence(parent: parent)
            CODEC.reject!(reason: :confirmation_evidence_unavailable) unless evidence
            expected = confirmation_binding(parent: parent, enrollment: enrollment, materials: materials, evidence: evidence)
            CODEC.reject!(reason: :confirmation_enrollment_changed) unless trial[:binding] == expected && alias_record[:binding] == expected

            # Validate persisted alias binding matches trial
            CODEC.reject!(reason: :confirmation_alias_mismatch) unless trial[:alias_record] == alias_record
            validate_trial!(trial: trial, alias_record: alias_record, materials: materials, evidence: evidence)
            store = STORE.read_only(root: public_root, bytes: @bytes)
            plan = optional_record(store: store, name: 'plan.json')
            return unassessed(reason: :confirmation_incomplete, rule: rule, rule_pin: rule_pin) unless plan

            validate_plan!(plan: plan, trial: trial, parent: parent)

            { success: true, trial: trial, private_store: private_store, outcome: outcome,
              rule: rule, rule_pin: rule_pin, parent: parent, enrollment: enrollment, alias_record: alias_record,
              plan: plan }
          end

          def validate_plan!(plan:, trial:, parent:)
            expected = confirmation_plan(trial: trial, parent: parent)
            return if plan[:payload][:definition] == expected && plan[:payload][:input_digest] == CODEC.digest(value: expected)

            CODEC.reject!(reason: :confirmation_plan_mismatch)
          end

          # --- Evidence loading ---

          def load_evidence(parent:)
            path = File.join(@root, 'recursion-evidence.json')
            return unless File.file?(path) && File.realpath(path) == path

            evidence = json_load(File.binread(path))
            return unless evidence.is_a?(Hash) && evidence[:plan_id].is_a?(String)
            return unless evidence.dig(:base, :parent) == parent

            original_private = STORE.read_only(root: File.join(@root, 'comparison-private'), bytes: @bytes)
            trial_data = original_private.read(name: 'trial.json')[:payload]
            comparison_data = original_private.read(name: 'comparison.json')[:payload]
            roles = evidence[:comparison_arm_roles]
            return unless roles.is_a?(Hash) && roles.size == 3

            implementations = build_original_implementations(evidence: evidence, comparison_data: comparison_data, roles: roles)
            return unless implementations&.size == 3

            evidence.merge(implementations: implementations, original_trial: trial_data, original_comparison: comparison_data)
          rescue *ERRORS => e
            handle_exception(e, level: :warn, operation: :load_confirmation_evidence)
            nil
          end

          def build_original_implementations(evidence:, comparison_data:, roles:)
            source_sha = evidence.dig(:base, :source_sha256)
            parent_ref = evidence.dig(:base, :parent)
            implementations = {}

            roles.each do |arm_id, role|
              arm_str = arm_id.to_s
              role_str = role.to_s # 'subject', 'g0', 'unchanged' — exact names from comparison_arm_roles
              impl = case role_str
                     when 'subject'
                       ref = comparison_data.dig(:references, :g1) || comparison_data.dig(:references, 'g1')
                       build_proposal_impl(ref: ref, arm_str: arm_str, role: role_str)
                     when 'g0'
                       ref = comparison_data.dig(:references, :g0) || comparison_data.dig(:references, 'g0')
                       build_proposal_impl(ref: ref, arm_str: arm_str, role: role_str)
                     when 'unchanged'
                       return nil unless checksum?(source_sha)

                       { implementation_sha256: source_sha,
                         reference: { kind: 'unchanged', arm_id: arm_str, parent: parent_ref },
                         role: role_str, original_arm_id: arm_str }
                     end
              return nil unless impl

              implementations[arm_str] = impl
            end
            implementations
          end

          def build_proposal_impl(ref:, arm_str:, role:)
            return unless ref.is_a?(Hash)

            impl_sha = ref[:candidate_sha256]
            reference = ref[:reference]
            return unless checksum?(impl_sha) && reference.is_a?(Hash)

            { implementation_sha256: impl_sha, reference: reference, role: role, original_arm_id: arm_str }
          end

          # --- Trial management ---

          def load_or_create_trial(private_store:, parent:, evidence:, cases:, enrollment:, materials:)
            binding_digest = confirmation_binding(parent: parent, enrollment: enrollment, materials: materials, evidence: evidence)
            existing = private_store.synchronize { private_store.read(name: 'trial.json') }
            if existing
              CODEC.reject!(reason: :confirmation_enrollment_changed) unless existing[:payload][:binding] == binding_digest
              return existing[:payload]
            end

            create_confirmation_trial(private_store: private_store, parent: parent, evidence: evidence,
                                      cases: cases, binding_digest: binding_digest)
          end

          def create_confirmation_trial(private_store:, parent:, evidence:, cases:, binding_digest:)
            implementations = evidence[:implementations]
            alias_record = private_store.synchronize do
              saved_aliases = private_store.read(name: 'alias-mapping.json')
              if saved_aliases
                record = normalize_alias_record(record: saved_aliases[:payload])
                CODEC.reject!(reason: :confirmation_enrollment_changed) unless record[:binding] == binding_digest
                next record
              end

              mapping = implementations.keys.sort.to_h { |original| [original, SecureRandom.hex(16)] }
              record = build_alias_record(implementations: implementations, arm_mapping: mapping).merge(binding: binding_digest)
              private_store.write(name: 'alias-mapping.json', payload: record)
              record
            end
            arm_mapping = alias_record.fetch(:original_to_confirmation)
            confirmation_arms = arm_mapping.values.sort
            ids = build_trial_ids(role_mapping: alias_record[:role_mapping])

            baseline = Legion::Extensions::MindGrowth::Helpers::ComparisonBaseline.new(root: @root, parent: parent)
            trial_cases = cases.map do |control|
              result = baseline.prepare(control: control)
              unless result[:success]
                return unavailable(reason: result[:reason] || :confirmation_baseline_unavailable,
                                   case_id: control[:case_id], baseline: result)
              end

              control.merge(result.slice(:raw_source_sha256, :reset_sha256, :common_pins, :prior_positive_check_ids),
                            baseline: result[:reference])
            end

            order = trial_cases.each_with_index.flat_map do |row, index|
              confirmation_arms.rotate(index).map { |arm| { arm_id: arm, case_id: row[:case_id] } }
            end

            trial = { binding: binding_digest, comparison_id: SecureRandom.hex(16), nonce: SecureRandom.hex(32),
                      arms: confirmation_arms, order: order, arm_mapping: arm_mapping,
                      arm_aliases: alias_record[:confirmation_to_original], alias_record: alias_record, ids: ids,
                      cases: trial_cases, case_ids: trial_cases.map { |row| row[:case_id] },
                      original_evidence_plan_id: evidence[:plan_id] }
            private_store.synchronize do
              existing = private_store.read(name: 'trial.json')
              if existing
                CODEC.reject!(reason: :confirmation_enrollment_changed) unless existing[:payload][:binding] == binding_digest
                next existing[:payload]
              end

              private_store.write(name: 'trial.json', payload: trial)[:payload]
            end
          end

          def build_alias_record(implementations:, arm_mapping:)
            role_mapping = arm_mapping.to_h { |orig, conf| [conf, implementations[orig][:role]] }
            arm_aliases = arm_mapping.to_h { |orig, conf| [conf, orig] }
            impl_refs = arm_mapping.to_h { |orig, conf| [conf, implementations[orig][:reference]] }
            impl_digests = arm_mapping.to_h { |orig, conf| [conf, implementations[orig][:implementation_sha256]] }

            { original_to_confirmation: arm_mapping, confirmation_to_original: arm_aliases,
              implementation_references: impl_refs, implementation_digests: impl_digests,
              role_mapping: role_mapping }
          end

          def build_trial_ids(role_mapping:)
            ids = {}
            role_mapping.each do |conf_arm, role|
              case role
              when 'subject' then ids[:g1] = conf_arm
              when 'g0'      then ids[:g0] = conf_arm
              when 'unchanged' then ids[:unchanged] = conf_arm
              end
            end
            ids
          end

          def confirmation_binding(parent:, enrollment:, materials:, evidence:)
            CODEC.digest(value: {
                           parent: parent,
                           enrollment: enrollment.slice(:trial_id, :package_root, :package_sha256),
                           rule_pin: materials.fetch(:rule_pin), implementations: evidence.fetch(:implementations),
                           cases: materials.fetch(:cases).sort_by { |row| row.fetch(:case_id) }
                         })
          end

          def normalize_alias_record(record:)
            fields = %i[original_to_confirmation confirmation_to_original implementation_references implementation_digests role_mapping]
            record.merge(record.slice(*fields).transform_values { |mapping| mapping.transform_keys(&:to_s) })
          end

          def normalize_trial(trial:)
            trial.merge(alias_record: normalize_alias_record(record: trial.fetch(:alias_record)),
                        arm_mapping:  trial.fetch(:arm_mapping).transform_keys(&:to_s),
                        arm_aliases:  trial.fetch(:arm_aliases).transform_keys(&:to_s))
          end

          def validate_trial!(trial:, alias_record:, materials:, evidence:)
            mapping = alias_record.fetch(:original_to_confirmation)
            arms = mapping.values.sort
            expected_aliases = build_alias_record(implementations: evidence.fetch(:implementations), arm_mapping: mapping)
            valid = mapping.keys.sort == evidence[:implementations].keys.sort && arms.size == 3 && arms.uniq.size == 3 &&
                    arms.all? { |arm| arm.is_a?(String) && arm.match?(/\A[0-9a-f]{32}\z/) } &&
                    alias_record.except(:binding) == expected_aliases &&
                    trial[:arm_mapping] == mapping && trial[:arm_aliases] == alias_record[:confirmation_to_original] &&
                    trial[:arms] == arms && trial[:ids] == build_trial_ids(role_mapping: alias_record[:role_mapping]) &&
                    trial[:original_evidence_plan_id] == evidence[:plan_id]
            CODEC.reject!(reason: :confirmation_alias_mismatch) unless valid

            validate_panel!(trial: trial, materials: materials, arms: arms)
          end

          def validate_panel!(trial:, materials:, arms:)
            controls = materials.fetch(:cases)
            rows = trial.fetch(:cases)
            ids = controls.map { |row| row.fetch(:case_id) }
            expected_order = ids.each_with_index.flat_map do |id, index|
              arms.rotate(index).map { |arm| { arm_id: arm, case_id: id } }
            end
            valid = ids.uniq.size == ids.size && ids.sort == Array(materials.dig(:rule, :winner_confirmation, :additional_case_ids)).sort &&
                    !ids.intersect?(Array(materials.dig(:rule, :native_path, :sealed_case_ids))) &&
                    trial[:case_ids] == ids && rows.size == controls.size && trial[:order] == expected_order &&
                    controls.zip(rows).all? { |control, row| row.slice(*control.keys) == control }
            CODEC.reject!(reason: :confirmation_case_mismatch) unless valid
          end

          # --- Slot advancement (mirrors SuccessorComparison#advance_slot) ---

          def pending_slot(trial:, private_store:)
            @assessed_request_ids = []
            trial[:order].find do |slot|
              key = CODEC.digest(value: slot)
              record = private_store.read(name: "conf-slot-#{key}.json")
              next true unless record

              result = record[:payload][:evaluation] || record[:payload]
              CODEC.reject!(reason: result[:reason] || :confirmation_unassessed) unless result[:status] == 'assessed'
              @assessed_request_ids << record[:payload][:request_id] if record[:payload][:request_id]
              false
            end
          end

          def advance_slot(context:, slot:)
            trial = context[:trial]
            private_store = context[:private_store]
            context[:parent]
            cases = context[:cases]

            impl_ref = trial[:alias_record][:implementation_references][slot[:arm_id]]
            return unassessed(reason: :confirmation_implementation_missing) unless impl_ref

            trial_case = trial[:cases].find { |row| row[:case_id] == slot[:case_id] }
            return unassessed(reason: :confirmation_case_missing) unless trial_case && trial_case[:baseline]

            public_control = cases.find { |row| row[:case_id] == slot[:case_id] }
            return unassessed(reason: :confirmation_case_missing) unless public_control

            arm_store = File.join(@root, ARM_PREFIX, slot[:arm_id])
            FileUtils.mkdir_p(arm_store, mode: 0o700)
            ensure_confirmation_plan!(context: context)

            result, proof = execute_transfer(context: context, slot: slot, trial_case: trial_case,
                                             public_control: public_control, impl_ref: impl_ref, arm_store: arm_store)
            persist_slot_result(private_store: private_store, context: context, slot: slot, result: result, proof: proof)
          end

          def execute_transfer(context:, slot:, trial_case:, public_control:, impl_ref:, arm_store:)
            repair = Legion::Extensions::MindGrowth::Helpers::TransferRepair.new(root: @root, **transfer_repair_opts(trial: context[:trial]))
            result = repair.advance(
              plan_id: confirmation_plan_id, arm_id: slot[:arm_id], case_id: slot[:case_id],
              parent: context[:parent], baseline: trial_case[:baseline], implementation: impl_ref,
              control: public_control, store: arm_store
            )
            proof = repair.read(reference: result[:reference])&.fetch(:proof) if result[:success]
            [result, proof]
          end

          def persist_slot_result(private_store:, context:, slot:, result:, proof:)
            request_id = proof&.fetch(:request_id, nil)
            key = CODEC.digest(value: slot)

            unless request_id.is_a?(String) && !request_id.empty? && !@assessed_request_ids.include?(request_id)
              reason = result[:reason] || :invalid_confirmation_request
              private_store.write(name: "conf-slot-#{key}.json", payload: slot.merge(status: 'unassessed', reason: reason))
              return unassessed(reason: reason)
            end

            transfer = build_transfer(context: context)
            evaluated = transfer.evaluate(plan_id: confirmation_plan_id, arm_id: slot[:arm_id],
                                          case_id: slot[:case_id], reference: result[:reference])

            slot_record = slot.merge(request_id: request_id, reference: result[:reference], evaluation: evaluated,
                                     transfer_proof: proof.slice(:request_id, :observed_at, :job_ref, :raw_source_sha256,
                                                                 :implementation_sha256))
            private_store.write(name: "conf-slot-#{key}.json", payload: slot_record)
            return unassessed(reason: evaluated[:reason] || :confirmation_unassessed) unless evaluated[:status] == 'assessed'

            { success: true, status: :pending, slot: slot, evaluation: evaluated }
          end

          # --- Confirmation plan (mirrors SuccessorComparison#seal_comparison) ---

          def ensure_confirmation_plan!(context:)
            return if @confirmation_plan_id

            frozen = build_transfer(context: context).freeze(plan: confirmation_plan(trial: context[:trial], parent: context[:parent]))
            CODEC.reject!(reason: frozen[:reason] || :confirmation_plan_unavailable) unless frozen[:status] == 'sealed'

            @confirmation_plan_id = frozen[:plan_id]
          end

          def confirmation_plan(trial:, parent:)
            eval_cases = trial[:cases].map do |row|
              { case_id: row[:case_id], spec_file: row[:spec_file], prelude_file: row[:prelude_file],
                mapping_file: row[:mapping_file], control_file: row[:control_file],
                original_source_sha256: row[:raw_source_sha256], prior_positive_check_ids: row[:prior_positive_check_ids],
                reset_sha256: row[:reset_sha256], shared_parent: parent }
            end

            # Build reveal and hash it like SuccessorComparison#seal_comparison does
            subject_arm = trial[:ids][:g1]
            comparator_arms = [trial[:ids][:g0], trial[:ids][:unchanged]].sort
            impl_digests = trial[:alias_record][:implementation_digests]
            reveal = { comparison_id: trial[:comparison_id], subject_arm_id: subject_arm,
                       comparator_arm_ids: comparator_arms, implementation_digests: impl_digests,
                       nonce: trial[:nonce] }

            common_pins = trial[:cases].first[:common_pins]
            { schema_version: 1, comparison_id: trial[:comparison_id], arms: trial[:arms],
              cases: eval_cases, order: trial[:order], common_pins: common_pins,
              origin_commitment_sha256: CODEC.digest(value: reveal) }
          end

          def confirmation_plan_id
            return @confirmation_plan_id if @confirmation_plan_id

            store = STORE.read_only(root: public_root, bytes: @bytes)
            plan = store.read(name: 'plan.json')
            @confirmation_plan_id = plan[:id]
          end

          # --- Finalization ---

          def finalize(context:)
            trial = context[:trial]
            private_store = context[:private_store]
            rule = context[:rule]
            rule_pin = context[:rule_pin]
            parent = context[:parent]

            transfer = build_transfer(context: context)
            plan_id = confirmation_plan_id

            score = transfer.score(plan_id: plan_id)
            return unassessed(reason: score[:reason] || :confirmation_unassessed, rule: rule, rule_pin: rule_pin) unless score[:status] == 'scored'

            alias_record = trial[:alias_record]
            subject_arm = trial[:ids][:g1]
            comparator_arms = [trial[:ids][:g0], trial[:ids][:unchanged]].sort
            impl_digests = alias_record[:implementation_digests]
            reveal = { comparison_id: trial[:comparison_id], subject_arm_id: subject_arm,
                       comparator_arm_ids: comparator_arms, implementation_digests: impl_digests,
                       nonce: trial[:nonce] }

            decision = transfer.decide(plan_id: plan_id, reveal: reveal)
            unless %w[win tie loss].include?(decision[:status]) && decision[:scorecard_id] == score[:scorecard_id]
              return unassessed(reason: decision[:reason] || :confirmation_unassessed, rule: rule, rule_pin: rule_pin)
            end

            case_results = build_case_results(trial: trial)
            costs = compute_costs(trial: trial, private_store: private_store)
            return unassessed(reason: :confirmation_costs_unknown, rule: rule, rule_pin: rule_pin) unless costs

            evidence = context[:evidence]
            result = {
              status: :scored, parent: parent, trial_id: context[:enrollment][:trial_id],
              reference: { kind: 'successor_confirmation', id: plan_id, record_sha256: score[:record_sha256] },
              artifact_path: File.join(@root, PRIVATE_ROOT_NAME, 'result.json'),
              rule: rule, rule_pin: rule_pin, case_results: case_results,
              implementations: build_implementation_identities(alias_record: alias_record, evidence: evidence),
              native: { plan_id: plan_id, scorecard_id: score[:scorecard_id],
                        decision_id: decision[:decision_id], status: decision[:status] },
              costs: costs,
              receipt: { score:    score.slice(:scorecard_id, :record_sha256, :scores),
                         decision: decision.slice(:decision_id, :record_sha256, :status, :reason) }
            }

            private_store.write(name: 'result.json', payload: result)
            { success: true, **result }
          end

          # --- Read-only revalidation ---

          def revalidate_result(context:)
            trial = context[:trial]
            parent = context[:parent]
            rule = context[:rule]
            rule_pin = context[:rule_pin]
            alias_record = context[:alias_record]

            private_store = context[:private_store]
            result_record = optional_record(store: private_store, name: 'result.json')
            return recorded_refusal(context: context) || unassessed(reason: :confirmation_incomplete, rule: rule, rule_pin: rule_pin) unless result_record

            payload = result_record[:payload]
            return unassessed(reason: :invalid_confirmation_result, rule: rule, rule_pin: rule_pin) unless payload[:status].to_s == 'scored'

            # Validate identity matches enrollment
            return unassessed(reason: :confirmation_trial_mismatch, rule: rule, rule_pin: rule_pin) unless payload[:parent] == parent &&
                                                                                                           payload[:trial_id] == context[:enrollment][:trial_id]

            store = STORE.read_only(root: public_root, bytes: @bytes)
            plan = store.read(name: 'plan.json')
            scorecard = store.read(name: 'scorecard.json')
            decision = store.read(name: 'decision.json')

            native = payload[:native]
            unless plan[:id] == native[:plan_id] && scorecard[:id] == native[:scorecard_id] && decision[:id] == native[:decision_id]
              return unassessed(reason: :confirmation_evidence_changed, rule: rule, rule_pin: rule_pin)
            end

            # Require ALL execution records present and matching implementation digests
            definition = plan[:payload][:definition]
            definition[:order].each do |slot|
              key = CODEC.digest(value: slot)
              execution = store.read(name: "execution-#{key}.json")
              actual_sha = execution[:payload][:proof][:implementation_sha256]
              expected_sha = alias_record[:implementation_digests][slot[:arm_id]]
              return unassessed(reason: :confirmation_implementation_changed, rule: rule, rule_pin: rule_pin) unless actual_sha == expected_sha
            end

            # Recompute case results from native vectors (never trust cached payload)
            case_results = build_case_results(trial: trial)

            # Revalidate costs from actual receipts; unknown = unassessed
            costs = compute_costs(trial: trial, private_store: private_store)
            return unassessed(reason: :confirmation_costs_unknown, rule: rule, rule_pin: rule_pin) unless costs

            {
              success: true, status: :scored,
              reference: payload[:reference], artifact_path: payload[:artifact_path],
              parent: parent, trial_id: payload[:trial_id],
              rule: rule, rule_pin: rule_pin, case_results: case_results,
              implementations: payload[:implementations],
              native: payload[:native], costs: costs, receipt: payload[:receipt]
            }
          end

          # A terminal refusal is an authenticated native record, not a missing
          # result or an arbitrary reason copied into a coordinator slot.
          def recorded_refusal(context:)
            context[:trial][:order].each do |slot|
              key = CODEC.digest(value: slot)
              record = optional_record(store: context[:private_store], name: "conf-slot-#{key}.json")
              return nil unless record

              payload = record[:payload]
              CODEC.reject!(reason: :confirmation_slot_mismatch) unless payload.slice(:arm_id, :case_id) == slot
              result = payload[:evaluation] || payload
              next if result[:status] == 'assessed'
              return nil unless result[:status] == 'unassessed'

              native = if payload[:evaluation]
                         recorded_vector_refusal(context: context, slot: slot, payload: payload)
                       else
                         recorded_transfer_refusal(context: context, slot: slot, reason: result[:reason])
                       end
              return nil unless native

              reference = { kind: 'confirmation_refusal',
                            id:   CODEC.digest(value: { plan_id: context[:plan][:id], slot_id: record[:id], native_id: native[:id] }) }
              return unassessed(reason: result[:reason], terminal: true, reference: reference,
                                parent: context[:parent], trial_id: context[:enrollment][:trial_id],
                                rule: context[:rule], rule_pin: context[:rule_pin])
            end
            nil
          end

          def recorded_transfer_refusal(context:, slot:, reason:)
            return unless %w[invalid_transfer_response invalid_transfer_scope transfer_repair_call_failed transfer_repair_incomplete].include?(reason.to_s)

            arm_root = File.join(@root, ARM_PREFIX, slot[:arm_id])
            return unless File.directory?(arm_root)

            archive = STORE.read_only(root: arm_root, bytes: @bytes)
            key = CODEC.digest(value: slot)
            proposal = optional_record(store: archive, name: "transfer-#{key}.json")
            admission = optional_record(store: archive, name: "transfer-attempt-#{key}.json")
            return unless admission

            request = expected_transfer_request(trial: context[:trial], slot: slot, plan_id: context[:plan][:id])
            return unless recorded_transfer_attempt?(admission: admission[:payload], request: request, frozen_at: context[:plan][:payload][:frozen_at])

            if reason.to_s == 'transfer_repair_incomplete'
              return admission unless proposal || optional_record(store: archive, name: "transfer-invocation-#{key}.json")

              return
            end

            return unless proposal && proposal[:payload] in { status: 'rejected', kind: 'native_growth_transfer_repair', request: ^request }
            return unless proposal[:payload][:reason] == reason.to_s
            return proposal if reason.to_s == 'transfer_repair_call_failed'

            invocation = optional_record(store: archive, name: "transfer-invocation-#{key}.json")
            proposal if invocation && invocation[:payload][:call_id] == admission[:payload][:call_id] &&
                        invocation[:payload][:raw_sha256] == sha(invocation[:payload][:raw].to_s)
          end

          def recorded_transfer_attempt?(admission:, request:, frozen_at:)
            admission[:request] == request && checksum?(admission[:input_sha256]) &&
              admission[:call_id].is_a?(String) && !admission[:call_id].empty? &&
              Time.iso8601(admission[:started_at]) >= Time.iso8601(frozen_at)
          end

          def recorded_vector_refusal(context:, slot:, payload:)
            result = payload[:evaluation]
            return unless result.slice(:arm_id, :case_id, :plan_id) == slot.merge(plan_id: context[:plan][:id])

            store = STORE.read_only(root: public_root, bytes: @bytes)
            key = CODEC.digest(value: slot)
            vector = optional_record(store: store, name: "vector-#{key}.json")
            attempt = optional_record(store: store, name: "attempt-#{key}.json")
            return unless vector && attempt && vector[:id] == result[:vector_id]
            return unless vector[:payload].slice(:arm_id, :case_id, :plan_id, :reason) == result.slice(:arm_id, :case_id, :plan_id, :reason) &&
                          vector[:payload][:assessment_status] == 'unassessed' &&
                          attempt[:payload].slice(:arm_id, :case_id, :plan_id) == slot.merge(plan_id: context[:plan][:id])

            repair = Legion::Extensions::MindGrowth::Helpers::TransferRepair.new(root: @root, **transfer_repair_opts(trial: context[:trial]))
            admitted = repair.read(reference: payload[:reference])
            return unless admitted && attempt[:payload][:input_digest] == CODEC.digest(value: { source: admitted[:source], reference: payload[:reference] })

            vector
          end

          def expected_transfer_request(trial:, slot:, plan_id:)
            row = trial[:cases].find { |item| item[:case_id] == slot[:case_id] }
            control = row.except(:baseline, :prior_positive_check_ids, :raw_source_sha256, :reset_sha256, :common_pins)
            slot.merge(plan_id: plan_id, parent: row[:baseline][:parent], baseline: row[:baseline],
                       implementation: trial[:alias_record][:implementation_references].fetch(slot[:arm_id]),
                       control: control, store: File.join(@root, ARM_PREFIX, slot[:arm_id]))
          end

          def optional_record(store:, name:)
            store.read(name: name)
          rescue Legion::Extensions::Eval::Helpers::CheckComparisonError => e
            raise unless e.reason == 'comparison_record_missing'

            handle_exception(e, level: :warn, operation: :read_pending_confirmation_record)
            nil
          end

          # --- Helpers ---

          def transfer_repair_opts(trial:)
            { private_root: private_root, public_root: public_root,
              arm_prefix: ARM_PREFIX, arm_aliases: trial[:alias_record][:confirmation_to_original] }
          end

          def build_transfer(context:)
            trial = context[:trial]
            parent = context[:parent]
            reader_cases = trial[:cases].map { |row| row.slice(:case_id, :baseline, :common_pins, :reset_sha256).merge(parent: parent) }
            stores = trial[:arms].to_h { |arm| [arm, File.join(@root, ARM_PREFIX, arm)] }

            Legion::Extensions::MindGrowth::Helpers::CheckComparisonTransfer.new(
              root: public_root, cases: reader_cases, stores: stores,
              case_controls: context[:cases], transfer_repair_opts: transfer_repair_opts(trial: trial)
            )
          end

          def build_case_results(trial:)
            store = STORE.read_only(root: public_root, bytes: @bytes)
            scorecard = store.read(name: 'scorecard.json')[:payload]
            subject_arm = trial[:ids][:g1]
            g0_arm = trial[:ids][:g0]
            unchanged_arm = trial[:ids][:unchanged]

            lost = scorecard[:lost_prior_positives] || {}

            trial[:case_ids].map do |case_id|
              subject_passed = vector_passed?(store: store, arm_id: subject_arm, case_id: case_id)
              g0_passed = vector_passed?(store: store, arm_id: g0_arm, case_id: case_id)
              unchanged_passed = vector_passed?(store: store, arm_id: unchanged_arm, case_id: case_id)

              subject_losses = Array(lost[subject_arm.to_sym] || lost[subject_arm])
              protected_losses = subject_losses.count { |loss| loss[:case_id] == case_id }

              { case_id: case_id, subject_passed: subject_passed, g0_passed: g0_passed,
                unchanged_passed: unchanged_passed, protected_losses: protected_losses }
            end
          end

          def vector_passed?(store:, arm_id:, case_id:)
            slot = { arm_id: arm_id, case_id: case_id }
            key = CODEC.digest(value: slot)
            vector = store.read(name: "vector-#{key}.json")
            payload = vector[:payload]
            payload[:assessment_status] == 'assessed' && payload[:checks].all? { |check| check[:status] == 'passed' }
          end

          def build_implementation_identities(alias_record:, evidence:)
            impls = evidence[:implementations]
            subject_orig = alias_record[:confirmation_to_original][alias_record[:role_mapping].key('subject')]
            g0_orig = alias_record[:confirmation_to_original][alias_record[:role_mapping].key('g0')]
            unchanged_orig = alias_record[:confirmation_to_original][alias_record[:role_mapping].key('unchanged')]

            {
              subject:   { reference: impls[subject_orig][:reference], sha256: impls[subject_orig][:implementation_sha256] },
              g0:        { reference: impls[g0_orig][:reference], sha256: impls[g0_orig][:implementation_sha256] },
              unchanged: { reference: impls[unchanged_orig][:reference], sha256: impls[unchanged_orig][:implementation_sha256] }
            }
          end

          def compute_costs(trial:, private_store:)
            by_request = {}
            stores = {}
            trial.fetch(:order).each do |slot|
              key = CODEC.digest(value: slot)
              record = private_store.read(name: "conf-slot-#{key}.json")
              return nil unless record && record[:payload].slice(:arm_id, :case_id) == slot

              payload = record.fetch(:payload)
              id = payload[:request_id]
              return nil unless id.is_a?(String) && !id.empty? && !by_request.key?(id)

              arm = slot.fetch(:arm_id)
              store = stores[arm] ||= STORE.read_only(root: File.join(@root, ARM_PREFIX, arm), bytes: @bytes)
              invocation = store.read(name: "transfer-invocation-#{key}.json")
              tokens = invocation && observed_output(invocation: invocation[:payload], proof: payload[:transfer_proof], request_id: id)
              return nil unless tokens

              by_request[id] = tokens
            end

            return nil if by_request.empty?

            # Every precommitted arm/case above has exactly one native request.
            { output_tokens: by_request.values.sum, max_output_tokens: by_request.values.max, provider_calls: by_request.size, max_revisions: 1 }
          end

          def observed_output(invocation:, proof:, request_id:)
            return unless proof in { request_id: ^request_id, observed_at: String => observed, job_ref: { id: String => call_id } }
            return if call_id.empty? || observed.empty?
            return unless invocation in { request_id: ^request_id, call_id: ^call_id, observed_at: ^observed,
                                          metadata: { request_id: ^request_id, tokens: { output: Integer => tokens } } }

            tokens if tokens.positive?
          end

          def private_root = File.join(@root, PRIVATE_ROOT_NAME)
          def public_root = File.join(@root, PUBLIC_ROOT_NAME)

          def parent_reference?(value)
            value.is_a?(Hash) && value[:kind] == 'evaluation' && checksum?(value[:id]) && checksum?(value[:record_sha256])
          end

          def unavailable(reason:, **details) = { success: false, status: :unavailable, reason: reason, **details }
          def unassessed(reason:, **details) = { success: false, status: :unassessed, reason: reason, **details }
          def checksum?(value) = CODEC.checksum?(value: value)
          def sha(value) = Digest::SHA256.hexdigest(value)
        end
      end
    end
  end
end
