# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/sibling_repair_invocation'
require 'legion/extensions/mind_growth/helpers/managed_project_use'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # A live producer observation, not a serializable authorization token.
        # Historical selections are read in their own immutable trial context;
        # execution and the new proposal remain in the new trial workspace.
        class RetainedRepairUse
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::ManagedProjectUse
          extend Legion::JSON::Helper
          extend Legion::Logging::Helper
          extend Legion::Settings::Helper

          GROWTH_FIELDS = %i[enabled autonomous_build base_path canary canary_limits local_verification local_adoption].freeze
          attr_reader :root

          def self.context(root:)
            growth = settings.slice(*GROWTH_FIELDS)
            return unless growth[:base_path] == root

            json_load(json_dump({ root: root, growth: growth,
                                 validation: Legion::Settings.dig(:codegen, :self_generate, :validation),
                                 review: Legion::Settings.dig(:extensions, :eval, :review) || {} }))
          end

          def self.with_context(root:, decision:, &)
            context = decision[:retained_context]
            return unless context.is_a?(Hash) && context[:root] == root && context.dig(:growth, :base_path) == root
            return unless File.realpath(root) == root
            return unless context.dig(:growth, :local_verification, :enrollment)&.slice(:trial_id, :package_root, :package_sha256) == decision[:enrollment]

            with_verification_context(context: context, &)
          end

          def self.with_verification_context(context:)
            return unless context.is_a?(Hash) && context[:root].is_a?(String) &&
                          context.dig(:growth, :base_path) == context[:root] && File.realpath(context[:root]) == context[:root]

            reset = GROWTH_FIELDS.to_h { |key| [key, nil] }
            Legion::Settings.with_overlay(extensions: { mind_growth: reset, eval: { review: nil } },
                                          codegen:    { self_generate: { validation: nil } }) do
              Legion::Settings.with_overlay(extensions: { mind_growth: context[:growth], eval: { review: context[:review] } },
                                            codegen:    { self_generate: { validation: context[:validation] } }) do
                workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
                next unless workspace[:success] && workspace[:path] == context[:root]

                yield
              end
            end
          end

          def self.authenticate(root:)
            require 'legion/extensions/mind_growth/helpers/retention_decision'
            require 'legion/extensions/mind_growth/helpers/local_adoption'
            decision = Legion::Extensions::MindGrowth::Helpers::RetentionDecision.read(root: root)
            return unless decision && decision[:decision] == 'retained'

            with_context(root: root, decision: decision) do
              enrollment = decision.dig(:retained_context, :growth, :local_verification, :enrollment)
              evidence = retained_evidence(root: root, decision: decision, enrollment: enrollment)
              next unless evidence

              activation = read_activation(root: root, evidence: evidence)
              next unless activation

              reference = { worker_id: decision.dig(:retained_context, :growth, :local_adoption, :worker_id),
                            **activation.slice(:generation_id, :selection_id, :manifest_sha256) }
              snapshot = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.snapshot(reference: reference, current: false)
              next unless snapshot && snapshot[:reference] == reference

              materials = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.retention_materials(enrollment: enrollment)
              feature = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: materials[:feature_set]).fetch('feedback')
              source = snapshot[:sources][feature[:path]]
              next unless source.is_a?(String) && Digest::SHA256.hexdigest(source) == activation[:candidate_sha256]

              store_root = decision.dig(:retained_context, :growth, :local_adoption, :retained_parent, :store_root) || root
              { root: root, store_root: store_root, decision: decision, activation: activation, enrollment: enrollment,
                snapshot: snapshot, feature: feature }
            end
          rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError, KeyError, TypeError => e
            handle_exception(e, level: :warn, operation: :authenticate_retained_parent)
            nil
          end

          # A restored G1 can seed another trial but never earns retained-use credit.
          def self.authenticate_restored(root:)
            require 'legion/extensions/mind_growth/helpers/retention_decision'
            require 'legion/extensions/mind_growth/helpers/local_adoption'
            decision = Legion::Extensions::MindGrowth::Helpers::RetentionDecision.read(root: root)
            return unless decision && %w[deferred declined].include?(decision[:decision])

            with_context(root: root, decision: decision) do
              growth = decision.fetch(:retained_context).fetch(:growth)
              enrollment = growth.fetch(:local_verification).fetch(:enrollment)
              evidence = restored_evidence(root: root, decision: decision, enrollment: enrollment)
              next unless evidence

              recovery = evidence.fetch(:recovery)
              rollback = recovery.fetch(:rollback)
              # The invocation stores the post-rollback selection, not the
              # original reference to this generation before G2 was selected.
              rollback_ref = recovery[:restoration_reference]
              next unless rollback_ref.is_a?(Hash) && rollback_ref[:worker_id] == growth.dig(:local_adoption, :worker_id) &&
                          rollback_ref[:generation_id] == rollback[:generation_id] &&
                          rollback_ref[:manifest_sha256] == rollback[:selected_manifest_sha256]

              snapshot = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.rollback_snapshot(
                reference: rollback_ref, successor_reference: recovery[:successor_reference]
              )
              next unless snapshot && snapshot[:reference] == rollback_ref && snapshot[:source_set_sha256] == rollback[:source_set_sha256]

              store_root = growth.dig(:local_adoption, :retained_parent, :store_root) || root
              { root: root, store_root: store_root, decision: decision, enrollment: enrollment,
                evidence: evidence, snapshot: snapshot }
            end
          rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError, KeyError, TypeError => e
            handle_exception(e, level: :warn, operation: :authenticate_restored_parent)
            nil
          end

          def self.restored_evidence(root:, decision:, enrollment:)
            recovery = Legion::Extensions::MindGrowth::Helpers::RecoveryEvidenceReader.authenticate(
              root: root, artifact: decision[:recovery_artifact]
            )
            return unless recovery && recovery[:parent] == decision[:parent]

            verdict = Legion::Extensions::MindGrowth::Helpers::TrialVerdict.read(root: root, parent: recovery[:parent], enrollment: enrollment)
            return unless verdict && verdict[:retention_eligible] == false

            return unless Legion::Extensions::MindGrowth::Helpers::RetentionDecision.matches_verdict?(
              decision: decision, verdict: verdict
            )

            { recovery: recovery, verdict: verdict }
          end
          private_class_method :restored_evidence

          def self.restored_descriptor(restored:)
            snapshot = restored[:snapshot]
            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.deep_freeze(
              schema_version: 1, kind: 'restored_g1', root: restored[:root], store_root: restored[:store_root],
              feature_set: snapshot[:feature_set], reference: snapshot[:reference],
              source_set_sha256: snapshot[:source_set_sha256],
              decision_sha256: Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: restored[:decision]),
              recovery_sha256: restored[:evidence][:recovery][:recovery_sha256]
            )
          end
          private_class_method :restored_descriptor

          def self.restored_parent_descriptor(root:)
            restored = authenticate_restored(root: root)
            restored_descriptor(restored: restored) if restored
          end

          # A non-winning B comparison keeps A as the parent. Authenticate
          # its original selection even after a later child has replaced it.
          # Only source_root(current: true) may grant a new edit base.
          def self.authenticate_active(root:)
            require 'legion/extensions/mind_growth/helpers/local_adoption'
            require 'legion/extensions/mind_growth/helpers/successor_outcome'
            require 'legion/extensions/mind_growth/helpers/check_comparison_attempt'

            terminal = read_active_terminal(root: root)
            return unless terminal

            return unless terminal in { active_context: { root: ^root } => context, active_parent: Hash => parent }

            store_root = context.dig(:growth, :local_adoption, :retained_parent, :store_root) || root
            reference = context.dig(:growth, :local_verification, :request, :selected_baseline)
            return unless reference.is_a?(Hash) && reference[:selection_id] == terminal[:selection_id]

            with_verification_context(context: context) do
              attempt = Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new
              proof = attempt.authenticated_parent(reference: parent)
              next unless proof && proof.dig(:request, :selected_baseline) == reference

              outcome = active_outcome(root: root, parent: parent, terminal: terminal)
              next unless outcome

              snapshot = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.snapshot(reference: reference, current: false)
              next unless snapshot && snapshot[:reference] == reference &&
                          snapshot[:source_set_sha256] == proof.dig(:selected_baseline, :source_set_sha256)
              next unless active_invocation?(root: root, store_root: store_root, snapshot: snapshot, outcome: outcome)

              { root: root, store_root: store_root, snapshot: snapshot, outcome: outcome, context: context }
            end
          rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError, KeyError, TypeError,
                 Legion::Extensions::MindGrowth::Lineage::ChainIntegrityError => e
            handle_exception(e, level: :warn, operation: :authenticate_active_parent)
            nil
          end

          def self.active_outcome(root:, parent:, terminal:)
            outcome = Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome.new(root: root).terminal(parent: parent)
            outcome if outcome[:success] == true && outcome[:status].to_s == terminal[:status] && outcome[:reason].to_s == terminal[:reason].to_s
          end
          private_class_method :active_outcome

          def self.active_invocation?(root:, store_root:, snapshot:, outcome:)
            reference = snapshot.fetch(:reference)
            arm = outcome.dig(:proposals, :g1, :reference)
            return false unless arm.is_a?(Hash) && arm[:parent] == outcome[:parent] && arm[:arm_id].to_s.match?(/\A[a-zA-Z0-9][\w.-]{0,127}\z/)

            invocation = File.join(root, 'comparison-arms', arm[:arm_id], "repair-#{arm.dig(:parent, :id)}.json")
            return false unless File.file?(invocation) && File.realpath(invocation) == invocation
            return false unless Digest::SHA256.file(invocation).hexdigest == arm[:artifact_sha256]

            ledger = Legion::Extensions::MindGrowth::Lineage::Ledger.new(path: File.join(store_root, 'lineage.jsonl'))
            ledger.validate!
            ledger.read.any? do |record|
              record[:generation_id] == reference[:generation_id] && record[:base_snapshot_digest] == snapshot[:source_set_sha256] &&
                record[:restart_proof_ref] == invocation && record[:actor] == Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome::ACTOR
            end
          end
          private_class_method :active_invocation?

          def self.active_descriptor(active:)
            snapshot = active[:snapshot]
            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.deep_freeze(
              schema_version: 1, kind: 'active_g1', root: active[:root], store_root: active[:store_root],
              feature_set: snapshot[:feature_set], reference: snapshot[:reference],
              source_set_sha256: snapshot[:source_set_sha256],
              outcome_sha256: active[:outcome][:outcome_sha256]
            )
          end
          private_class_method :active_descriptor

          def self.active_parent_descriptor(root:)
            active = authenticate_active(root: root)
            active_descriptor(active: active) if active
          end

          def self.read_active_terminal(root:)
            path = File.join(root, 'successor-terminal.json')
            return unless File.file?(path) && File.realpath(path) == path

            terminal = json_load(File.binread(path))
            return unless terminal.is_a?(Hash) && terminal[:selection_id].is_a?(String)
            return unless %w[tie loss].include?(terminal[:status].to_s) &&
                          terminal[:success] == true && terminal[:promotable] == false

            terminal
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_active_terminal)
            nil
          end
          private_class_method :read_active_terminal

          def self.authenticate_parent(descriptor:, feature_set:)
            return unless descriptor.is_a?(Hash) && descriptor[:root].is_a?(String)

            if descriptor[:kind] == 'restored_g1'
              restored = authenticate_restored(root: descriptor[:root])
              return unless restored && restored[:snapshot][:feature_set] == feature_set &&
                            descriptor == restored_descriptor(restored: restored)

              return restored
            end

            if descriptor[:kind] == 'active_g1'
              active = authenticate_active(root: descriptor[:root])
              return unless active && active[:snapshot][:feature_set] == feature_set &&
                            descriptor == active_descriptor(active: active)

              return active
            end

            retained = authenticate(root: descriptor[:root])
            return unless retained && retained[:snapshot][:feature_set] == feature_set &&
                          descriptor == self.descriptor(retained: retained)

            retained
          end

          def self.retained_evidence(root:, decision:, enrollment:)
            recovery = Legion::Extensions::MindGrowth::Helpers::RecoveryEvidenceReader.authenticate(
              root: root, artifact: decision[:recovery_artifact]
            )
            return unless recovery && recovery[:parent] == decision[:parent]

            verdict = Legion::Extensions::MindGrowth::Helpers::TrialVerdict.read(root: root, parent: recovery[:parent], enrollment: enrollment)
            return unless verdict && verdict[:retention_eligible] && verdict[:verdict_id] == decision[:verdict_id] &&
                          verdict[:verdict_sha256] == decision[:verdict_sha256] && verdict[:native_outcome] == decision[:native_outcome]

            { recovery: recovery, verdict: verdict }
          end

          def self.read_activation(root:, evidence:)
            path = File.join(root, Legion::Extensions::MindGrowth::Helpers::RetentionDecision::ACTIVATION_RECEIPT)
            return unless File.file?(path) && File.realpath(path) == path

            activation = json_load(File.binread(path))
            return unless activation.is_a?(Hash) && activation[:success] == true && activation[:status].to_s == 'activated' &&
                          activation[:verification_id] == evidence[:recovery][:verification_id] &&
                          activation[:candidate_sha256] == evidence[:verdict].dig(:native_outcome, :candidate_sha256)

            activation
          end
          private_class_method :retained_evidence, :read_activation

          def self.parent_descriptor(root:)
            retained = authenticate(root: root)
            descriptor(retained: retained) if retained
          end

          # The verified generation tree is the next edit base. The installed
          # checkout still owns the template, grounding and dependency bundle.
          def self.source_root(descriptor:, feature_set:, current:)
            retained = authenticate_parent(descriptor: descriptor, feature_set: feature_set)
            return unless retained

            snapshot = retained.fetch(:snapshot)
            reference = snapshot.fetch(:reference)
            if current
              context = retained[:context] || retained.dig(:decision, :retained_context)
              active = with_verification_context(context: context) do
                Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.snapshot(reference: reference, current: true)
              end
              return unless active == snapshot
            end
            tree = File.join(retained.fetch(:store_root), 'local-adoption', reference.fetch(:worker_id),
                             "generation-#{reference.fetch(:generation_id)}")
            return unless File.realpath(tree) == tree && snapshot.fetch(:sources).all? do |path, source|
              file = File.join(tree, path)
              File.file?(file) && File.realpath(file) == file && File.binread(file) == source
            end

            tree
          rescue IOError, SystemCallError, KeyError, TypeError => e
            handle_exception(e, level: :warn, operation: :read_retained_source_tree)
            nil
          end

          def self.inherited_parent(root:, policy:)
            descriptor = policy[:retained_parent]
            return unless descriptor
            raise ArgumentError, 'A retained parent must belong to a prior episode' unless descriptor.is_a?(Hash) && descriptor[:root] != root

            retained = authenticate_parent(descriptor: descriptor, feature_set: policy[:feature_set])
            unless retained && retained.dig(:snapshot, :reference, :worker_id) == policy[:worker_id]
              raise ArgumentError, 'The retained source lineage is unavailable or belongs to another worker'
            end

            retained
          end

          def self.descriptor(retained:)
            snapshot = retained[:snapshot]
            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.deep_freeze(
              schema_version: 1, root: retained[:root], store_root: retained[:store_root], feature_set: snapshot[:feature_set],
              reference: snapshot[:reference], source_set_sha256: snapshot[:source_set_sha256],
              decision_sha256: Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: retained[:decision]),
              activation_sha256: Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: retained[:activation])
            )
          end
          private_class_method :descriptor

          def self.inherited_root
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            parent = settings[:local_adoption][:retained_parent]
            # A restored_g1 or active_g1 descriptor is NOT a retained winner;
            # observation and confirm_use must not run for it.
            return if parent.is_a?(Hash) && %w[restored_g1 active_g1].include?(parent[:kind])

            loaded = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded
            # A baseline loaded in the controller has a different store from
            # each prepared trial, but no selected implementation to consume.
            return unless parent.is_a?(Hash) || (loaded in { loaded: true, reference: Hash, pid: Integer })

            root = parent.is_a?(Hash) ? parent[:root] : loaded && loaded[:worker_store_path]
            root if root.is_a?(String) && workspace[:success] && root != workspace[:path]
          end

          def self.snapshot(reference:, current:)
            root = inherited_root
            return unless root

            retained = authenticate(root: root)
            return unless retained && retained[:snapshot][:reference] == reference

            with_context(root: root, decision: retained[:decision]) do
              Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.snapshot(reference: reference, current: current)
            end
          end

          def initialize
            @loaded = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded
            @root = self.class.inherited_root
            @pid = ::Process.pid
          end

          def capture_input(invocation: nil, &)
            return yield unless @root && @loaded&.dig(:pid) == @pid

            feature = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: @loaded[:feature_set]).fetch('feedback')
            calls = []
            active = nil
            invalid = false
            trace = TracePoint.new(:call, :return) do |event|
              next unless event.defined_class.name == feature[:owner] && event.method_id.to_s == feature[:method]

              if event.event == :call
                invalid ||= !active.nil?
                active = { owner: event.defined_class.name, method: event.method_id.to_s, path: event.path,
                           line: event.lineno, sha256: Digest::SHA256.file(event.path).hexdigest }
              elsif active
                returned = observed_return(call: active, event: event)
                invalid ||= returned.nil?
                calls << returned if returned
                active = nil
              else
                invalid = true
              end
            end
            input = trace.enable(target_thread: Thread.current, &)
            record_observed_input(input: input, observed: calls.first, invocation: invocation, feature: feature) if !invalid && active.nil? && calls.one?
            input
          end

          def observe_reply(reply:)
            return unless @input && reply.is_a?(Hash)

            @reply = json_load(json_dump(reply))
          end

          def evidence(proposal:, next_root:)
            return unless @root && @pid == ::Process.pid && next_root != @root
            return unless Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded == @loaded && observed_proposal?(proposal: proposal)

            retained = self.class.authenticate(root: @root)
            return unless retained && retained[:snapshot][:reference] == @loaded[:reference]

            feature = retained[:feature]
            loaded_source = @loaded.dig(:loaded_sources, feature[:path])
            return unless loaded_source.is_a?(Hash) && loaded_source.slice(:owner, :method, :path, :sha256) == @call.slice(:owner, :method, :path, :sha256)
            return unless @call[:sha256] == retained[:activation][:candidate_sha256] &&
                          File.realpath(@call[:path]) == @call[:path] && Digest::SHA256.file(@call[:path]).hexdigest == @call[:sha256]

            { retained: retained, invocation: @call, pid: @pid, input_sha256: Digest::SHA256.hexdigest(@input[:input]) }
          end

          def confirm(record:, next_root:, artifact_path:)
            return unless @root

            require 'legion/extensions/mind_growth/helpers/retention_decision'
            retained = self.class.authenticate(root: @root)
            return { success: false, status: :rejected, reason: :retained_parent_unavailable } unless retained

            Legion::Extensions::MindGrowth::Helpers::RetentionDecision.confirm_use(
              root: @root, enrollment: retained[:enrollment],
              next_repair: { generation_id: record[:generation_id], parent_generation_id: @loaded[:generation_id],
                             parent_evaluation_id: record.dig(:binding, :parent, :id), next_root: next_root,
                             artifact_path: artifact_path, artifact_sha256: Digest::SHA256.file(artifact_path).hexdigest,
                             observation: self }
            )
          end

          private

          def observed_return(call:, event:)
            return unless call[:path] == event.path && call[:sha256] == Digest::SHA256.file(event.path).hexdigest

            value = event.return_value
            string = value.is_a?(String)
            return unless string || (value.is_a?(Array) && value.all?(String))

            bytes = string ? value : json_dump(value)
            { call: call.merge(output_sha256: Digest::SHA256.hexdigest(bytes)), string: string }
          end

          def record_observed_input(input:, observed:, invocation:, feature:)
            call = observed.fetch(:call)
            if invocation.is_a?(Legion::Extensions::MindGrowth::Helpers::SiblingRepairInvocation)
              projected = invocation.evidence(packet: input, feature: feature)
            end
            consumed = projected&.slice(*call.keys) == call
            record_input(input: input, call: consumed ? projected : call, projected: consumed) if consumed || observed[:string]
          end

          def record_input(input:, call:, projected: false)
            return unless input.is_a?(Hash) && input[:success] == true && @pid == ::Process.pid
            return unless input[:input].is_a?(String)
            return unless projected || call[:output_sha256] == Digest::SHA256.hexdigest(input[:input])

            @call = call.freeze
            @input = json_load(json_dump(input))
          end

          def observed_proposal?(proposal:)
            return false unless @input && @reply && @call
            return false unless proposal[:native_metadata] == @reply[:metadata]&.slice(:request_id, :stop, :tokens, :routing)
            return false unless proposal[:raw] == @reply[:raw] && proposal[:edits] == @reply.dig(:data, :edits)

            proposal.dig(:binding, :input_mechanism) == @input[:mechanism] &&
              proposal.dig(:binding, :input_sha256) == Digest::SHA256.hexdigest(@input[:input])
          end
        end
      end
    end
  end
end
