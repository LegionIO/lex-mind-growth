# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/sibling_repair_invocation'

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
          extend Legion::JSON::Helper
          extend Legion::Logging::Helper

          GROWTH_FIELDS = %i[enabled autonomous_build base_path canary canary_limits local_verification local_adoption].freeze
          attr_reader :root

          def self.context(root:)
            growth = Legion::Settings.dig(:extensions, :mind_growth).slice(*GROWTH_FIELDS)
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

          def self.authenticate_parent(descriptor:, feature_set:)
            return unless descriptor.is_a?(Hash) && descriptor[:root].is_a?(String)

            retained = authenticate(root: descriptor[:root])
            return unless retained && retained[:snapshot][:feature_set] == feature_set &&
                          descriptor == self.descriptor(retained: retained)

            retained
          end

          # The verified generation tree is the next edit base. The installed
          # checkout still owns the template, grounding and dependency bundle.
          def self.source_root(descriptor:, feature_set:, current:)
            retained = authenticate_parent(descriptor: descriptor, feature_set: feature_set)
            return unless retained

            snapshot = retained.fetch(:snapshot)
            reference = snapshot.fetch(:reference)
            if current
              active = with_context(root: retained[:root], decision: retained[:decision]) do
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
            parent = Legion::Settings.dig(:extensions, :mind_growth, :local_adoption, :retained_parent)
            loaded = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded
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
            return false unless proposal[:native_metadata] == @reply[:metadata]&.slice(:request_id, :output_limit, :stop, :tokens, :routing)
            return false unless proposal[:raw] == @reply[:raw] && proposal[:edits] == @reply.dig(:data, :edits)

            proposal.dig(:binding, :input_mechanism) == @input[:mechanism] &&
              proposal.dig(:binding, :input_sha256) == Digest::SHA256.hexdigest(@input[:input])
          end
        end
      end
    end
  end
end
