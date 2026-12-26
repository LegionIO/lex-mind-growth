# frozen_string_literal: true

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
            if loaded.is_a?(Hash) && (loaded[:parent_generation_id] || loaded[:rolled_back_from])
              return Legion::Extensions::MindGrowth::Helpers::SuccessorRecovery.new(root: @root).advance(loaded: loaded)
            end

            terminal = read_terminal
            return terminal if terminal

            return held(:successor_not_loaded) unless loaded_active?(loaded: loaded, selection: selection)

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
          def compare(job:, parent:, proposals:, policy: nil, **)
            trial = policy || settings.dig(:local_verification, :successor)
            return held(:successor_trial_unconfigured) unless trial.is_a?(Hash)
            return held(:comparison_proposals_missing) unless proposals.is_a?(Hash) &&
                                                              proposals.key?(:g0) && proposals.key?(:g1)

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
                persist_terminal(outcome)
                next outcome
              end

              approved = approve_and_select(outcome: outcome, proposal: proposals.fetch(:g1), parent: parent)
              persist_terminal(approved)
              approved
            end
          rescue IOError, SystemCallError, SecurityError => e
            handle_exception(e, level: :warn, operation: :compare_growth_successors)
            held(:comparison_error, error: e.message)
          end

          private

          def loaded_active?(loaded:, selection:)
            loaded.is_a?(Hash) && loaded[:loaded] == true && loaded[:pid] == ::Process.pid &&
              loaded[:generation_id] == selection[:generation_id]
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

            result = advance_role(worker: worker, role: role, trial: trial, job: job, parent: parent)
            return persist_terminal(result.except(:generation)) unless result[:success]

            projection = proposal_projection(result)
            if role == :g1
              projection = activate_g1(result: result, projection: projection, progress: progress, parent: parent)
              return persist_terminal(projection) if projection[:success] == false
            end
            persist_progress(progress.merge(parent: parent, selection_id: selection_id(selection: selection),
                                            role => projection))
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
            selection[:selection_id] || selection.dig(:reference, :selection_id)
          end

          def read_terminal
            return unless File.file?(terminal_path)

            json_load(File.read(terminal_path))
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_successor_terminal)
            nil
          end

          def persist_terminal(result)
            FileUtils.mkdir_p(@root, mode: 0o700)
            File.open(terminal_path, File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW, 0o600) do |file|
              file.write(json_dump(result))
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
        end
      end
    end
  end
end
