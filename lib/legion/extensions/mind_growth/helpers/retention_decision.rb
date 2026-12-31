# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/recovery_evidence_reader'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'
require 'legion/extensions/mind_growth/helpers/trial_verdict'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # The durable retention decision. Growth owns this receipt: it decides
        # whether an approved, drilled successor becomes the durable parent.
        # The decision is bound to the frozen trial verdict (native-backed) and
        # the selected package's frozen retention rule. A retention decision
        # cannot rewrite the verdict or the original three-case Eval outcome.
        class RetentionDecision
          DECISION_RECEIPT    = 'retention-decision.json'
          ACTIVATION_RECEIPT  = 'retention-activation.json'
          USE_RECEIPT         = 'retention-use-confirmed.json'
          DECISIONS           = %w[retained deferred declined].freeze
          DIGEST              = /\A[0-9a-f]{64}\z/

          class << self
            include Legion::JSON::Helper
            include Legion::Logging::Helper
            include Legion::Settings::Helper

            # ── Lifecycle entry point ────────────────────────────────────
            # Authenticates recovery evidence on disk, drives confirmation
            # advancement, freezes the verdict from native receipts, records
            # the decision under the selected frozen rule, and activates the
            # exact winner when retained. Idempotent and resumable: returns
            # :pending when confirmation is still in progress, resumes a
            # crashed activation after decision persistence.
            def advance(root:, enrollment:, recovery:)
              root_path = authenticated_root(root: root)
              return rejected(:invalid_workspace) unless root_path

              evidence = Legion::Extensions::MindGrowth::Helpers::RecoveryEvidenceReader.authenticate(
                root: root_path, artifact: recovery.is_a?(Hash) ? recovery[:artifact] : nil
              )
              return rejected(:recovery_not_verified) unless evidence

              parent = evidence[:parent]

              # Resume existing decision (may need to complete activation)
              existing = read(root: root_path)
              if existing && existing[:decision] == 'retained'
                return resume_retained(root: root_path, existing: existing, evidence: evidence,
                                       enrollment: enrollment)
              end
              return { success: true, status: :already_recorded, **existing } if existing

              confirmation = confirmation_verdict(root: root_path, parent: parent, enrollment: enrollment)
              return confirmation unless confirmation[:verdict]

              verdict = confirmation[:verdict]

              materials = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.retention_materials(enrollment: enrollment)
              decision, reason = decide(verdict: verdict, rule: materials.fetch(:rule))

              payload = decision_payload(
                decision: decision, reason: reason, parent: parent,
                enrollment: enrollment, verdict: verdict,
                materials: materials, recovery: recovery
              )
              path = persist_receipt(root: root_path, name: DECISION_RECEIPT, payload: payload)

              result = { success: true, status: :recorded, decision: decision, reason: reason,
                         decision_id: payload[:decision_id], path: path }

              if decision == 'retained'
                activation = activate_winner(root: root_path, verdict: verdict, evidence: evidence)
                return rejected(:activation_failed) unless activation[:success]

                result[:activation] = activation.slice(:generation_id, :selection_id, :manifest_sha256, :verification_id)
                result[:confirm_use_contract] = build_confirm_use_contract(activation: activation, verdict: verdict, enrollment: enrollment)
              end

              result
            rescue Errno::EEXIST => e
              handle_exception(e, level: :warn, operation: :advance_retention_decision)
              replay = read(root: root)
              replay ? { success: true, status: :already_recorded, **replay } : rejected(:decision_already_recorded)
            rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError, KeyError, TypeError => e
              handle_exception(e, level: :warn, operation: :advance_retention_decision)
              rejected(:retention_decision_unavailable)
            end

            # ── Confirm use in next repair ─────────────────────────────
            # The next repair lives in a DIFFERENT trial root with its own
            # workspace and job context. confirm_use authenticates the prior
            # retained decision in this root using its saved retained_context,
            # then requires a live process-local RetainedRepairUse observation
            # proving actual invocation of the retained feedback method during
            # the new trial's repair dispatch. Disk-only replay or editable
            # JSON alone cannot manufacture this observation.
            #
            # next_repair must supply:
            #   generation_id:          SHA-256 of the new repair proposal
            #   parent_generation_id:   must equal the activated retained generation
            #   parent_evaluation_id:   the evaluation parent in the new trial root
            #   next_root:              absolute path to the new trial workspace
            #   artifact_path:          absolute path to repair-{parent_id}.json
            #   artifact_sha256:        SHA-256 of that file
            #   observation:            RetainedRepairUse instance (process-local)
            def confirm_use(root:, enrollment:, next_repair:)
              decision = read(root: ::File.realpath(root))
              return rejected(:decision_not_recorded) unless decision
              return rejected(:decision_not_retained) unless decision[:decision] == 'retained'
              return rejected(:retained_context_missing) unless decision[:retained_context].is_a?(Hash)

              require 'legion/extensions/mind_growth/helpers/retained_repair_use'
              root_path = nil
              Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.with_context(root: root, decision: decision) do
                workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
                root_path = workspace[:path] if workspace[:success] && workspace[:path] == ::File.realpath(root)
              end
              return rejected(:invalid_workspace) unless root_path

              activation = read_receipt(root: root_path, name: ACTIVATION_RECEIPT)
              return rejected(:activation_missing) unless activation
              return rejected(:use_already_confirmed) if ::File.exist?(::File.join(root_path, USE_RECEIPT))

              observation = next_repair[:observation]
              return rejected(:use_observation_missing) unless observation.is_a?(Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse)

              validated = validate_repair_artifact(activation: activation, enrollment: enrollment,
                                                   next_repair: next_repair, observation: observation)
              return validated unless validated[:success]

              payload = {
                success: true, status: 'confirmed',
                retained_generation_id: activation[:generation_id],
                retained_candidate_sha256: activation[:candidate_sha256],
                next_repair_generation_id: validated[:generation_id],
                next_repair_parent_generation_id: next_repair[:parent_generation_id],
                next_root: next_repair[:next_root],
                artifact_path: next_repair[:artifact_path],
                artifact_sha256: next_repair[:artifact_sha256],
                native_request_id: validated[:native_request_id],
                retained_source_digest: validated[:retained_source_digest],
                feedback_target: validated[:feedback_target],
                invocation_sha256: validated[:invocation_sha256],
                confirmed_at: ::Time.now.utc.iso8601
              }
              persist_receipt(root: root_path, name: USE_RECEIPT, payload: payload)
              payload
            rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError, KeyError, TypeError => e
              handle_exception(e, level: :warn, operation: :confirm_retention_use)
              rejected(:confirm_use_unavailable)
            end

            # ── Retained gain reporting gate ────────────────────────────
            def gain_reported?(root:)
              root_path = ::File.realpath(root)
              decision = read(root: root_path)
              return { success: true, reported: false, reason: :no_decision } unless decision
              return { success: true, reported: false, reason: :not_retained } unless decision[:decision] == 'retained'

              activation = read_receipt(root: root_path, name: ACTIVATION_RECEIPT)
              return { success: true, reported: false, reason: :not_activated } unless activation

              use = read_receipt(root: root_path, name: USE_RECEIPT)
              return { success: true, reported: false, reason: :use_not_confirmed } unless use

              ok = use[:retained_generation_id] == activation[:generation_id] &&
                   use[:next_repair_parent_generation_id] == activation[:generation_id] &&
                   use[:status] == 'confirmed' &&
                   use[:native_request_id].is_a?(String) && !use[:native_request_id].empty? &&
                   checksum?(use[:retained_source_digest]) &&
                   checksum?(use[:invocation_sha256])
              { success: true, reported: ok, reason: ok ? :confirmed : :use_receipt_invalid }
            rescue IOError, SystemCallError, Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :gain_reported)
              { success: true, reported: false, reason: :unavailable }
            end

            # ── Read decision (read-only) ──────────────────────────────
            def read(root:)
              root_path = ::File.realpath(root)
              path = ::File.join(root_path, DECISION_RECEIPT)
              return nil unless ::File.file?(path) && ::File.realpath(path) == path

              payload = json_load(::File.binread(path))
              return nil unless payload.is_a?(Hash) && DECISIONS.include?(payload[:decision]) &&
                                checksum?(payload[:decision_id]) &&
                                payload[:decision_id] == Digest::SHA256.hexdigest(json_dump(payload.except(:decision_id)))

              payload
            rescue IOError, SystemCallError, Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :read_retention_decision)
              nil
            end

            # Recompute the decision from the authenticated frozen verdict.
            # A decline/defer cannot be relabeled to authorize a retained winner.
            def matches_verdict?(decision:, verdict:)
              return false unless decision.is_a?(Hash) && verdict.is_a?(Hash) &&
                                  decision[:schema_version] == 2 && decision[:owner] == 'growth'

              expected, reason = decide(verdict: verdict, rule: verdict.fetch(:rule))
              fields = %i[parent enrollment verdict_id verdict_sha256 rule_pin native_outcome confirmation_status]
              decision[:decision] == expected && decision[:reason] == reason && decision.slice(*fields) == verdict.slice(*fields)
            end

            # ── Read-only confirmation refusal inspection ──────────────
            # Returns a held disposition only for a genuinely recorded,
            # authenticated terminal refusal in the confirmation panel.
            # Never writes state, never fabricates a verdict or decision.
            # Requires the owning trial's scoped Settings context (enrollment).
            def confirmation_disposition(root:)
              root_path = ::File.realpath(root)
              workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
              return unless workspace[:success] && workspace[:path] == root_path

              enrollment = settings.dig(:local_verification, :enrollment)
              return unless enrollment.is_a?(Hash)

              recovery_artifact = ::File.join(root_path, Legion::Extensions::MindGrowth::Helpers::RecoveryEvidenceReader::RECOVERY_FILE)
              return unless ::File.file?(recovery_artifact) && ::File.realpath(recovery_artifact) == recovery_artifact

              evidence = Legion::Extensions::MindGrowth::Helpers::RecoveryEvidenceReader.authenticate(
                root: root_path, artifact: recovery_artifact
              )
              return unless evidence

              require 'legion/extensions/mind_growth/helpers/successor_confirmation'
              confirmation = Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation.new(root: root_path)
              panel = confirmation.read(parent: evidence[:parent], enrollment: enrollment)
              return unless panel.is_a?(Hash) && panel[:terminal] == true && panel[:status].to_s == 'unassessed'

              { status: :held, reason: panel[:reason], reference: panel[:reference] }
            rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError, KeyError, TypeError,
                   Legion::Extensions::Eval::Helpers::CheckComparisonError => e
              handle_exception(e, level: :warn, operation: :confirmation_disposition)
              nil
            end

            private

            # ── Workspace authentication ───────────────────────────────
            def authenticated_root(root:)
              path = ::File.realpath(root)
              workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
              return path if workspace[:success] && workspace[:path] == path

              handle_exception(StandardError.new('workspace mismatch'), level: :warn, operation: :authenticated_root)
              nil
            rescue SystemCallError => e
              handle_exception(e, level: :warn, operation: :authenticated_root)
              nil
            end

            # ── Resume retained decision after crash ───────────────────
            def resume_retained(root:, existing:, evidence:, enrollment:)
              # Always revalidate the verdict matches the enrollment and evidence,
              # even when activation receipt is already present.
              verdict = Legion::Extensions::MindGrowth::Helpers::TrialVerdict.read(root: root, parent: evidence[:parent], enrollment: enrollment)
              return rejected(:verdict_unavailable) unless verdict
              return rejected(:verdict_enrollment_mismatch) unless verdict[:enrollment] == enrollment.slice(:trial_id, :package_root, :package_sha256)

              activation = read_receipt(root: root, name: ACTIVATION_RECEIPT)
              if activation && activation[:success]
                # Verify activation binds the same winner as the verdict
                return rejected(:activation_winner_mismatch) unless activation[:candidate_sha256] == verdict.dig(:native_outcome, :candidate_sha256)

                return {
                  success: true, status: :already_recorded, **existing,
                  activation: activation.slice(:generation_id, :selection_id, :manifest_sha256, :verification_id),
                  confirm_use_contract: build_confirm_use_contract(activation: activation, verdict: verdict, enrollment: enrollment)
                }
              end

              # Activation was not completed; resume
              activation = activate_winner(root: root, verdict: verdict, evidence: evidence)
              return rejected(:activation_failed) unless activation[:success]

              {
                success: true, status: :activation_resumed, **existing,
                activation: activation.slice(:generation_id, :selection_id, :manifest_sha256, :verification_id),
                confirm_use_contract: build_confirm_use_contract(activation: activation, verdict: verdict, enrollment: enrollment)
              }
            end

            # Advance one slot; only complete native evidence can freeze a verdict.
            def confirmation_verdict(root:, parent:, enrollment:)
              require 'legion/extensions/mind_growth/helpers/successor_confirmation'
              confirmation = Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation.new(root: root)
              advanced = confirmation.advance(parent: parent, enrollment: enrollment)
              return { success: true, status: :pending, reason: :confirmation_in_progress } if advanced.is_a?(Hash) && advanced[:status].to_s == 'pending'

              panel = confirmation.read(parent: parent, enrollment: enrollment)
              terminal = terminal_panel?(panel)
              verdict = freeze_or_read_verdict(root: root, parent: parent, enrollment: enrollment) if terminal
              return { success: true, verdict: verdict } if verdict

              if advanced.is_a?(Hash) && advanced[:success] == false
                diagnostic = advanced.slice(:status, :reason, :case_id)
                diagnostic[:baseline] = advanced[:baseline].slice(:status, :reason, :stage) if advanced[:baseline].is_a?(Hash)
                return rejected(advanced[:reason] || :confirmation_unavailable).merge(confirmation: diagnostic)
              end
              return rejected(:verdict_unavailable) if terminal

              { success: true, status: :pending, reason: :confirmation_in_progress }
            end

            # :scored and :unavailable are always terminal.
            # :unassessed is terminal only when the reason is a saved refusal
            # or permanent failure — NOT when it is :confirmation_incomplete
            # (meaning slots are still pending).
            def terminal_panel?(panel)
              return false unless panel.is_a?(Hash)

              status = panel[:status].to_s
              return true if %w[scored unavailable].include?(status)
              return false unless status == 'unassessed'

              # :confirmation_incomplete means more slots to advance; not terminal
              panel[:reason].to_s != 'confirmation_incomplete'
            end

            # ── Verdict freeze / read ──────────────────────────────────
            def freeze_or_read_verdict(root:, parent:, enrollment:)
              frozen = Legion::Extensions::MindGrowth::Helpers::TrialVerdict.freeze!(root: root, parent: parent, enrollment: enrollment)
              return frozen if frozen[:success]
              return nil unless frozen[:reason] == :verdict_already_frozen

              Legion::Extensions::MindGrowth::Helpers::TrialVerdict.read(root: root, parent: parent, enrollment: enrollment)
            end

            # ── Decision mapping ───────────────────────────────────────
            def decide(verdict:, rule:)
              return %w[retained both_stages_verified] if verdict[:retention_eligible]

              reason = verdict[:reason].to_s

              if verdict[:outcome] == 'win'
                defer_reasons = Array(rule.dig(:decisions, :defer_reasons))
                return ['deferred', reason] if defer_reasons.include?(reason)
              end

              decline_reasons = Array(rule.dig(:decisions, :decline_reasons))
              ['declined', decline_reasons.include?(reason) ? reason : 'margin_missed']
            end

            # ── Decision payload ───────────────────────────────────────
            def decision_payload(decision:, reason:, parent:, enrollment:, verdict:, materials:, recovery:)
              require 'legion/extensions/mind_growth/helpers/retained_repair_use'
              payload = {
                schema_version: 2, owner: 'growth', decision: decision, reason: reason,
                parent: parent, enrollment: enrollment.slice(:trial_id, :package_root, :package_sha256),
                verdict_id: verdict[:verdict_id], verdict_sha256: verdict[:verdict_sha256],
                rule_pin: materials[:rule_pin],
                native_outcome: verdict[:native_outcome],
                confirmation_status: verdict[:confirmation_status],
                recovery_artifact: recovery[:artifact],
                decided_at: ::Time.now.utc.iso8601
              }
              context = Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.context(
                root: Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve[:path]
              )
              payload[:retained_context] = context if context
              payload[:decision_id] = Digest::SHA256.hexdigest(json_dump(payload))
              payload
            end

            # ── Winner activation ──────────────────────────────────────
            def activate_winner(root:, verdict:, evidence:)
              verification_id = evidence[:verification_id]
              verified = evidence[:verified]
              return rejected(:invalid_winner_verification) unless verification_id && verified

              outcome = verdict[:native_outcome]
              return rejected(:invalid_winner_outcome) unless outcome && checksum?(outcome[:candidate_sha256])

              verified_comparison = verified.dig(:binding, :comparison)
              return rejected(:winner_binding_mismatch) unless verified_comparison.is_a?(Hash) &&
                                                               verified_comparison[:candidate_sha256] == outcome[:candidate_sha256]

              require 'legion/extensions/mind_growth/helpers/local_adoption'
              adoption = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new
              selected = adoption.select(verification_id: verification_id)
              return rejected(:adoption_failed) unless selected[:success] == true &&
                                                       %i[selected already_selected].include?(selected[:status])

              require 'legion/extensions/mind_growth/helpers/recovery_lineage'
              event = Legion::Extensions::MindGrowth::Helpers::RecoveryLineage.reselection_event(
                root: root, reselected_generation_id: selected[:generation_id],
                selection_ref: selected[:selected_manifest_sha256].to_s, approval_ref: verification_id
              )
              return rejected(:activation_lineage_unavailable) unless event[:success] == true

              receipt = {
                success: true, status: :activated, decision: 'retained',
                generation_id: selected[:generation_id], selection_id: selected[:selection_id],
                manifest_sha256: selected[:selected_manifest_sha256],
                verification_id: verification_id,
                candidate_sha256: outcome[:candidate_sha256],
                ledger_event_hash: event[:event_hash], activated_at: ::Time.now.utc.iso8601
              }
              receipt_path = ::File.join(root, ACTIVATION_RECEIPT)
              if ::File.exist?(receipt_path)
                stored = read_receipt(root: root, name: ACTIVATION_RECEIPT)
                return stored if stored && stored[:success] && stored[:generation_id] == receipt[:generation_id]

                return rejected(:activation_generation_mismatch)
              end
              ::File.open(receipt_path, 'wx', 0o400) do |file|
                file.write(json_dump(receipt))
                file.flush
                file.fsync
              end
              receipt
            end

            # ── Confirm use contract ───────────────────────────────────
            def build_confirm_use_contract(activation:, verdict:, enrollment:)
              candidate_sha = activation[:candidate_sha256] ||
                              verdict&.dig(:native_outcome, :candidate_sha256)
              feedback = feedback_target(enrollment: enrollment)
              {
                retained_generation_id:    activation[:generation_id],
                retained_candidate_sha256: candidate_sha,
                feedback_target:           feedback,
                required:                  %i[generation_id parent_generation_id parent_evaluation_id next_root artifact_path artifact_sha256]
              }
            end

            # ── Repair artifact validation ─────────────────────────────
            # Cross-root: authenticates the artifact in the NEW trial root
            # via native CandidateVerification#execution_evidence from that
            # context. Requires a process-local RetainedRepairUse observation
            # proving the retained feedback method was actually invoked during
            # this repair's dispatch, with matching input/reply/publication.
            # Validates RepairProposalCustody, admission marker, retained
            # source at the package-registered feedback target, and consistent
            # selected_baseline references. Never accepts probes, bare lineage,
            # fabricated JSON, or matching IDs alone.
            def validate_repair_artifact(activation:, enrollment:, next_repair:, observation:) # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
              next_repair = {} unless next_repair.is_a?(Hash)
              return rejected(:invalid_next_repair) unless checksum?(next_repair[:generation_id]) &&
                                                           checksum?(next_repair[:parent_generation_id]) &&
                                                           checksum?(next_repair[:parent_evaluation_id])
              return rejected(:next_repair_parent_mismatch) unless next_repair[:parent_generation_id] == activation[:generation_id]

              next_root = next_repair[:next_root]
              return rejected(:invalid_next_root) unless next_root.is_a?(String) && ::File.directory?(next_root) && ::File.realpath(next_root) == next_root

              artifact_path = next_repair[:artifact_path]
              artifact_sha256 = next_repair[:artifact_sha256]
              return rejected(:use_artifact_missing) unless artifact_path.is_a?(String) && !artifact_path.empty? &&
                                                            checksum?(artifact_sha256) &&
                                                            ::File.file?(artifact_path) && ::File.realpath(artifact_path) == artifact_path &&
                                                            artifact_path.start_with?("#{next_root}/")
              return rejected(:use_artifact_altered) unless Digest::SHA256.file(artifact_path).hexdigest == artifact_sha256

              artifact = json_load(::File.binread(artifact_path))
              return rejected(:use_artifact_invalid) unless artifact.is_a?(Hash)
              return rejected(:use_artifact_not_repair) unless artifact[:classification] == 'model_generated_repair' &&
                                                               %w[proposed rejected].include?(artifact[:status])

              # Authenticate the new trial parent via CandidateVerification
              parent_proof = authenticate_next_parent(next_repair: next_repair)
              return rejected(:use_parent_unavailable) unless parent_proof

              # Require process-local observation evidence binding the actual
              # retained method invocation to this proposal's input, reply and
              # publication. Matching IDs or editable JSON alone are insufficient.
              obs_evidence = observation.evidence(proposal: artifact, next_root: next_root)
              return rejected(:use_observation_invalid) unless obs_evidence

              validate_repair_producer_evidence(artifact: artifact, activation: activation,
                                                enrollment: enrollment, next_repair: next_repair,
                                                parent_proof: parent_proof, obs_evidence: obs_evidence)
            end

            # Authenticate the evaluation parent in the new trial root using
            # native CandidateVerification#execution_evidence.
            def authenticate_next_parent(next_repair:)
              require 'legion/extensions/mind_growth/helpers/candidate_verification'
              verifier = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
              verifier.execution_evidence(kind: 'evaluation', id: next_repair[:parent_evaluation_id])
            end

            def validate_repair_producer_evidence(artifact:, activation:, enrollment:, next_repair:, parent_proof:, obs_evidence:) # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
              # Native metadata with real request evidence
              metadata = artifact[:native_metadata]
              return rejected(:use_native_metadata_missing) unless metadata.is_a?(Hash) &&
                                                                   metadata[:request_id].is_a?(String) && !metadata[:request_id].empty? &&
                                                                   metadata[:routing].is_a?(Hash) &&
                                                                   metadata[:tokens].is_a?(Hash) &&
                                                                   metadata[:stop].is_a?(Hash)

              binding = artifact[:binding]
              return rejected(:use_binding_missing) unless binding.is_a?(Hash) && binding[:input_mechanism].is_a?(Hash)

              invocation = obs_evidence[:invocation]
              input_check = validate_retained_input(binding: binding, input_sha256: obs_evidence[:input_sha256])
              return input_check unless input_check[:success]

              # A retained dependency belongs to the selected source vector,
              # even when the next repair edits a different registered feature.
              retained_sha = activation[:candidate_sha256]
              return rejected(:use_retained_source_unknown) unless checksum?(retained_sha)

              return rejected(:use_retained_source_mismatch) unless invocation[:sha256] == retained_sha

              feedback = feedback_target(enrollment: enrollment)
              source_digests = (binding.dig(:selected_baseline, :source_digests) || {}).transform_keys(&:to_s)
              loaded_digest = source_digests[feedback]
              return rejected(:use_retained_source_missing) unless loaded_digest
              return rejected(:use_retained_source_mismatch) unless loaded_digest == retained_sha

              baseline_check = validate_selected_baseline_binding(binding: binding, parent_proof: parent_proof, activation: activation)
              return baseline_check unless baseline_check[:success]

              admission_check = validate_admission_marker(artifact: artifact, binding: binding, next_repair: next_repair)
              return admission_check unless admission_check[:success]

              validate_generation_identity(artifact: artifact, next_repair: next_repair,
                                           metadata: metadata, retained_sha: retained_sha,
                                           feedback: feedback, invocation: invocation)
            end

            def validate_retained_input(binding:, input_sha256:)
              mechanism = binding[:input_mechanism]
              request = mechanism[:request_input]
              return rejected(:use_invocation_mechanism_missing) unless request.is_a?(Hash) && checksum?(request[:sha256])
              return rejected(:use_input_mismatch) unless checksum?(input_sha256) && input_sha256 == binding[:input_sha256] &&
                                                          (!request.key?(:output_sha256) || request[:output_sha256] == binding[:input_sha256])
              return rejected(:use_feedback_mechanism_missing) unless mechanism[:feedback_input].is_a?(Hash) &&
                                                                      checksum?(mechanism.dig(:feedback_input, :sha256))

              { success: true }
            end

            # Both the binding and the parent proof must reference the activated
            # winner. The OR was a bug — matching IDs alone must never prove use.
            def validate_selected_baseline_binding(binding:, parent_proof:, activation:)
              selected = binding[:selected_baseline]
              parent_selected = parent_proof[:selected_baseline]
              return rejected(:use_selected_baseline_missing) unless selected.is_a?(Hash) && parent_selected.is_a?(Hash)

              ref = selected[:reference] || selected
              parent_ref = parent_selected[:reference] || parent_selected
              return rejected(:use_selected_baseline_mismatch) unless ref.is_a?(Hash) && parent_ref.is_a?(Hash)
              return rejected(:use_selected_baseline_mismatch) unless ref[:generation_id] == activation[:generation_id] &&
                                                                      parent_ref[:generation_id] == activation[:generation_id]

              { success: true }
            end

            def validate_admission_marker(artifact:, binding:, next_repair:)
              admission_sha = artifact[:admission_sha256]
              return rejected(:use_admission_missing) unless checksum?(admission_sha)

              parent_binding = binding[:parent]
              return rejected(:use_parent_binding_missing) unless parent_binding.is_a?(Hash) &&
                                                                  parent_binding[:id].is_a?(String) && !parent_binding[:id].empty?

              artifact_dir = ::File.dirname(next_repair[:artifact_path])
              marker_path = ::File.join(artifact_dir, "repair-attempt-#{parent_binding[:id]}.json")
              return rejected(:use_admission_marker_missing) unless ::File.file?(marker_path) && ::File.realpath(marker_path) == marker_path
              return rejected(:use_admission_altered) unless Digest::SHA256.hexdigest(::File.binread(marker_path)) == admission_sha

              { success: true }
            end

            def validate_generation_identity(artifact:, next_repair:, metadata:, retained_sha:, feedback:, invocation:)
              generation_id = artifact[:generation_id]
              return rejected(:use_generation_mismatch) unless checksum?(generation_id) && generation_id == next_repair[:generation_id]

              expected = Digest::SHA256.hexdigest(json_dump(artifact.except(:generation_id)))
              return rejected(:use_generation_mismatch) unless generation_id == expected

              { success: true, generation_id: generation_id, native_request_id: metadata[:request_id],
                retained_source_digest: retained_sha, feedback_target: feedback,
                invocation_sha256: invocation[:sha256] }
            end

            # ── Feedback target from enrollment ────────────────────────
            def feedback_target(enrollment:)
              materials = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.retention_materials(enrollment: enrollment)
              features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: materials[:feature_set])
              features.fetch('feedback')[:path]
            end

            # ── Utilities ──────────────────────────────────────────────
            def persist_receipt(root:, name:, payload:)
              path = ::File.join(root, name)
              ::File.open(path, ::File::WRONLY | ::File::CREAT | ::File::EXCL | ::File::NOFOLLOW, 0o400) do |file|
                file.write(json_dump(payload))
                file.flush
                file.fsync
              end
              ::File.open(root, ::File::RDONLY, &:fsync)
              path
            end

            def read_receipt(root:, name:)
              path = ::File.join(root, name)
              return nil unless ::File.file?(path) && ::File.realpath(path) == path

              json_load(::File.binread(path))
            rescue IOError, SystemCallError, Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :read_retention_receipt)
              nil
            end

            def checksum?(value) = value.is_a?(String) && value.match?(DIGEST)

            def rejected(reason)
              { success: false, status: :rejected, reason: reason }
            end
          end
        end
      end
    end
  end
end
