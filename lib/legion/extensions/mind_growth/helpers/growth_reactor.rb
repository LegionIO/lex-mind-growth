# frozen_string_literal: true

require 'digest/sha2'
require 'legion/logging'
require 'fileutils'
require 'securerandom'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/helpers/selected_growth_request'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/successor_settings'
require 'legion/extensions/mind_growth/helpers/successor_worker'
require 'legion/extensions/mind_growth/helpers/successor_comparison'
require 'legion/extensions/mind_growth/helpers/successor_recovery'
require 'legion/extensions/mind_growth/helpers/successor_outcome'
require 'legion/extensions/mind_growth/helpers/retention_decision'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Coordinates the successor trial. Worker lifecycle, comparison
        # custody, and outcome persistence remain owned by their helpers; this
        # class sequences their real interfaces exactly once per actor tick.
        class GrowthReactor
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::JSON::Helper

          WAKE_UP_MAP = {
            successor_not_loaded:         :cold_worker_loaded,
            successor_trial_unconfigured: :trial_configuration_ready,
            successor_progress_mismatch:  :progress_reconciled,
            invalid_successor_selection:  :selection_revalidated,
            awaiting_cold_worker:         :cold_worker_loaded
          }.freeze

          def initialize(root:, **)
            @root = root
          end

          # selection is LocalAdoption#pending_selection's symbol-keyed Hash.
          # It is intentionally required so a cold worker cannot invent a
          # generation identity.
          def advance(selection:, **)
            status = selection.fetch(:status).to_sym
            return terminal_rejection if status == :baseline
            return { success: true, status: :restart_required, selection: selection } if status == :restart_required
            return held(:invalid_successor_selection) unless status == :active

            loaded = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded
            terminal = read_terminal
            return terminal if negative_terminal?(terminal: terminal, selection: selection)
            return held(:successor_not_loaded) unless loaded_active?(loaded: loaded, selection: selection)

            return advance_recovery(loaded: loaded) if recovery_started?(loaded: loaded)
            return terminal if terminal && terminal_matches?(terminal: terminal, selection: selection)

            # A contract-enrolled job carries its own trial policy (enrollment,
            # successor, adoption) derived by for_contract.  Use those directly
            # instead of the outer host settings so cold workers observe exact
            # compiled source descriptors and never inherit a stale v3 scope.
            enrolled_job = settings.dig(:local_verification, :enrollment, :job)
            if enrolled_job.is_a?(Hash) && enrolled_job.dig(:local_verification, :enrollment).is_a?(Hash)
              return advance_enrolled(selection: selection, enrolled_job: enrolled_job, loaded: loaded)
            end

            trial = settings.dig(:local_verification, :successor)
            return held(:successor_trial_unconfigured) unless trial.is_a?(Hash)

            job = Legion::Extensions::MindGrowth::Helpers::SelectedGrowthRequest.new.successor(
              policy: trial, loaded: loaded
            )
            return job unless job[:success] == true

            Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.with_job(job: job.fetch(:job)) do
              dispatch_b(selection: selection, trial: trial, job: job.fetch(:job))
            end
          rescue IOError, SystemCallError, SecurityError => e
            handle_exception(e, level: :warn, operation: :advance_growth_reactor)
            held(:reactor_error, error: e.message)
          end

          # The primary process calls this only after SuccessorWorker#resume or
          # #advance returns both proposals. No worker socket, model call, or
          # reader is implemented here.
          def compare(job:, parent:, proposals:, policy: nil, selection: nil, **)
            trial = policy || settings.dig(:local_verification, :successor)
            return held(:successor_trial_unconfigured) unless trial.is_a?(Hash)
            return held(:comparison_proposals_missing) unless proposals.is_a?(Hash) &&
                                                              proposals.key?(:g0) && proposals.key?(:g1)

            sid = selection_id(selection: selection)
            Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.with_job(job: job) do
              comparison = Legion::Extensions::MindGrowth::Helpers::SuccessorComparison.new(
                root: @root, policy: trial, parent: parent
              ).compare(proposals: proposals.slice(:g0, :g1))
              return comparison if comparison[:status].to_s == 'pending'

              outcome = Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome.new(root: @root).record(
                comparison: comparison, proposals: proposals.slice(:g0, :g1), parent: parent
              )
              next outcome if outcome[:status].to_s == 'pending'

              unless outcome[:promotable] == true
                persist_terminal(outcome, selection_id: sid)
                next outcome
              end

              approved = approve_and_select(outcome: outcome, proposal: proposals.fetch(:g1), parent: parent)
              persist_terminal(approved, selection_id: sid)
              approved
            end
          rescue IOError, SystemCallError, SecurityError => e
            handle_exception(e, level: :warn, operation: :compare_growth_successors)
            held(:comparison_error, error: e.message)
          end

          # ── Outcome consumer (next-tick table) ──────────────────────────
          # Every outcome has a durable next action. The orchestrator calls
          # this once per tick after advance/compare returns.
          def consume(result:, selection:)
            result = {} unless result.is_a?(Hash)
            classification = result[:retention].is_a?(Hash) ? :retention : classify(result: result)
            action = case classification
                     when :retention then retention_action(result: result[:retention])
                     when :rejection then rejection_action(result: result, selection: selection)
                     when :held then held_action(result: result)
                     when :tie_loss then tie_loss_action(result: result)
                     when :interrupted then interrupted_action
                     else no_ready_action
                     end
            append_event(classification: classification, action: action, selection: selection, result: result)
            action
          rescue IOError, SystemCallError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :consume_reactor_outcome)
            { next_action: :yield_worker, reason: :consumer_unavailable, wake_up: :actor_tick }
          end

          # Release completed trials only after any winning selection is
          # authenticated. An interrupted activation still owns its slot.
          def recorded_disposition
            decision = Legion::Extensions::MindGrowth::Helpers::RetentionDecision.read(root: @root)
            case decision&.[](:decision)
            when 'retained'
              descriptor = Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.parent_descriptor(root: @root)
              return unless descriptor

              return { status: :closed, reason: :retained, retained_parent: descriptor,
                       reference: { kind: 'retention_decision', id: decision[:decision_id] } }
            when 'deferred', 'declined'
              return { status: :closed, reason: decision[:reason],
                       reference: { kind: 'retention_decision', id: decision[:decision_id] } }
            end

            recovery = read_recovery_state
            terminal = recovery&.dig(:terminal) == true ? recovery : read_terminal
            return unless terminal.is_a?(Hash)

            status = terminal[:status].to_s
            closed = %w[tie loss].include?(status) && terminal[:success] == true && terminal[:promotable] == false
            return unless closed || %w[held invalid missing terminal_rejection].include?(status)

            kind = terminal.equal?(recovery) ? 'successor_recovery' : 'successor_terminal'
            reference = { kind: kind, id: Digest::SHA256.hexdigest(json_dump(terminal)) }
            { status: closed ? :closed : :held, reason: terminal[:reason] || status, reference: reference }
          end

          private

          def negative_terminal?(terminal:, selection:)
            terminal && terminal_matches?(terminal: terminal, selection: selection) &&
              !(terminal[:status].to_s == 'win' && terminal[:promotable] == true)
          end

          # Inherited ancestry alone does not start this trial's recovery drill.
          def recovery_started?(loaded:)
            (loaded[:parent_generation_id] || loaded[:rolled_back_from]) &&
              (read_recovery_state || File.file?(File.join(@root, 'recursion-evidence.json')))
          end

          def advance_recovery(loaded:)
            recovery = Legion::Extensions::MindGrowth::Helpers::SuccessorRecovery.new(root: @root).advance(loaded: loaded)
            return recovery unless recovery[:success] == true && recovery[:terminal] == true && recovery[:status].to_s == 'recovered'

            enrollment = settings.dig(:local_verification, :enrollment)
            return recovery.merge(retention: held(:successor_trial_unconfigured)) unless enrollment.is_a?(Hash)

            retention = Legion::Extensions::MindGrowth::Helpers::RetentionDecision.advance(
              root: @root, enrollment: enrollment, recovery: recovery
            )
            recovery.merge(retention: retention)
          end

          def loaded_active?(loaded:, selection:)
            loaded.is_a?(Hash) && loaded[:loaded] == true && loaded[:pid] == ::Process.pid &&
              loaded[:generation_id] == selection[:generation_id]
          end

          # Contract-enrolled path: the job carries its own enrollment,
          # successor, adoption and limits.  SuccessorSettings.with_job
          # resets outer entries and projects the job's copies so the cold
          # worker observes exactly the compiled descriptors.
          def advance_enrolled(selection:, enrolled_job:, loaded:)
            trial = enrolled_job.dig(:local_verification, :successor)
            return held(:successor_trial_unconfigured) unless trial.is_a?(Hash)

            # The enrolled A job projects enrollment/adoption/successor so
            # SelectedGrowthRequest reads the contract's feature_set and scopes.
            Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.with_job(job: enrolled_job) do
              job = Legion::Extensions::MindGrowth::Helpers::SelectedGrowthRequest.new.successor(
                policy: trial, loaded: loaded
              )
              return job unless job[:success] == true

              # The derived B job is a standard (non-contract) job. Project it
              # for dispatch_b exactly like the legacy path so successor_baseline
              # and each worker read the B request, not A's.
              Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.with_job(job: job.fetch(:job)) do
                dispatch_b(selection: selection, trial: trial, job: job.fetch(:job))
              end
            end
          rescue IOError, SystemCallError, SecurityError => e
            handle_exception(e, level: :warn, operation: :advance_enrolled_reactor)
            held(:reactor_error, error: e.message)
          end

          def dispatch_b(selection:, trial:, job:)
            baseline = successor_baseline(job: job)
            return baseline unless baseline[:success] == true

            parent = successor_parent(baseline: baseline)
            return held(:successor_parent_unavailable) unless parent

            progress = read_progress
            worker = Legion::Extensions::MindGrowth::Helpers::SuccessorWorker.new(root: @root)
            unless proposal_ready?(progress[:g0])
              return dispatch_role_progress(
                worker: worker, role: :g0, trial: trial, job: job, parent: parent,
                progress: progress, selection: selection
              )
            end
            unless proposal_ready?(progress[:g1])
              return dispatch_role_progress(
                worker: worker, role: :g1, trial: trial, job: job, parent: parent,
                progress: progress, selection: selection
              )
            end

            { success: true, status: :proposals_ready,
              proposals: { g0: progress[:g0], g1: progress[:g1] }, parent: progress[:parent] || parent, job: job }
          end

          def successor_baseline(job:)
            Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verify(
              request: job.fetch(:local_verification).fetch(:request), canary: nil
            )
          end

          def successor_parent(baseline:)
            evaluation_id = baseline.fetch(:evaluation_id)
            proof = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.execution_evidence(
              kind: 'evaluation', id: evaluation_id
            )
            return unless proof.is_a?(Hash)

            { kind: 'evaluation', id: evaluation_id, record_sha256: proof.fetch(:record_sha256) }
          end

          def dispatch_role_progress(worker:, role:, trial:, job:, parent:, progress:, selection:)
            return held(:successor_progress_mismatch) if progress[:parent] && progress[:parent] != parent

            sid = selection_id(selection: selection)
            result = advance_role(worker: worker, role: role, trial: trial, job: job, parent: parent)
            return persist_terminal(result.except(:generation), selection_id: sid) unless result[:success]

            projection = proposal_projection(result)
            if role == :g1
              projection = activate_g1(result: result, projection: projection, progress: progress, parent: parent)
              return persist_terminal(projection, selection_id: sid) if projection[:success] == false
            end
            persist_progress(progress.merge(parent: parent, selection_id: sid, role => projection))
            result.except(:generation).merge(parent: parent, job: job)
          end

          def activate_g1(result:, projection:, progress:, parent:)
            needs_activation = result[:success] == true && (result[:status].to_s == 'revision_generated' ||
              !progress[:g1].is_a?(Hash) || !progress[:g1][:activation].is_a?(Hash))
            return projection.merge(activation: progress[:g1][:activation]) if !needs_activation && progress.dig(:g1, :activation)
            return projection unless needs_activation

            activation = record_activation(result: result, loaded: LocalAdoption.loaded, parent: parent)
            return activation unless activation[:success]

            projection.merge(activation: activation[:activation])
          end

          def advance_role(worker:, role:, trial:, job:, parent:)
            comparison = Legion::Extensions::MindGrowth::Helpers::SuccessorComparison.new(
              root: @root, policy: trial, parent: parent
            )
            arm = comparison.arm(role: role)
            return arm if arm.is_a?(Hash) && arm[:success] == false
            return held(:successor_arm_unavailable) unless arm.is_a?(Hash) &&
                                                           arm[:enrollment].is_a?(Hash) && arm[:store].is_a?(String)

            worker.advance(role: role, job: job, parent: parent, **arm)
          end

          def record_activation(result:, loaded:, parent:)
            return held(:successor_store_unavailable) unless result[:store].is_a?(String)

            invocation = File.join(result[:store], "repair-#{parent[:id]}.json")
            activation = Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome.new(root: @root).record_activation(
              loaded: loaded, invocation: invocation
            )
            return held(activation[:reason] || :successor_activation_failed) unless activation[:success] == true

            { success: true, activation: activation }
          end

          def proposal_projection(result)
            return result unless result.is_a?(Hash)

            result.slice(:success, :status, :reference, :store, :candidate_sha256, :input_sha256, :request_id,
                         :activation)
          end

          def proposal_ready?(proposal)
            proposal.is_a?(Hash) && proposal[:success] == true && proposal[:status].to_s == 'revision_ready' &&
              proposal[:reference].is_a?(Hash) && proposal[:store].is_a?(String)
          end

          def progress_path
            File.join(@root, 'successor-b-progress.json')
          end

          def terminal_path
            File.join(@root, 'successor-terminal.json')
          end

          def selection_id(selection:)
            return unless selection.is_a?(Hash)

            selection[:selection_id] || selection.dig(:reference, :selection_id)
          end

          def terminal_matches?(terminal:, selection:)
            current = selection_id(selection: selection)
            terminal[:selection_id].nil? || current.nil? || terminal[:selection_id] == current
          end

          def read_terminal
            return unless File.file?(terminal_path)

            json_load(File.read(terminal_path))
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_successor_terminal)
            nil
          end

          def persist_terminal(result, selection_id: nil)
            payload = selection_id ? result.merge(selection_id: selection_id) : result
            FileUtils.mkdir_p(@root, mode: 0o700)
            File.open(terminal_path, File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW, 0o600) do |file|
              file.write(json_dump(payload))
              file.flush
              file.fsync
            end
            result
          end

          def read_progress
            return {} unless File.file?(progress_path)

            json_load(File.read(progress_path))
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_successor_progress)
            {}
          end

          def persist_progress(progress)
            FileUtils.mkdir_p(@root, mode: 0o700)
            temporary = File.join(@root, "successor-b-#{::Process.pid}-#{SecureRandom.hex(6)}.tmp")
            File.open(temporary, 'wx', 0o600) do |file|
              file.write(json_dump(progress))
              file.flush
              file.fsync
            end
            File.rename(temporary, progress_path)
            progress
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :error, operation: :persist_successor_progress)
            raise
          end

          def approve_and_select(outcome:, proposal:, parent:)
            approval = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verify_comparison(
              parent: parent, reference: proposal.fetch(:reference), store: proposal.fetch(:store)
            )
            unless approval[:success] && approval[:qualified] && approval[:approved]
              return outcome.merge(success: false, approval: approval, promotable: false, reason: approval[:reason])
            end

            selected = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.select(
              verification_id: approval.fetch(:verification_id)
            )
            outcome.merge(success: selected[:success], approval: approval, selection: selected, promotable: selected[:success])
          end

          def terminal_rejection
            { success: false, status: :terminal_rejection, reason: :baseline_generation_required }
          end

          def held(reason, error: nil)
            result = { success: false, status: :held, reason: reason }
            result[:error] = error if error
            result
          end

          # ── Outcome consumer helpers ─────────────────────────────────────

          def classify(result:)
            status = result[:status].to_s
            return :held if status == 'held' && result[:terminal] == true
            return :rejection if status == 'terminal_rejection'
            return :rejection if result[:success] == false && result[:terminal] == true
            return :rejection if result[:success] == false && result.key?(:approval) && result[:promotable] == false
            return :interrupted if interrupted_state? || status == 'restart_required'
            return :held if status == 'held'
            return :tie_loss if %w[tie loss].include?(status)

            :no_ready
          end

          def interrupted_state?
            progress = read_progress
            return true if progress[:g0].is_a?(Hash) && !proposal_ready?(progress[:g0])
            return true if progress[:g1].is_a?(Hash) && !proposal_ready?(progress[:g1])

            recovery = read_recovery_state
            recovery.is_a?(Hash) && recovery[:terminal] != true && recovery[:status] == 'restart_required'
          end

          def read_recovery_state
            path = File.join(@root, 'successor-recovery.json')
            return unless File.file?(path)

            json_load(File.read(path))
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_reactor_recovery)
            nil
          end

          def retention_action(result:)
            return { next_action: :resume, slot: :confirmation, wake_up: :actor_tick } if result[:status].to_s == 'pending'
            return held_action(result: result) unless result[:success] == true

            case result[:decision].to_s
            when 'deferred', 'declined'
              { next_action: :admit_other_work, parent: :active_selection, reason: result[:reason] }
            when 'retained'
              descriptor = Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.parent_descriptor(root: @root)
              unless descriptor && descriptor.dig(:reference, :generation_id) == result.dig(:activation, :generation_id)
                return { next_action: :yield_worker, reason: :retained_parent_unavailable, wake_up: :actor_tick }
              end

              { next_action: :admit_other_work, parent: :retained_parent, retained_parent: descriptor,
                parent_generation_id: descriptor.dig(:reference, :generation_id), wake_up: :new_observation }
            else
              { next_action: :yield_worker, reason: :retention_decision_unavailable, wake_up: :actor_tick }
            end
          end

          def rejection_action(result:, selection:)
            terminal = read_terminal
            current = selection_id(selection: selection)
            if terminal && terminal[:selection_id] && terminal[:selection_id] != current
              { next_action: :consume_continuation, continuation: :new_episode,
                closed_selection_id: terminal[:selection_id], wake_up: :new_selection }
            else
              { next_action: :admit_other_work, reason: result[:reason],
                closed_selection_id: current, wake_up: :new_selection }
            end
          end

          def held_action(result:)
            reason = result[:reason]
            { next_action: :yield_worker, reason: reason,
              wake_up: WAKE_UP_MAP.fetch(reason.to_sym, :actor_tick) }
          end

          def tie_loss_action(result:)
            { next_action: :admit_other_work, parent: :active_selection, reason: result[:status] }
          end

          def interrupted_action
            progress = read_progress
            recovery = read_recovery_state
            return { next_action: :resume, slot: :recovery } if recovery.is_a?(Hash) && recovery[:terminal] != true &&
                                                                recovery[:status] == 'restart_required'

            role = pending_role(progress: progress)
            { next_action: :resume, role: role, slot: :dispatch,
              evidence: { progress: File.file?(progress_path), recovery: recovery.is_a?(Hash),
                          recursion_evidence: File.file?(File.join(@root, 'recursion-evidence.json')) } }
          end

          def pending_role(progress:)
            g0 = progress[:g0]
            g1 = progress[:g1]
            return :g1 if g0 && proposal_ready?(g0) && (!g1 || !proposal_ready?(g1))
            return :g0 if g1 && proposal_ready?(g1) && (!g0 || !proposal_ready?(g0))

            :g0
          end

          def no_ready_action
            progress = read_progress
            { next_action: :prepare_candidate, candidate: best_candidate(progress: progress),
              missing: missing_evidence, wake_up: :cold_worker_loaded }
          end

          def best_candidate(progress:)
            return :g1 if progress[:g1].is_a?(Hash)
            return :g0 if progress[:g0].is_a?(Hash)

            nil
          end

          def missing_evidence
            missing = []
            missing << :progress unless File.file?(progress_path)
            missing << :recursion_evidence unless File.file?(File.join(@root, 'recursion-evidence.json'))
            missing << :trial_verdict unless File.file?(File.join(@root, 'trial-verdict.json'))
            missing
          end

          def events_path
            File.join(@root, 'growth-reactor-events.jsonl')
          end

          def append_event(classification:, action:, selection:, result:)
            FileUtils.mkdir_p(@root, mode: 0o700)
            event = { schema_version: 1, classification: classification, action: action,
                      reason: result[:reason], selection_id: selection_id(selection: selection),
                      recorded_at: ::Time.now.utc.iso8601 }
            File.open(events_path, File::RDWR | File::CREAT | File::APPEND | File::NOFOLLOW, 0o600) do |file|
              file << json_dump(event) << "\n"
              file.flush
              file.fsync
            end
          end
        end
      end
    end
  end
end
