# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Startup policy, not a grade. Never load either target before the cold
        # selector has authenticated the worker's complete implementation.
        class SuccessorEnrollment
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          ROOT = File.realpath('../../../../..', __dir__)
          CONTROLS = File.join(ROOT, 'spec/support/growth_controls')
          FEATURE_SET = 'mind_growth_context_v1'
          MAX_OUTPUT_TOKENS = 65_536
          STATEMENTS = { context: [110].freeze, feedback: [201, 202].freeze }.freeze
          INPUTS = { scope: :scope_file, spec: :spec_file, prelude: :prelude_file, suite: :mapping_file }.freeze
          CASE_FILES = %i[spec_file prelude_file mapping_file control_file source_file scope_file sealed_data_file].freeze
          IDENTIFIER = /\A[a-zA-Z0-9][\w.-]{0,127}\z/

          # Historical profiles retain their local-only policy. New packages
          # freeze an explicit provider/instance/model, never a fallback list.
          def self.pinned_route?(route:, policy:)
            return false unless (route in { provider: String, instance: String, model: String, **nil }) &&
                                route.values.none? { |value| value.strip.empty? }

            policy == 'enrollment_pinned_v1' || (policy.nil? && route[:provider] == 'vllm')
          end

          # The mandatory independent review must use the same pinned
          # route and per-request output limit as generation.
          def self.review_pinned?(validation:, route:, limit:)
            return false unless validation in { run_specs: true, llm_review: true, review_k: 1, review_models: [Hash => reviewer] }
            return false unless pinned_route?(route: route, policy: 'enrollment_pinned_v1')

            reviewer == route.merge(maximum_attempts: 1, max_tokens: limit) && limit.is_a?(Integer) && limit.positive?
          end

          def self.review_observed?(review:, route:, limit:)
            return false unless review in { passed: true, recommendation: 'approve', metadata: Hash => metadata }

            review_receipt?(metadata: metadata, route: route, limit: limit)
          end

          def self.review_receipt?(metadata:, route:, limit:)
            return false unless metadata in { request_id: String => request, routing: Hash => actual, stop: { reason: reason },
                                             output_limit: { requested_max_tokens: ^limit, effective_max_tokens: Integer => effective },
                                             tokens: { output: Integer => output } }

            !request.empty? && %w[end_turn stop_sequence stop].include?(reason.to_s) && effective.between?(1, limit) &&
              output.between?(1, effective) && route.all? { |key, value| actual[key].to_s == value }
          end

          EPISODE_MARKER = 'successor-a-episode.json'
          EPISODE_HELD = 'successor-a-held.json'

          def self.continuation(job:, root:)
            request = job.dig(:local_verification, :request)
            return { status: :held, reason: :invalid_successor_job } unless request.is_a?(Hash)

            held = read_episode_file(root: root, name: EPISODE_HELD)
            return held.merge(status: :held, reason: held[:reason].to_sym) if held

            marker = read_episode_file(root: root, name: EPISODE_MARKER)
            if marker
              fresh = marker[:request]
              return persist_episode_hold(root: root, reason: :invalid_successor_episode) unless valid_episode_marker?(marker: marker, request: request)

              rejection = rejected_record(root: root, request: fresh)
              if rejection
                return persist_episode_hold(root: root, reason: :continuation_rejected,
                                            reference: rejection[:reference])
              end

              repair_rejection = rejected_repair(root: root, request: fresh)
              if repair_rejection
                return persist_episode_hold(root: root, reason: :continuation_rejected,
                                            reference: repair_rejection[:reference])
              end

              return { status: :derived, job: continuation_job(job: job, reference: marker[:reference]).merge(
                local_verification: job[:local_verification].merge(request: fresh)
              ) }
            end

            rejection = rejected_record(root: root, request: request)
            unless rejection
              repair_rejection = rejected_repair(root: root, request: request)
              if repair_rejection
                return persist_episode_hold(root: root, reason: :continuation_rejected,
                                            reference: repair_rejection[:reference])
              end

              return { status: :unchanged, job: job }
            end
            if request.key?(:rejected_history)
              return persist_episode_hold(root: root, reason: :nested_rejected_history,
                                          reference: rejection[:reference])
            end

            reference = rejection[:reference]
            fresh = request.merge(run_id: "a-#{reference.fetch(:id)}", rejected_history: reference)
            marker = { reference: reference, request: fresh }
            write_episode_file(root: root, name: EPISODE_MARKER, value: marker)
            { status: :derived, job: job.merge(local_verification: job[:local_verification].merge(request: fresh)) }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, KeyError, TypeError => e
            { status: :held, reason: :successor_episode_unavailable, error: e.message }
          end

          # Resume a contract trial episode, or durably hold it when the
          # contract allows no recovery attempts. A rejected repair is
          # never re-run past its ceiling; the hold is created once and
          # never deleted.
          def self.resumed_or_held(job:, root:, recovery_attempts:)
            request = job.dig(:local_verification, :request)
            return { status: :held, reason: :invalid_successor_job } unless request.is_a?(Hash)

            rejection = rejected_record(root: root, request: request)
            if rejection && recovery_attempts.is_a?(Integer) && recovery_attempts.zero?
              return persist_episode_hold(root: root, reason: :recovery_attempts_exhausted,
                                          reference: rejection[:reference])
            end

            continuation(job: job, root: root)
          end

          # A dispatch records consumption of the generator slot, not a verdict.
          # Recover only the identity. CandidateVerification authenticates the
          # saved proposal, admission, parent and review lock before proceeding.
          def self.dispatched_repair(root:, request:, evaluation_id:, **)
            id = evaluation_id
            return unless id.is_a?(String) && id.match?(/\A[0-9a-f]{64}\z/)

            repair = read_episode_file(root: root, name: "repair-#{id}.json")
            parent = { kind: 'evaluation', id: id }
            return unless repair in { status: 'proposed', classification: 'model_generated_repair', generation_id: String => generation_id }
            return unless repair.dig(:binding, :parent) == parent && repair.dig(:binding, :request) == request
            return unless generation_id == Digest::SHA256.hexdigest(new.json_dump(repair.except(:generation_id)))

            { parent: parent, generation_id: generation_id, parent_record_sha256: repair.dig(:binding, :parent_record_sha256) }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, TypeError => e
            new.handle_exception(e, level: :warn, operation: :read_dispatched_repair)
            nil
          end

          def self.hold_refused_review(root:, verification:, **)
            return unless verification in { success: false, status: :held, reason: :canonical_baseline_mismatch,
                                            candidate_evaluated: false, refusal_id: String => id }
            return unless id.match?(/\A[0-9a-f]{64}\z/)

            persist_episode_hold(root: root, reason: verification[:reason], reference: { kind: 'refusal', id: id })
          end

          def self.recorded_disposition(root:, **)
            episode = read_episode_file(root: root, name: EPISODE_HELD)
            return unless episode in { success: false, status: 'held', reason: String => reason }

            closed = %w[continuation_rejected recovery_attempts_exhausted].include?(reason) &&
                     (episode[:reference] in { kind: 'repair' | 'verification', id: String, record_sha256: String })
            { status: closed ? :closed : :held, reason: reason, reference: episode[:reference] }
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            new.handle_exception(e, level: :warn, operation: :read_trial_disposition)
            { status: :held, reason: :successor_episode_unavailable }
          end

          # Persist a held disposition when the repair admission is spent.
          # Caller must have already observed :repair_already_attempted from
          # CandidateRepair#advance; this guard reopens the exact native evidence
          # under a nonblocking lock and never creates a hold when the slot is
          # active, mismatched or already recovered.
          def self.hold_spent_repair(root:, request:, **)
            return unless request.is_a?(Hash)
            return if read_episode_file(root: root, name: EPISODE_HELD)

            require 'legion/extensions/mind_growth/helpers/validated_contract_trial'
            evaluation_id = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.baseline_record_id(root: root, request: request)
            return unless evaluation_id

            require 'legion/extensions/mind_growth/helpers/candidate_repair'
            parent = { kind: 'evaluation', id: evaluation_id }
            evidence = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.spent_admission(parent: parent)
            return unless evidence

            persist_episode_hold(root: root, reason: :repair_return_unavailable,
                                 reference: { kind: 'repair_admission', id: evidence[:id],
                                              record_sha256: evidence[:record_sha256] })
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError, TypeError => e
            new.handle_exception(e, level: :warn, operation: :hold_spent_repair)
            nil
          end

          # Persist a held disposition when the independent review lock is spent
          # or the review result is not a genuine valid refusal. Caller must have
          # already observed :review_already_attempted from verify_repair or an
          # uncertain review outcome. Active locks and genuine refusals are never
          # converted to holds.
          def self.hold_spent_review(root:, request:, parent:, generation_id:, **)
            return unless request.is_a?(Hash) && parent.is_a?(Hash) && generation_id.is_a?(String)
            return if read_episode_file(root: root, name: EPISODE_HELD)

            require 'legion/extensions/mind_growth/helpers/candidate_verification'
            evidence = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.spent_review(
              parent: parent, generation_id: generation_id
            )
            return unless evidence

            persist_episode_hold(root: root, reason: :review_return_unavailable,
                                 reference: evidence.slice(:kind, :id).merge(
                                   record_sha256: evidence[:lock_sha256]
                                 ))
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError, TypeError => e
            new.handle_exception(e, level: :warn, operation: :hold_spent_review)
            nil
          end

          def self.rejected_record(root:, request:)
            codec = new
            paths = Dir.glob(File.join(root, 'verification-record-*.json'))
            matches = paths.filter_map do |path|
              bytes = File.binread(path)
              record = codec.json_load(bytes)
              id = File.basename(path).delete_prefix('verification-record-').delete_suffix('.json')
              next unless id.match?(/\A[0-9a-f]{64}\z/) && record.is_a?(Hash) && record[:verification_id] == id
              next unless Digest::SHA256.hexdigest(codec.json_dump(record.except(:verification_id))) == id
              next unless record[:binding].is_a?(Hash) && record[:binding][:request] == request
              next unless rejected_record?(record: record)
              next if !request.key?(:rejected_history) && !original_evaluation?(root: root, record: record, request: request)

              { reference: { kind: 'verification', id: id, record_sha256: Digest::SHA256.hexdigest(bytes) } }
            end
            matches.one? ? matches.first : nil
          end

          def self.original_evaluation?(root:, record:, request:)
            parent = record.dig(:binding, :admission, :parent)
            return false unless parent.is_a?(Hash) && parent[:kind] == 'evaluation' &&
                                parent[:id].to_s.match?(/\A[0-9a-f]{64}\z/)

            path = File.join(root, "evaluation-record-#{parent[:id]}.json")
            return false unless File.file?(path) && File.realpath(path) == path

            codec = new
            bytes = File.binread(path)
            evaluation = codec.json_load(bytes)
            evaluation.is_a?(Hash) && evaluation[:evaluation_id] == parent[:id] &&
              Digest::SHA256.hexdigest(codec.json_dump(evaluation.except(:evaluation_id))) == parent[:id] &&
              evaluation[:classification] == 'independent_baseline' && evaluation.dig(:binding, :request) == request &&
              !request.key?(:rejected_history)
          end

          def self.rejected_record?(record:)
            return false unless record[:classification] == 'model_generated_repair' && record[:approved] == false &&
                                [true, false].include?(record[:qualified]) && record.dig(:execution_custody, :passed) == true &&
                                record.dig(:candidate, :passed) == false && %w[revise reject].include?(record.dig(:candidate, :verdict))

            stages = record.dig(:candidate, :stages)
            return false unless stages.is_a?(Hash)
            return true if stages.dig(:specs, :passed) == false && stages.dig(:specs, :exit_code) == 1 && !stages.key?(:llm_review)

            rejected_review?(record: record, stages: stages)
          end

          def self.rejected_review?(record:, stages:)
            review = stages[:llm_review]
            return false unless review.is_a?(Hash) && !review.key?(:error)
            return false unless (stages.dig(:specs, :passed) == true && review[:passed] == false) ||
                                (review[:passed] == true && stages.dig(:quality_gate, :pass) == false)

            # A crash after the reviewer returned must make the same decision
            # as the live verifier. Use the recorded job, not the next tick's.
            route = record.dig(:binding, :repair)&.slice(:provider, :instance, :model)
            return true unless pinned_route?(route: route, policy: 'enrollment_pinned_v1')

            limit = record.dig(:binding, :limits, :output_tokens)
            review_pinned?(validation: record.dig(:binding, :policy, :validation), route: route, limit: limit) &&
              review_receipt?(metadata: review[:metadata], route: route, limit: limit)
          end

          # A repair durably rejected at persist time (e.g. :stale_repair_scope)
          # closes the episode even when the independent verification record was
          # never written, such as a crash between repair persistence and review.
          # The parent evaluation id in the file name is the durable identity
          # anchor, and the parent record bytes must still match the recorded
          # sha256.
          def self.rejected_repair(root:, request:)
            codec = new
            paths = Dir.glob(File.join(root, 'repair-*.json'))
            matches = paths.filter_map do |path|
              parent_id = File.basename(path).delete_prefix('repair-').delete_suffix('.json')
              next unless parent_id.match?(/\A[0-9a-f]{64}\z/)

              bytes = File.binread(path)
              record = codec.json_load(bytes)
              next unless rejected_repair_record?(record: record, parent_id: parent_id, request: request)
              next unless parent_record_matches?(root: root, record: record, parent_id: parent_id)

              { reference: { kind: 'repair', id: record[:generation_id],
                             record_sha256: Digest::SHA256.hexdigest(bytes) } }
            end
            matches.one? ? matches.first : nil
          end

          def self.rejected_repair_record?(record:, parent_id:, request:)
            binding = record.is_a?(Hash) ? record[:binding] : nil
            binding.is_a?(Hash) && binding[:request] == request && binding.dig(:parent, :kind) == 'evaluation' &&
              binding.dig(:parent, :id) == parent_id && record[:status] == 'rejected' &&
              record[:qualified] == false && record[:approved] == false &&
              record[:classification] == 'model_generated_repair' &&
              record[:generation_id].is_a?(String) && record[:generation_id].match?(/\A[0-9a-f]{64}\z/)
          end

          def self.parent_record_matches?(root:, record:, parent_id:)
            parent_path = File.join(root, "evaluation-record-#{parent_id}.json")
            File.file?(parent_path) &&
              Digest::SHA256.hexdigest(File.binread(parent_path)) == record.dig(:binding, :parent_record_sha256)
          end

          def self.valid_episode_marker?(marker:, request:)
            reference = marker[:reference]
            fresh = marker[:request]
            marker.is_a?(Hash) && reference.is_a?(Hash) && reference.keys.sort == %i[id kind record_sha256] &&
              reference[:kind] == 'verification' && reference.values_at(:id, :record_sha256).all? do |value|
                                                      value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
                                                    end &&
              fresh.is_a?(Hash) && fresh[:rejected_history] == reference && fresh[:run_id].is_a?(String) &&
              fresh[:run_id] != request[:run_id] && fresh[:trial_id] == request[:trial_id]
          end

          def self.read_episode_file(root:, name:)
            path = File.join(root, name)
            return unless File.file?(path) && File.realpath(path) == path

            value = new.json_load(File.binread(path))
            value if value.is_a?(Hash)
          end

          def self.write_episode_file(root:, name:, value:)
            path = File.join(root, name)
            return if File.exist?(path)

            File.open(path, 'wx', 0o600) { |file| file.write(new.json_dump(value)) }
          rescue Errno::EEXIST => e
            new.handle_exception(e, level: :warn, operation: :write_successor_episode)
            nil
          end

          def self.persist_episode_hold(root:, reason:, reference: nil)
            value = { success: false, status: :held, reason: reason }
            value[:reference] = reference if reference
            write_episode_file(root: root, name: EPISODE_HELD, value: value)
            value
          end

          class << self
            private :read_episode_file, :write_episode_file, :persist_episode_hold, :rejected_record, :review_receipt?,
                    :rejected_repair, :rejected_repair_record?, :parent_record_matches?, :valid_episode_marker?, :rejected_review?
          end

          # The startup job is immutable. Build the later A job from its
          # original pins, never from paths or controls copied out of a receipt.
          def self.continuation_job(job:, reference:)
            policy = job.fetch(:local_verification)
            request = policy.fetch(:request)
            raise ArgumentError, 'cannot import nested repair history' if request.key?(:rejected_history)

            fresh = request.merge(run_id: "a-#{reference.fetch(:id)}", rejected_history: reference)
            job.merge(local_verification: policy.merge(request: fresh))
          end

          # Only the host's authenticated contract descriptor may introduce a
          # prepared package. Operator/request settings cannot supply its path.
          def self.for_contract(contract:, configured:, root:, **)
            require 'legion/extensions/mind_growth/settings'

            manifest_path = File.realpath(contract.fetch(:manifest_path))
            package_root = File.realpath(contract.fetch(:package_path))
            builder = new
            manifest = builder.json_load(File.binread(manifest_path))
            unless manifest_path == File.join(package_root, 'manifest.json') && manifest == contract.fetch(:manifest) &&
                   manifest.values_at(:trial_id, :feature_set, :weakness, :route, :limits) ==
                   contract.values_at(:trial_id, :feature_set, :weakness, :route, :limits)
              raise ArgumentError, 'contract descriptor does not match its frozen package'
            end

            feature = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(
              feature_set: contract.fetch(:feature_set)
            ).fetch(contract.fetch(:role).to_s)
            unless contract.fetch(:weakness).slice(:owner, :method, :path) == feature.slice(:owner, :method, :path) &&
                   contract[:weakness_id] == contract.dig(:weakness, :id)
              raise ArgumentError, 'contract weakness does not match its registered feature'
            end

            package_sha256 = Digest::SHA256.file(manifest_path).hexdigest
            identity = Digest::SHA256.hexdigest(builder.json_dump([manifest[:trial_id], contract[:weakness_id], package_sha256]))
            enrollment = { trial_id: manifest.fetch(:trial_id), route: manifest.fetch(:route),
                           package_root: package_root, package_sha256: package_sha256 }
            adoption = { enabled: true, worker_id: "growth-#{identity[0, 32]}" }
            if manifest.key?(:retained_parent)
              require 'legion/extensions/mind_growth/helpers/retained_repair_use'
              descriptor = manifest.fetch(:retained_parent)
              tree = Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.source_root(
                descriptor: descriptor, feature_set: manifest[:feature_set], current: false
              )
              raise ArgumentError, 'retained enrollment source mismatch' unless tree && tree == contract[:gem_root] && descriptor[:root] != root

              adoption[:retained_parent] = descriptor
              adoption[:worker_id] = descriptor.fetch(:reference).fetch(:worker_id)
            end
            configured = configured.slice(:enabled, :autonomous_build, :build).merge(
              base_path: File.realpath(root), canary_limits: manifest.fetch(:limits),
              local_adoption: adoption,
              local_verification: { enabled: true, input_action: configured.dig(:local_verification, :input_action) || 'dispatch',
                                    enrollment: enrollment,
                                    repair: (configured.dig(:local_verification, :repair) || {}).slice(:seed, :temperature, :top_p) }
            )
            defaults = Legion::Extensions::MindGrowth.default_settings
            builder.build(configured: configured, defaults: defaults, contract: contract)
          end

          # The serialized enrollment is produced by for_contract, never read
          # from a requester. Recheck its exact bytes at each cold consumer.
          def self.resolve_package(trial_id:, enrollment:, **)
            raise ArgumentError, 'invalid enrollment trial_id' unless trial_id.is_a?(String) && IDENTIFIER.match?(trial_id)

            package = enrollment[:package_root]
            if package
              root = File.realpath(package)
              path = File.join(root, 'manifest.json')
              unless root == package && File.file?(path) && File.realpath(path) == path &&
                     enrollment[:trial_id] == trial_id && Digest::SHA256.file(path).hexdigest == enrollment[:package_sha256]
                raise ArgumentError, 'prepared enrollment package changed'
              end

              manifest = new.json_load(File.binread(path))
              raise ArgumentError, 'prepared enrollment trial mismatch' unless manifest[:trial_id] == trial_id
            else
              directory = File.join(CONTROLS, trial_id)
              directory = CONTROLS unless File.file?(File.join(directory, 'manifest.json'))
              root = File.realpath(directory)
              raise ArgumentError, 'enrollment package escapes controls' unless root == CONTROLS || root.start_with?("#{CONTROLS}/")

              manifest = new.json_load(File.binread(File.join(root, 'manifest.json')))
            end
            validate_package_route!(manifest: manifest, enrollment: enrollment)
            transfer = File.join(root, 'transfer')
            transfer = nil unless File.directory?(transfer) && File.realpath(transfer) == transfer
            { package_root: root, manifest: manifest, feature_set: manifest.fetch(:feature_set, FEATURE_SET), transfer_root: transfer }
          end

          def self.validate_package_route!(manifest:, enrollment:)
            policy = manifest[:route_policy]
            route = enrollment[:route]
            return if policy.nil? && route.nil?
            return if pinned_route?(route: route, policy: policy) && (policy.nil? || route == manifest[:route])

            raise ArgumentError, 'enrollment route does not match the frozen route policy'
          end
          private_class_method :validate_package_route!

          # Confirmation is opt-in at package freeze. Never borrow a rule or
          # manufacture cases from another profile.
          def self.retention_materials(enrollment:)
            resolved = resolve_package(trial_id: enrollment.fetch(:trial_id), enrollment: enrollment)
            loader = new
            loader.instance_variable_set(:@package_root, resolved.fetch(:package_root))
            loader.instance_variable_set(:@enrollment, enrollment)
            pin = resolved.dig(:manifest, :retention, :rule_file)
            raise ArgumentError, 'selected package has no pinned retention rule' unless pin

            rule_pin = loader.send(:control_pin, file: pin)
            rule = loader.json_load(File.binread(rule_pin.fetch(:path)))
            raise ArgumentError, 'invalid selected retention rule' unless rule.is_a?(Hash)

            rows = resolved.dig(:manifest, :confirmation_cases)
            cases = (loader.send(:sealed_cases, rows: rows) if rule.dig(:winner_confirmation, :planned) == true && rows.is_a?(Array) && !rows.empty?)
            resolved.merge(rule: rule, rule_pin: rule_pin, cases: cases)
          end

          def build(configured:, defaults:, contract: nil, **)
            @enrollment = configured.dig(:local_verification, :enrollment)
            return defaults unless @enrollment.is_a?(Hash) && configured[:enabled] != false &&
                                   configured.dig(:local_verification, :enabled) != false

            @contract = contract
            validate_configuration!(configured: configured)
            resolved = self.class.resolve_package(trial_id: @enrollment.fetch(:trial_id), enrollment: @enrollment)
            @package_root = resolved[:package_root]
            @effective_feature_set = resolved[:feature_set]
            @features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: @effective_feature_set)
            @source_root = File.realpath(contract ? contract.fetch(:gem_root) : Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.source_root(
              feature_set: @effective_feature_set, fallback: ROOT
            ))
            @repository = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.repository(feature_set: @effective_feature_set)
            manifest = resolved[:manifest]
            @repair = defaults.dig(:local_verification, :repair).merge(enabled: true, **@enrollment.fetch(:route))
            @repair.merge!(configured.dig(:local_verification, :repair) || {})
            context = target(role: :context, control: manifest.fetch(:context))
            descriptor = configured.dig(:local_adoption, :retained_parent) if contract
            context[:request][:selected_baseline] = descriptor.fetch(:reference) if descriptor
            feedback = target(role: :feedback, control: manifest.fetch(:feedback))
            feedback[:cases] = sealed_cases(rows: manifest.fetch(:cases))
            feedback[:input_comparison] = manifest.fetch(:input_comparison).slice(:mechanism) if manifest.dig(:input_comparison, :mechanism)
            verify_dependencies!(request: context[:request], feedback: feedback)
            enrolled_settings(defaults: defaults, configured: configured, context: context, feedback: feedback)
          rescue KeyError, IOError, SystemCallError => e
            raise ArgumentError, "invalid successor enrollment controls: #{e.message}"
          end

          private

          def validate_configuration!(configured:)
            route = @enrollment[:route]
            unless self.class.pinned_route?(route: route, policy: 'enrollment_pinned_v1')
              raise ArgumentError, 'enrollment requires a pinned provider, instance and model'
            end
            raise ArgumentError, 'invalid enrollment trial_id' unless @enrollment[:trial_id].is_a?(String) && IDENTIFIER.match?(@enrollment[:trial_id])

            worker = configured.dig(:local_adoption, :worker_id)
            raise ArgumentError, 'invalid enrollment worker_id' unless worker.is_a?(String) && IDENTIFIER.match?(worker)
            raise ArgumentError, 'enrollment requires a private base_path' unless configured[:base_path].is_a?(String) && !configured[:base_path].strip.empty?

            validate_pinned_inputs!(configured: configured)
            validate_limits!(limits: configured.fetch(:canary_limits, {}))
          end

          def validate_pinned_inputs!(configured:)
            verification = configured.fetch(:local_verification)
            if configured[:canary] || verification[:request] || verification.key?(:successor) || @enrollment.key?(:job) ||
               (!@contract && @enrollment.keys.intersect?(%i[package_root package_sha256])) ||
               (verification.fetch(:repair, {}).keys - %i[enabled seed temperature top_p]).any?
              raise ArgumentError, 'enrollment cannot override pinned verification inputs'
            end
          end

          def validate_limits!(limits:)
            tokens = limits.fetch(:output_tokens, MAX_OUTPUT_TOKENS)
            raise ArgumentError, 'invalid enrollment output_tokens' unless tokens.is_a?(Integer) && tokens.positive?
            raise ArgumentError, 'enrollment requires one revision' unless limits.fetch(:max_revisions, 1).eql?(1)
          end

          def enrolled_settings(defaults:, configured:, context:, feedback:)
            scopes = { context: context[:request][:scope_sha256], feedback: feedback[:request][:scope_sha256] }
            adoption = defaults[:local_adoption].merge(
              enabled: configured[:local_adoption].fetch(:enabled, true), mode: 'verified_scope',
              feature_set: @effective_feature_set, source_scopes: scopes,
              worker_id: configured.dig(:local_adoption, :worker_id)
            )
            adoption[:retained_parent] = @contract[:manifest].fetch(:retained_parent) if @contract&.dig(:manifest, :retained_parent)
            # The native overlay merges hashes and unions arrays. Keep both
            # jobs out of the active slots so switching jobs cannot union them.
            action = configured[:local_verification].fetch(:input_action, 'dispatch')
            raise ArgumentError, 'unknown input action' unless %w[dispatch preview].include?(action)

            job = { canary: context[:canary], local_verification: context.slice(:request, :repair).merge(enabled: true, input_action: action) }
            limits = defaults[:canary_limits].merge(max_revisions: 1, max_recovery_attempts: 0,
                                                    **configured.fetch(:canary_limits, {}))
            if @contract
              job.merge!(base_path: configured[:base_path], canary_limits: limits, local_adoption: adoption)
              job[:local_verification].merge!(enrollment: @enrollment, successor: feedback)
            end
            verification = defaults[:local_verification].merge(enabled: true, repair: @repair, enrollment: @enrollment.merge(job: job), successor: feedback)
            defaults.merge(enabled: configured.fetch(:enabled, true), autonomous_build: configured.fetch(:autonomous_build, true),
                           base_path: configured[:base_path], build: defaults[:build].merge(configured.fetch(:build, {})),
                           local_adoption: adoption, local_verification: verification, canary_limits: limits)
          end

          def target(role:, control:)
            feature = @features.fetch(role.to_s)
            request = baseline_request(role: role, control: control, path: feature[:path])
            canary = json_load(File.read(request[:scope_path]))
            source_path = File.join(@source_root, feature[:path])
            raise ArgumentError, "#{role} source escapes registered root" unless File.realpath(source_path) == source_path

            source = File.binread(source_path)
            validate_target!(role: role, request: request, canary: canary, source: source, control: control)
            scope = repair_scope(feature: feature, role: role, source: source, task: canary[:objective], canary: canary)
            points = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new.descriptors(sources: { feature[:path] => source }, scope: scope)
            raise ArgumentError, "invalid #{role} statement bounds" unless points

            region = points.first.fetch(:region)
            span = region.slice(:first_line, :last_line)
            permission = control.fetch(:structural_symbol_keys, true)
            raise ArgumentError, 'invalid structural symbol grant' unless [true, false].include?(permission)

            scope[:local_context] = { span: span, structural_symbol_keys: permission }
            if role == :context
              request[:task_context] = scope.slice(:path, :source_sha256).merge(selector: scope[:statements].first, span: span,
                                                                                excerpt_sha256: Digest::SHA256.hexdigest(region[:before]))
            end
            control_pin(file: control.fetch(:case_manifest_file)) if role == :feedback
            { canary: canary, request: request, repair: @repair.merge(scope: scope) }
          end

          def baseline_request(role:, control:, path:)
            request = { mode: 'baseline', source_layout: 'canonical', source_root: @source_root, path: path,
                        trial_id: @enrollment.fetch(:trial_id), run_id: role.to_s }
            inputs = INPUTS
            inputs = inputs.merge(verification_dependencies: :verification_dependencies_file) if control.key?(:verification_dependencies_file)
            inputs.each do |name, key|
              pin = control_pin(file: control.fetch(key))
              request[:"#{name}_path"] = pin[:path]
              request[:"#{name}_sha256"] = pin[:sha256]
            end
            request
          end

          def validate_target!(role:, request:, canary:, source:, control:)
            sha = Digest::SHA256.hexdigest(source)
            unless (canary in { source: 'operator', base_revision: /\A[a-f0-9]{40}\z/, objective: String }) &&
                   canary[:repository] == @repository &&
                   !canary[:objective].strip.empty? && canary[:files] == [{ path: request[:path], sha256: sha }] && !canary.key?(:asset)
              raise ArgumentError, "#{role} scope does not pin the active repository target"
            end
            if canary.key?(:target) && canary[:target].slice(:owner, :method, :path) != @features.fetch(role.to_s).slice(:owner, :method, :path)
              raise ArgumentError, "#{role} target does not match its registered feature"
            end
            if role == :feedback && canary[:comparison] != 'static_public_interface'
              raise ArgumentError, 'the feedback scope must retain the caller parameter projection'
            end

            mapping = json_load(File.read(request[:suite_path]))
            return if mapping.values_at(:source_sha256, :spec_sha256, :prelude_sha256) == [sha, request[:spec_sha256], request[:prelude_sha256]] &&
                      (!control.key?(:case_manifest_file) || mapping[:case_manifest_sha256] == control[:case_manifest_file][:sha256])

            raise ArgumentError, "#{role} mapping does not match the frozen inputs"
          end

          def repair_scope(feature:, role:, source:, task:, canary:)
            lines = source.lines
            statement_lines = scope_statement_lines(role: role, canary: canary)
            statements = statement_lines.map do |line|
              { method: feature[:method], line: line, sha256: Digest::SHA256.hexdigest(lines.fetch(line - 1).strip) }
            end
            { path: feature[:path], source_sha256: Digest::SHA256.hexdigest(source), statements: statements, task: task }
          end

          # Derive statement lines from the scope (canary).  Schema v2+
          # packages declare target.line and allowed_statement_lines;
          # the v1 flat manifest falls back to the hardcoded STATEMENTS.
          def scope_statement_lines(role:, canary:)
            target_line = canary.dig(:target, :line)
            allowed = Array(canary[:allowed_statement_lines])
            return allowed.empty? ? [target_line] : allowed if target_line.is_a?(Integer) && target_line.positive?

            STATEMENTS.fetch(role)
          end

          def verify_dependencies!(request:, feedback:)
            dependency = json_load(File.read(request[:verification_dependencies_path]))
            target = feedback.fetch(:canary).fetch(:files).first
            return if dependency == { schema_version: 1, readonly_sources: [target.merge(source: File.binread(File.join(@source_root, target[:path])))] }

            raise ArgumentError, 'context dependency does not match baseline feedback'
          end

          def sealed_cases(rows:)
            raise ArgumentError, 'missing sealed cases' unless rows.is_a?(Array) && !rows.empty?

            ids = rows.map { |row| row.fetch(:case_id) }
            raise ArgumentError, 'invalid case identity' unless ids.uniq == ids && ids.all? { |id| id.is_a?(String) && IDENTIFIER.match?(id) }

            rows.map do |row|
              files = CASE_FILES.to_h do |key|
                file = row.fetch(key)
                private_path = nil
                if key == :sealed_data_file && file[:path].nil?
                  root = @enrollment[:transfer_data_root]
                  private_path = root.is_a?(Hash) ? root.fetch(row[:case_id]) : File.join(root.to_s, "#{row[:case_id]}.json")
                  file = file.merge(path: private_path)
                end
                [key, control_pin(file: file, private_path: private_path)]
              end
              row.slice(:case_id, :method, :owner, :source_path).merge(files)
            end
          end

          def control_pin(file:, private_path: nil)
            raise ArgumentError, 'invalid enrollment control' unless file.is_a?(Hash) && file[:sha256].is_a?(String)

            configured_path = private_path || (File.expand_path(file[:path], @package_root) if file[:path].is_a?(String))
            raise ArgumentError, 'missing private enrollment control path' unless configured_path.is_a?(String)

            path = File.realpath(configured_path)
            allowed = private_path || path.start_with?("#{@package_root}/")
            unless allowed && File.file?(path) && Digest::SHA256.file(path).hexdigest == file[:sha256]
              raise ArgumentError, "invalid enrollment control #{file[:path]}"
            end

            file.merge(path: path)
          end

          # Retained for callers inspecting historical startup packages.
          def resolve_package(trial_id:)
            self.class.resolve_package(trial_id: trial_id, enrollment: {})
          end
        end
      end
    end
  end
end
