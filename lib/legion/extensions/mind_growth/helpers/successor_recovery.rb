# frozen_string_literal: true

require 'digest/sha2'
require 'securerandom'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/check_comparison_attempt'
require 'legion/extensions/mind_growth/helpers/successor_outcome'
require 'legion/extensions/mind_growth/helpers/successor_probe'
require 'legion/extensions/mind_growth/helpers/recovery_lineage'
module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Each step observes the worker's existing binding. A pointer change is
        # not a restart, and a changed request digest alone is not a gain.
        class SuccessorRecovery
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          COMPARISON_IDS = %i[plan_id scorecard_id decision_id].freeze

          def initialize(root:, **)
            @root = File.realpath(root)
            @path = File.join(@root, 'successor-recovery.json')
          end

          def advance(loaded:, **)
            claimed = claim_recovery(loaded: loaded)
            return claimed unless claimed == true

            response = advance_locked(loaded: loaded)
            complete_recovery_claim
            response
          rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError, TypeError, KeyError, SecurityError => e
            handle_exception(e, level: :warn, operation: :successor_recovery)
            { success: false, status: :held, terminal: true, reason: :recovery_unavailable, artifact: @path }
          end

          private

          def claim_recovery(loaded:)
            new_claim = !File.exist?("#{@path}.lock")
            with_recovery_lock do |file|
              @state = File.exist?(@path) ? read_record(path: @path) : {}
              next result if @state[:terminal]

              @persisted_digest = Digest::SHA256.hexdigest(json_dump(@state))
              bytes = file.read(4097) || ''
              prior = bytes.empty? ? nil : json_load(bytes)
              unless bytes.bytesize <= 4096 && ((prior.nil? && new_claim) ||
                     recovery_claim_complete?(prior: prior))
                next recovery_pending
              end

              @claim = { schema_version: 1, attempt_id: SecureRandom.hex(12), state_sha256: @persisted_digest,
                         phase: @state[:status] || 'initial',
                         loaded: if loaded.is_a?(Hash)
                                   loaded.slice(:pid, :reference, :generation_id, :verification_id,
                                                :source_set_sha256, :rolled_back_from)
                                 end }
              write_recovery_claim(file: file, claim: @claim)
              true
            end
          end

          def complete_recovery_claim
            with_recovery_lock do |file|
              verify_recovery_claim!(file: file)
              write_recovery_claim(file: file, claim: @claim.merge(completed_state_sha256: @persisted_digest))
            end
          end

          def recovery_claim_complete?(prior:)
            return false unless prior.is_a?(Hash) && prior[:schema_version] == 1
            return true if prior[:completed_state_sha256] == @persisted_digest

            @state.dig(:recovery_claim, :complete) == true && @state.dig(:recovery_claim, :attempt_id) == prior[:attempt_id]
          end

          def with_recovery_lock
            File.open("#{@path}.lock", File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |file|
              raise IOError, 'Invalid recovery lock' unless file.stat.file? && file.stat.nlink == 1 && file.flock(File::LOCK_EX)

              yield file
            end
          end

          def verify_recovery_claim!(file:)
            raise IOError, 'Recovery claim changed' unless json_load(file.read(4097)) == @claim

            current = File.exist?(@path) ? read_record(path: @path) : {}
            raise IOError, 'Recovery state changed' unless Digest::SHA256.hexdigest(json_dump(current)) == @persisted_digest
          end

          def write_recovery_claim(file:, claim:)
            file.rewind
            file.truncate(0)
            file.write(json_dump(claim))
            file.flush
            file.fsync
          end

          def recovery_pending
            { success: false, status: :held, terminal: false, reason: :recovery_return_unavailable, artifact: @path }
          end

          def advance_locked(loaded:)
            return stop(reason: :invalid_cold_worker) unless valid_loaded_worker?(loaded: loaded)

            @feature_set = loaded[:feature_set] || 'mind_growth_context_v1'

            descriptor = read_record(path: File.join(@root, 'recursion-evidence.json'))
            parent = descriptor.dig(:base, :parent)
            return stop(reason: :invalid_recovery_parent) unless parent.is_a?(Hash)

            proof = recovery_proof(parent: parent, feature_set: @feature_set)
            return stop(reason: :invalid_recovery_parent) unless proof

            bind_recovery(parent: parent, proof: proof)
            return stop(reason: :recovery_parent_changed) if @state[:parent] && @state[:parent] != parent
            return restore(loaded: loaded) if loaded[:rolled_back_from]

            advance_successor(loaded: loaded, descriptor: descriptor, proof: proof)
          rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError, TypeError, KeyError, SecurityError => e
            handle_exception(e, level: :warn, operation: :observe_successor)
            stop(reason: :recovery_evidence_unavailable)
          end

          def valid_loaded_worker?(loaded:)
            loaded.is_a?(Hash) && loaded[:loaded] == true && loaded[:pid] == ::Process.pid &&
              loaded[:reference].is_a?(Hash) && loaded[:reference][:generation_id] == loaded[:generation_id]
          end

          def recovery_proof(parent:, feature_set:)
            feedback_path = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(
              feature_set: feature_set
            ).fetch('feedback').fetch(:path)

            proof = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.execution_evidence(
              kind: parent.fetch(:kind), id: parent.fetch(:id)
            )
            authenticated = Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new.authenticated_parent(reference: parent)
            return unless proof && authenticated && proof[:record_sha256] == parent[:record_sha256] &&
                          authenticated[:record_sha256] == parent[:record_sha256] &&
                          proof[:request] == authenticated[:request] && proof[:scope] == authenticated[:scope] &&
                          proof[:repair] == authenticated[:repair] && proof.dig(:request, :path) == feedback_path &&
                          proof.dig(:request, :selected_baseline).is_a?(Hash)

            proof
          end

          def bind_recovery(parent:, proof:)
            @original = proof.fetch(:selected_baseline)
            @parent = parent
            @feedback_path = proof.dig(:request, :path)
            @job = { canary: proof.fetch(:scope), local_verification: { enabled: true, input_action: 'dispatch',
                                                                        request: proof.fetch(:request), repair: proof.fetch(:repair) } }
          end

          def advance_successor(loaded:, descriptor:, proof:)
            return stop(reason: :wrong_successor) unless selected_successor?(loaded: loaded, descriptor: descriptor, proof: proof)
            return restart(reason: :awaiting_cold_worker) if observed_pid?(pid: loaded[:pid])

            observation = probe(loaded: loaded)
            return stop(reason: :invalid_successor_probe) unless observation
            return activate(loaded: loaded, observation: observation) unless @state[:activation]
            return stop(reason: :successor_not_persistent) unless loaded[:pid] != @state.dig(:activation, :pid) &&
                                                                  observation[:behavior] == @state.dig(:activation, :behavior)

            @state[:restart] = observation
            persist(final: false)
            rollback
          end

          def selected_successor?(loaded:, descriptor:, proof:)
            return false unless successor_generation_matches?(loaded: loaded)

            identity = loaded.slice(:reference, :verification_id, :source_set_sha256)
            return false if @state[:successor] && @state[:successor] != identity

            verified = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verified(verification_id: loaded.fetch(:verification_id))
            return false unless verified_successor?(loaded: loaded, verified: verified, proof: proof)

            winner = descriptor.dig(:second_proposals, :g1)
            binding = verified.fetch(:binding)
            return false unless winner_binding_matches?(winner: winner, binding: binding, descriptor: descriptor, proof: proof)
            return false unless winner_generation_matches?(winner: winner, loaded: loaded)
            return false unless candidate_digest_matches?(loaded: loaded, winner: winner, binding: binding)

            original = original_observation(winner: winner, store: binding[:comparison].fetch(:store))
            return false unless original && (!@state[:original] || @state[:original] == original)

            @state.merge!(parent: @parent, original: original, successor: identity)
            true
          end

          def successor_generation_matches?(loaded:)
            parent_id = @original.dig(:reference, :generation_id)
            parent_id && loaded[:parent_generation_id] == parent_id && loaded[:rollback_target] == parent_id &&
              loaded[:generation_id] != parent_id && loaded[:worker_id] == @original.dig(:reference, :worker_id)
          end

          def verified_successor?(loaded:, verified:, proof:)
            verified.is_a?(Hash) && verified[:approved] == true && verified[:qualified] == true &&
              verified[:classification] == 'model_generated_repair' &&
              verified[:verification_id] == loaded[:verification_id] &&
              verified.dig(:binding, :candidate_id) == loaded[:candidate_id] &&
              measured_gain?(proof: proof, verified: verified)
          end

          def winner_binding_matches?(winner:, binding:, descriptor:, proof:)
            return false unless winner.is_a?(Hash) && binding[:comparison].is_a?(Hash) && binding[:request] == proof[:request]

            outcome = Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome.new(root: @root).winner(parent: @parent)
            outcome[:promotable] && outcome.slice(*COMPARISON_IDS) == descriptor.slice(*COMPARISON_IDS) &&
              outcome[:qualification_id] == descriptor.dig(:qualifications, :g1) &&
              binding[:comparison].slice(:reference, :candidate_sha256) == winner.slice(:reference, :candidate_sha256)
          end

          def winner_generation_matches?(winner:, loaded:)
            winner.dig(:reference, :parent) == @parent &&
              winner[:reference][:generation_id] == loaded[:producer_generation_id] &&
              winner[:reference][:artifact_sha256] == loaded[:producer_artifact_sha256] &&
              loaded[:producer_parent] == @parent.slice(:kind, :id)
          end

          def candidate_digest_matches?(loaded:, winner:, binding:)
            loaded[:source_digests].fetch(@feedback_path) == winner[:candidate_sha256] &&
              binding[:candidate_digests].transform_keys(&:to_s) == { @feedback_path => winner[:candidate_sha256] }
          end

          def measured_gain?(proof:, verified:)
            before = proof.dig(:execution, :stages, :specs, :evidence, :examples)
            after = verified.dig(:candidate, :stages, :specs, :evidence, :examples)
            return false unless before.is_a?(Array) && after.is_a?(Array) && before.any? { |row| row[:status] == 'failed' }

            before.map { |row| row.fetch(:id) }.sort == after.map { |row| row.fetch(:id) }.sort && after.all? { |row| row[:status] == 'passed' }
          end

          def original_observation(winner:, store:)
            reference = winner.fetch(:reference)
            return unless store == File.join(@root, 'comparison-arms', reference.fetch(:arm_id))

            proposal = read_record(path: File.join(store, "repair-#{@parent[:id]}.json"), sha256: reference.fetch(:artifact_sha256))
            binding = proposal.fetch(:binding)
            context = binding.fetch(:comparison_execution)
            return unless context.dig(:loaded, :reference) == @original[:reference] &&
                          context.dig(:loaded, :source_set_sha256) == @original[:source_set_sha256]
            return unless binding[:input_sha256] == winner[:input_sha256] && proposal.dig(:native_metadata, :request_id) == winner[:request_id]

            { pid: context.fetch(:producer_pid), behavior: { input_sha256: winner[:input_sha256] } }
          end

          def behavior(input:, mechanism:)
            raise IOError, 'Missing request observation' unless input.is_a?(String) && input.match?(/\A[0-9a-f]{64}\z/)
            raise IOError, 'Inconsistent request output' unless mechanism.dig(:request_input, :output_sha256) == input

            # v1 nested-call invariant: location_input output equals the delivered input.
            # Schema 2 feature sets use versioned preparation traces; the context
            # method output may differ (e.g. v3 prepare_verification_input).
            if !(@feature_set && @feature_set != 'mind_growth_context_v1') && mechanism.dig(:location_input, :output_sha256) != input
              raise IOError, 'Inconsistent location output'
            end

            { input_sha256: input }
          end

          def probe(loaded:)
            result = Legion::Extensions::MindGrowth::Helpers::SuccessorProbe.new(root: @root).call(loaded: loaded, job: @job, parent: @parent)
            return unless result[:success] == true

            path = result.fetch(:invocation)
            digest = Digest::SHA256.file(path).hexdigest
            return unless path == File.join(@root, "successor-invocation-#{digest}.json")

            artifact = read_record(path: path, sha256: digest)
            artifact_feature_set = artifact[:feature_set] || 'mind_growth_context_v1'
            return unless artifact.slice(:pid, :reference, :source_set_sha256) == loaded.slice(:pid, :reference, :source_set_sha256)
            return unless artifact_feature_set == @feature_set

            observed = behavior(input: artifact.fetch(:input_sha256), mechanism: artifact.fetch(:mechanism))
            { invocation: path, pid: loaded[:pid], behavior: observed }
          end

          def activate(loaded:, observation:)
            return stop(reason: :no_successor_gain) unless observation[:behavior][:input_sha256] != @state.dig(:original, :behavior, :input_sha256)

            outcome = Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome.new(root: @root).record_activation(
              loaded: loaded, invocation: observation[:invocation]
            )
            return stop(reason: :activation_not_recorded) unless outcome[:success] == true && outcome[:generation_id] == loaded[:generation_id]

            @state[:activation] = observation.merge(record_hash: outcome.fetch(:record_hash))
            restart(reason: :activation_recorded)
          end

          def rollback
            expected = @state.dig(:successor, :reference, :generation_id)
            target = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.rollback(expected_generation_id: expected)
            return stop(reason: :rollback_mismatch) unless target[:success] == true && restored_target?(target: target)

            @state[:rollback] = target.slice(:generation_id, :selected_manifest_sha256, :source_set_sha256, :rolled_back_from)
            restart(reason: :rolled_back)
          end

          def restored_target?(target:)
            target.is_a?(Hash) && target[:generation_id] == @original.dig(:reference, :generation_id) &&
              target[:selected_manifest_sha256] == @original.dig(:reference, :manifest_sha256) &&
              target[:source_set_sha256] == @original[:source_set_sha256] &&
              target[:rolled_back_from] == @state.dig(:successor, :reference, :generation_id)
          end

          def restore(loaded:)
            return stop(reason: :rollback_mismatch) unless @state[:restart] && restored_target?(target: loaded)
            return stop(reason: :rollback_changed) if @state[:rollback] && @state[:rollback] !=
                                                                           loaded.slice(:generation_id, :selected_manifest_sha256, :source_set_sha256,
                                                                                        :rolled_back_from)
            return restart(reason: :awaiting_cold_worker) if observed_pid?(pid: loaded[:pid])

            observation = probe(loaded: loaded)
            return stop(reason: :behavior_not_restored) unless observation && observation[:behavior] == @state.dig(:original, :behavior) &&
                                                               observation[:behavior] != @state.dig(:restart, :behavior)

            @state.merge!(rollback: loaded.slice(:generation_id, :selected_manifest_sha256, :source_set_sha256, :rolled_back_from),
                          restoration: observation, terminal: true, status: 'recovered', reason: 'original_behavior_restored')
            lineage = Legion::Extensions::MindGrowth::Helpers::RecoveryLineage.rollback_event(
              root:                   @root,
              rolled_back_from:       @state.dig(:successor, :reference, :generation_id),
              restored_generation_id: @state.dig(:rollback, :generation_id),
              selection_ref:          @state.dig(:rollback, :selected_manifest_sha256).to_s,
              approval_ref:           @state.dig(:successor, :verification_id).to_s,
              restart_proof_ref:      observation[:invocation].to_s
            )
            return stop(reason: :recovery_lineage_unavailable) unless lineage[:success] == true

            persist
          end

          def observed_pid?(pid:)
            %i[original activation restart].any? { |key| @state.dig(key, :pid) == pid }
          end

          def restart(reason:)
            @state.merge!(terminal: false, status: 'restart_required', reason: reason.to_s)
            persist
          end

          def stop(reason:)
            @state.merge!(terminal: true, status: 'held', reason: reason.to_s)
            persist
          end

          def result
            { success: @state[:status] != 'held', status: @state.fetch(:status).to_sym, terminal: @state.fetch(:terminal),
              reason: @state.fetch(:reason).to_sym, artifact: @path }
          end

          def read_record(path:, sha256: nil)
            raise IOError, 'Invalid recovery evidence' unless File.file?(path) && File.realpath(path) == path

            bytes = File.binread(path)
            raise IOError, 'Changed recovery evidence' if sha256 && Digest::SHA256.hexdigest(bytes) != sha256

            record = json_load(bytes)
            raise IOError, 'Invalid recovery record' unless record.is_a?(Hash)

            record
          end

          def persist(final: true)
            temp = "#{@path}.#{SecureRandom.hex(12)}.tmp"
            with_recovery_lock do |claim|
              verify_recovery_claim!(file: claim)
              @state[:recovery_claim] = { attempt_id: @claim.fetch(:attempt_id), complete: final }
              bytes = json_dump(@state)
              File.open(temp, 'wx', 0o600) do |file|
                file.write(bytes)
                file.flush
                file.fsync
              end
              File.rename(temp, @path)
              File.open(@root, File::RDONLY, &:fsync)
              @persisted_digest = Digest::SHA256.hexdigest(bytes)
            end
            result
          ensure
            File.unlink(temp) if temp && File.exist?(temp)
          end
        end
      end
    end
  end
end
