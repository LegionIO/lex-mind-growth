# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'securerandom'
require 'legion/json/helper'
require 'legion/extensions/eval/helpers/comparison_store'
require 'legion/extensions/mind_growth/helpers/comparison_baseline'
require 'legion/extensions/mind_growth/helpers/comparison_input'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/feedback_first_comparison_input'
require 'legion/extensions/mind_growth/helpers/sibling_comparison_input'
require 'legion/extensions/mind_growth/helpers/check_comparison_attempt'
require 'legion/extensions/mind_growth/helpers/check_comparison_transfer'
require 'legion/extensions/mind_growth/helpers/transfer_repair'
require 'legion/extensions/mind_growth/helpers/transfer_worker'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Growth enrolls one pair of first attempts. Eval owns all observations,
        # scores and decisions; none of these records authorize activation.
        class SuccessorComparison
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          PROPOSERS = %i[g0 g1].freeze
          ROUTE_FIELDS = %i[provider instance model].freeze
          CODEC = Legion::Extensions::Eval::Helpers::ComparisonCodec

          def initialize(root:, policy:, parent:, **)
            @root = root
            @policy = policy
            @parent = parent
            @attempt = Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new
          end

          def arm(role:, **)
            return unassessed(reason: :invalid_comparison_role) unless PROPOSERS.include?(role)

            with_trial(create: true) do
              enrolled_arm(role: role)
            end
          end

          # A negative G0 submission cannot consume G1's independent first
          # admission. Only the existing signed assignment may identify it.
          def observe_peer(terminal:)
            with_trial(create: false) do
              left = arm_invocation(role: :g0)
              next unassessed(reason: :unbound_first_arm) unless rejected_first_arm?(terminal: terminal, invocation: left)

              # No G0 response, grade or edit is passed to the other proposer.
              result = yield enrolled_arm(role: :g1)
              right = arm_invocation(role: :g1)
              next unassessed(reason: result[:reason] || :unobserved_peer) unless right
              next unassessed(reason: :duplicate_proposal_request) if left[:request_id] == right[:request_id]

              controls = native_control_rejection(controls: { g0: left[:metadata], g1: right[:metadata] })
              delta = comparator_class.new.rejection(
                parent: @proof, bindings: { g0: left[:binding], g1: right[:binding] }, baseline_reference: @baseline[:reference]
              )
              unassessed(reason: :first_arm_rejected, controls_rejection: controls, input_rejection: delta,
                         causal_input_change: delta.nil?, g0: left.except(:binding, :metadata), g1: right.except(:binding, :metadata))
            end
          end

          def compare(proposals:, **)
            return unassessed(reason: :invalid_comparison_proposals) unless proposals.is_a?(Hash)
            return unassessed(reason: :invalid_comparison_proposals) unless PROPOSERS.all? { |role| proposals[role].is_a?(Hash) }

            with_trial(create: false) do
              transfer = Legion::Extensions::MindGrowth::Helpers::CheckComparisonTransfer.new(root: File.join(@root, 'comparison'), cases: reader_cases,
                                                                                              stores: @stores)
              prepared = comparison_record(proposals: proposals, transfer: transfer)
              return prepared unless prepared[:comparison]

              comparison = prepared[:comparison]
              next_slot = pending_slot(comparison: comparison)
              return advance_slot(transfer: transfer, comparison: comparison, slot: next_slot) if next_slot

              score = transfer.score(plan_id: comparison[:plan_id])
              return unassessed(reason: score[:reason] || :comparison_unassessed, scorecard: score) unless score[:status] == 'scored'

              decision = transfer.decide(plan_id: comparison[:plan_id], reveal: comparison[:reveal])
              unless %w[win tie loss].include?(decision[:status]) && decision[:scorecard_id] == score[:scorecard_id]
                return unassessed(reason: decision[:reason] || :comparison_unassessed, decision: decision, scorecard: score)
              end

              persist_evidence(comparison: comparison, scorecard: score, decision: decision)
              { success: true, status: decision[:status], decision: decision, scorecard: score, qualifications: comparison[:qualifications],
                evidence_path: File.join(@root, 'recursion-evidence.json') }
            end
          end

          private

          def enrolled_arm(role:)
            id = @trial[:ids].fetch(role)
            enrollment = @pins.merge(case_id: @trial[:cases].first[:case_id], arm_id: id,
                                     selected_reference: role == :g1 ? @selected : @baseline[:reference])
            { success: true, status: :enrolled, enrollment: enrollment, store: @stores.fetch(id) }
          end

          def arm_invocation(role:)
            arm = enrolled_arm(role: role)
            Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.comparison_invocation(
              parent: @proof, enrollment: arm.fetch(:enrollment), store: arm.fetch(:store)
            )
          end

          def rejected_first_arm?(terminal:, invocation:)
            return false unless invocation in { status: 'rejected', generation_id: String, request_id: String }

            terminal[:artifact] == "repair-#{@parent.fetch(:id)}.json" && terminal[:selection_id] == @selected[:selection_id] &&
              terminal.dig(:worker, :role) == 'g0' && terminal.dig(:worker, :pid) == invocation[:producer_pid] &&
              terminal[:generation_id] == invocation[:generation_id] && terminal[:reason] == invocation[:reason] &&
              @trial.dig(:ids, :g0) != @trial.dig(:ids, :g1) && !@private_store.exists?(name: 'comparison.json')
          end

          def comparison_record(proposals:, transfer:)
            references = PROPOSERS.to_h do |role|
              [role, proposals.fetch(role).slice(:reference, :candidate_sha256, :input_sha256, :request_id)]
            end
            bindings = {}
            native_controls = {}
            reader = Legion::Extensions::MindGrowth::Helpers::CheckComparisonExecutionReader.new(cases: reader_cases, stores: @stores)
            references.each do |role, proposal|
              reason = proposal_rejection(role: role, proposal: proposal, reader: reader, bindings: bindings, native_controls: native_controls)
              return unassessed(reason: reason) if reason
            end
            return unassessed(reason: :duplicate_proposal_request) if references[:g0][:request_id] == references[:g1][:request_id]

            reason = native_control_rejection(controls: native_controls)
            return unassessed(reason: reason) if reason

            reason = comparator_class.new.rejection(parent: @proof, bindings: bindings, baseline_reference: @baseline[:reference])
            return unassessed(reason: reason) if reason
            return { success: true, status: 'tie', reason: :identical_proposals } if references[:g0][:candidate_sha256] == references[:g1][:candidate_sha256]

            digest = CODEC.digest(value: references)
            existing = @private_store.read(name: 'comparison.json')
            return unassessed(reason: :comparison_proposals_changed) if existing && existing[:payload][:proposals_digest] != digest

            reviews = qualify_proposals(references: references, digest: digest)
            return reviews unless reviews[:qualifications]

            if existing
              return unassessed(reason: :comparison_approval_changed) unless existing[:payload][:qualifications] == reviews[:qualifications]

              return { success: true, comparison: existing[:payload] }
            end

            seal_comparison(references: references, transfer: transfer, qualifications: reviews[:qualifications], digest: digest)
          end

          # One independent review per tick. Both must be durable and bound
          # to the same frozen proposals before any transfer generation.
          def qualify_proposals(references:, digest:)
            qualifications = {}
            results = PROPOSERS.to_h { |role| [role, { status: 'unobserved' }] }
            references.each do |role, proposal|
              arm = @trial[:ids].fetch(role)
              name = "qualification-#{arm}.json"
              saved = @private_store.read(name: name)
              return unassessed(reason: :comparison_proposals_changed) if saved && saved[:payload][:proposals_digest] != digest

              result = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.qualify_comparison(
                parent: @parent, reference: proposal[:reference], store: @stores.fetch(arm), candidate_sha256: proposal[:candidate_sha256]
              )
              results[role] = result.slice(:status, :reason, :qualified, :approved, :verification_id)
              unless result in { success: true, qualified: true, approved: true, verification_id: String => id }
                return unassessed(reason: result[:reason] || :comparison_not_approved, arm_id: arm, review: result,
                                  qualification_results: results)
              end
              return unassessed(reason: :invalid_comparison_approval) unless checksum?(id)

              receipt = { proposals_digest: digest, verification_id: id }
              unless saved
                @private_store.write(name: name, payload: receipt)
                return { success: true, status: 'pending', arm_id: arm, verification_id: id }
              end
              return unassessed(reason: :comparison_approval_changed) unless saved[:payload] == receipt

              qualifications[role] = id
            end
            { success: true, qualifications: qualifications }
          end

          def seal_comparison(references:, transfer:, qualifications:, digest:)
            unchanged = { kind: 'unchanged', arm_id: @trial[:ids][:unchanged], parent: @parent }
            digests = { @trial[:ids][:g0]        => references[:g0][:candidate_sha256],
                        @trial[:ids][:g1]        => references[:g1][:candidate_sha256],
                        @trial[:ids][:unchanged] => @source_sha256 }
            reveal = { comparison_id: @trial[:comparison_id], subject_arm_id: @trial[:ids][:g1],
                       comparator_arm_ids: [@trial[:ids][:g0], @trial[:ids][:unchanged]].sort,
                       implementation_digests: digests, nonce: @trial[:nonce] }
            plan = build_plan(digest: CODEC.digest(value: reveal))
            frozen = transfer.freeze(plan: plan)
            return unassessed(reason: frozen[:reason] || :comparison_unavailable) unless frozen[:status] == 'sealed'

            comparison = { plan_id: frozen[:plan_id], plan_record_sha256: frozen[:record_sha256],
                           comparison_id: @trial[:comparison_id], reveal: reveal, digests: digests,
                           references: references, unchanged: unchanged,
                           proposals_digest: digest, qualifications: qualifications, plan: plan }
            @private_store.write(name: 'comparison.json', payload: comparison)
            { success: true, comparison: comparison }
          end

          def proposal_rejection(role:, proposal:, reader:, bindings:, native_controls:)
            reference = proposal[:reference]
            candidate_sha256 = proposal[:candidate_sha256]
            unless reference.is_a?(Hash) && checksum?(candidate_sha256) && checksum?(proposal[:input_sha256]) &&
                   proposal[:request_id].is_a?(String) && !proposal[:request_id].empty?
              return :invalid_comparison_proposal
            end
            return :invalid_comparison_arm unless reference[:arm_id] == @trial[:ids][role] && reference[:parent] == @parent

            admitted = reader.proposal(reference: reference, case_id: @trial[:cases].first[:case_id]) do |binding, metadata|
              bindings[role] = binding
              native_controls[role] = metadata
            end
            proof = admitted&.fetch(:proof)
            return if proof && proof[:implementation_sha256] == candidate_sha256 && proof[:request_id] == proposal[:request_id] &&
                      proof[:input_sha256] == proposal[:input_sha256]

            :comparison_proposal_mismatch
          end

          # Custody authenticates each reply individually. A causal comparison
          # also requires the same executable ceiling and observed route, even
          # when the two proposals happen to contain identical edits.
          def native_control_rejection(controls:)
            first, second = PROPOSERS.map do |role|
              metadata = controls[role]
              return :unbound_comparison_controls unless metadata.is_a?(Hash)

              routing = metadata[:routing]
              limit = metadata[:output_limit]
              return :unbound_comparison_controls unless routing.is_a?(Hash) && ROUTE_FIELDS.all? do |key|
                routing[key].is_a?(String) && !routing[key].strip.empty?
              end
              return :unbound_comparison_controls unless limit in { requested_max_tokens: Integer, effective_max_tokens: Integer }

              { routing: routing.slice(*ROUTE_FIELDS), revision: routing[:model_revision],
                limit: limit.slice(:requested_max_tokens, :effective_max_tokens) }
            end
            return :comparison_output_limit_mismatch unless first[:limit] == second[:limit]
            return :comparison_route_mismatch unless first[:routing] == second[:routing]
            return :comparison_revision_unavailable unless [first, second].all? { |arm| arm[:revision].is_a?(String) && !arm[:revision].strip.empty? }
            return :comparison_revision_mismatch unless first[:revision] == second[:revision]

            nil
          end

          def pending_slot(comparison:)
            @request_ids = comparison[:references].values.map { |proposal| proposal[:request_id] }
            comparison[:plan][:order].find do |slot|
              record = @private_store.read(name: "slot-#{CODEC.digest(value: slot)}.json")
              next true unless record

              result = record[:payload][:evaluation] || record[:payload]
              CODEC.reject!(reason: result[:reason] || :comparison_unassessed) unless result[:status] == 'assessed'
              @request_ids << record[:payload][:request_id]
              false
            end
          end

          def advance_slot(transfer:, comparison:, slot:)
            arm = @trial[:ids].key(slot[:arm_id])
            control = @trial[:cases].find { |row| row[:case_id] == slot[:case_id] }
            implementation = arm == :unchanged ? comparison[:unchanged] : comparison[:references].fetch(arm)[:reference]
            public_control = @policy[:cases].find { |row| row[:case_id] == slot[:case_id] }
            repair = Legion::Extensions::MindGrowth::Helpers::TransferRepair.new(root: @root)
            result = repair.advance(
              plan_id: comparison[:plan_id], arm_id: slot[:arm_id], case_id: slot[:case_id], parent: @parent,
              baseline: control[:baseline], implementation: implementation, control: public_control, store: @stores.fetch(slot[:arm_id])
            )
            proof = repair.read(reference: result[:reference])&.fetch(:proof) if result[:success]
            request_id = proof&.fetch(:request_id, nil)
            unless request_id.is_a?(String) && !request_id.empty? && !@request_ids.include?(request_id)
              reason = result[:reason] || :invalid_transfer_request
              @private_store.write(name:    "slot-#{CODEC.digest(value: slot)}.json",
                                   payload: slot.merge(status: 'unassessed', reason: reason))
              return unassessed(reason: reason, slot: slot)
            end

            evaluated = transfer.evaluate(plan_id: comparison[:plan_id], arm_id: slot[:arm_id],
                                          case_id: slot[:case_id], reference: result[:reference])
            @private_store.write(name:    "slot-#{CODEC.digest(value: slot)}.json",
                                 payload: slot.merge(request_id: request_id, reference: result[:reference], evaluation: evaluated))
            return unassessed(reason: evaluated[:reason] || :comparison_unassessed, slot: slot) unless evaluated[:status] == 'assessed'

            { success: true, status: 'pending', slot: slot, evaluation: evaluated }
          end

          def build_plan(digest:)
            { schema_version: 1, comparison_id: @trial[:comparison_id], arms: @trial[:arms], cases: eval_cases,
              order: @trial[:order], common_pins: @pins[:common_pins], origin_commitment_sha256: digest }
          end

          def eval_cases
            @trial[:cases].map do |row|
              { case_id: row[:case_id], spec_file: row[:spec_file], prelude_file: row[:prelude_file],
                mapping_file: row[:mapping_file], control_file: row[:control_file],
                original_source_sha256: row[:raw_source_sha256], prior_positive_check_ids: row[:prior_positive_check_ids],
                reset_sha256: row[:reset_sha256], shared_parent: @parent }
            end
          end

          def reader_cases
            @trial[:cases].map { |row| row.slice(:case_id, :baseline, :common_pins, :reset_sha256).merge(parent: @parent) }
          end

          def persist_evidence(comparison:, scorecard:, decision:)
            path = File.join(@root, 'recursion-evidence.json')

            evidence = {
              plan_id: comparison[:plan_id], scorecard_id: scorecard[:scorecard_id], decision_id: decision[:decision_id],
              base: { parent: @parent, source_sha256: @source_sha256 },
              second_proposals: comparison[:references], qualifications: comparison[:qualifications],
              comparison_arm_roles: {
                @trial[:ids][:g1] => 'subject', @trial[:ids][:g0] => 'g0', @trial[:ids][:unchanged] => 'unchanged'
              }
            }
            if File.exist?(path)
              CODEC.reject!(reason: :comparison_evidence_changed) unless CODEC.digest(value: json_load(File.binread(path))) == CODEC.digest(value: evidence)
              return
            end
            File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |file|
              file.write(json_dump(evidence))
              file.flush
              file.fsync
            end
            evidence
          end

          def checksum?(value)
            CODEC.checksum?(value: value)
          end

          def with_trial(create:)
            proof = @attempt.authenticated_parent(reference: @parent)
            return unassessed(reason: :invalid_comparison_parent) unless matching_job?(proof: proof)

            @proof = proof
            @selected = proof[:request][:selected_baseline]
            @baseline = @attempt.proposer_baseline(parent: proof)
            return unassessed(reason: :invalid_comparison_lineage) unless @baseline

            @source_sha256 = Digest::SHA256.hexdigest(proof[:sources].values.first)
            @pins = { parent: @parent, reset_sha256: @attempt.reset_sha256(parent: proof), common_pins: @attempt.common_pins(parent: proof) }
            @private_store = Legion::Extensions::Eval::Helpers::ComparisonStore.new(
              root: File.join(@root, 'comparison-private'), bytes: Legion::Extensions::Eval.settings[:comparison][:record_bytes]
            )
            @trial = @private_store.synchronize { load_trial(create: create) }
            @stores = @trial[:arms].to_h { |id| [id, File.join(@root, 'comparison-arms', id)] }
            @stores.each_value { |path| FileUtils.mkdir_p(path, mode: 0o700) }
            yield
          rescue Legion::Extensions::Eval::Helpers::CheckComparisonError => e
            handle_exception(e, level: :warn, operation: :successor_comparison)
            unassessed(reason: e.reason)
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError => e
            handle_exception(e, level: :warn, operation: :successor_comparison)
            unassessed(reason: :comparison_unavailable)
          end

          def matching_job?(proof:)
            return false unless proof && proof.dig(:request, :selected_baseline).is_a?(Hash)
            return false unless @policy.is_a?(Hash) && @policy[:request].is_a?(Hash) && @policy[:repair].is_a?(Hash)
            return false unless @policy[:cases].is_a?(Array) && !@policy[:cases].empty?

            fixed = @policy[:request].except(:run_id, :trial_id, :selected_baseline, :source_root)
            fixed.all? { |key, value| proof[:request][key] == value } &&
              proof[:repair].except(:scope) == @policy[:repair].except(:scope)
          end

          # This private assignment is separate from both the proposer stores
          # and the blind Eval store. It is never an input to a model request.
          def load_trial(create:)
            binding = CODEC.digest(value: { policy: @policy, pins: @pins })
            existing = @private_store.read(name: 'trial.json')
            if existing
              CODEC.reject!(reason: :comparison_enrollment_changed) unless existing[:payload][:binding] == binding
              return existing[:payload]
            end
            CODEC.reject!(reason: :comparison_not_enrolled) unless create

            cases = baseline_cases
            ids = (PROPOSERS + [:unchanged]).to_h { |role| [role, SecureRandom.hex(16)] }
            arms = ids.values.sort
            order = cases.each_with_index.flat_map do |row, index|
              arms.rotate(index).map { |id| { arm_id: id, case_id: row[:case_id] } }
            end
            trial = { binding: binding, comparison_id: SecureRandom.hex(16), nonce: SecureRandom.hex(32),
                      ids: ids, arms: arms, order: order, cases: cases }
            @private_store.write(name: 'trial.json', payload: trial)[:payload]
          end

          def baseline_cases
            baseline = Legion::Extensions::MindGrowth::Helpers::ComparisonBaseline.new(root: @root, parent: @parent)
            @policy[:cases].map do |control|
              result = baseline.prepare(control: control)
              CODEC.reject!(reason: result[:reason] || :comparison_baseline_unavailable) unless result[:success]
              expected = control.dig(:source_file, :sha256)
              CODEC.reject!(reason: :comparison_baseline_mismatch) unless checksum?(expected) && result[:raw_source_sha256] == expected
              CODEC.reject!(reason: :comparison_baseline_mismatch) unless result[:reset_sha256] == @pins[:reset_sha256] &&
                                                                          result[:common_pins] == @pins[:common_pins]

              control.merge(result.slice(:raw_source_sha256, :reset_sha256, :common_pins, :prior_positive_check_ids), baseline: result[:reference])
            end
          end

          def unassessed(reason:, **details) = { success: false, status: 'unassessed', reason: reason, **details }

          # The comparator is a property of the contract: context-selection
          # contracts (the adopted A is the context feature) compare the
          # selector; feedback-first contracts (the adopted A is the feedback
          # feature) compare the feedback mechanism.
          def comparator_class
            baseline = @proof[:selected_baseline]
            return ComparisonInput unless baseline.is_a?(Hash)

            feature_set = baseline[:feature_set] || baseline['feature_set']
            return ComparisonInput unless feature_set.is_a?(String)

            features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: feature_set)
            before = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical(@baseline[:source_digests])
            after = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical(baseline[:source_digests])
            CODEC.reject!(reason: :invalid_comparison_lineage) unless before.is_a?(Hash) && after.is_a?(Hash)
            changed = features.reject { |_, feature| before[feature[:path]] == after[feature[:path]] }
            CODEC.reject!(reason: :invalid_comparison_lineage) unless changed.one?

            role = changed.keys.first
            if Legion::Extensions::MindGrowth::Helpers::TransferWorker.contract_version(context:  features.fetch('context'),
                                                                                        feedback: features.fetch('feedback')) == :codegen_sibling_v1
              CODEC.reject!(reason: :invalid_comparison_lineage) unless role == 'context'
              mechanism = @policy.dig(:input_comparison, :mechanism)
              return SiblingComparisonInput if mechanism.nil?

              predicate = Legion::Extensions::MindGrowth::Helpers::SiblingComparisonInput.for_mechanism(mechanism: mechanism)
              return predicate || CODEC.reject!(reason: :unknown_comparison_mechanism)
            end

            role == 'feedback' ? FeedbackFirstComparisonInput : ComparisonInput
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :comparator_class)
            ComparisonInput
          end
        end
      end
    end
  end
end
