# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'securerandom'
require 'concurrent'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/local_adoption_sources'
require 'legion/extensions/mind_growth/helpers/managed_adoption'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Selection never loads proposed Ruby in the caller. Only native startup
        # can bind this one verified source, before CanaryPractice is included.
        class LocalAdoption
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::JSON::Helper
          include Legion::Extensions::MindGrowth::Helpers::LocalAdoptionSources
          include Legion::Extensions::MindGrowth::Helpers::ManagedAdoption

          TARGET = 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb'
          FEEDBACK_TARGET = 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb'
          class Rejected < StandardError
          end
          LOADED = Concurrent::AtomicReference.new

          def self.loaded(**) = LOADED.get&.dup

          def self.record_loaded(result:, **)
            LOADED.set(result.freeze)
          end

          def select(verification_id:, **)
            prepare!
            authorize!(verification_id: verification_id)
            return select_source_set(verification_id: verification_id) if source_set_policy?

            verified!(verification_id: verification_id)
            locked do
              previous = selection
              if previous && previous[:generation_id] && previous[:verification_id] == verification_id
                return evidence(pointer: previous, status: :already_selected)
              end
              raise Rejected, 'Roll back the current generation before selecting another' if previous && previous[:generation_id]

              parent = previous&.fetch(:generation_id)
              binding = @record[:binding]
              manifest = { worker_id: @policy[:worker_id], parent_generation_id: parent, rollback_target: parent,
                           verification_id: verification_id, candidate_id: binding[:candidate_id],
                           scope_sha256: binding[:request][:scope_sha256], path: TARGET,
                           source_sha256: binding[:source_digests].fetch(TARGET), candidate_sha256: binding[:candidate_digests].fetch(TARGET),
                           provenance: record_provenance, readonly_digests: @readonly_digests }
              manifest[:generation_id] = digest(value: manifest)
              id = manifest[:generation_id]
              write_once(path: source_path(id: id), bytes: @record[:candidate_sources].fetch(TARGET))
              bytes = json_dump(manifest)
              write_once(path: manifest_path(id: id), bytes: bytes)
              pointer = { generation_id: id, verification_id: verification_id, manifest_sha256: Digest::SHA256.hexdigest(bytes), rollback_target: parent }
              pointer = publish(pointer: pointer)
              evidence(pointer: pointer, status: :selected)
            end
          rescue Rejected => e
            handle_exception(e, level: :warn, operation: :select_local_generation)
            { success: false, status: :held, reason: :adoption_rejected, error: e.message }
          end

          def rollback(expected_generation_id: nil, **)
            prepare!(recovery: true)
            return rollback_source_set(expected_generation_id: expected_generation_id) if source_set_policy?

            locked do
              previous = selection
              raise Rejected, 'An expected generation identity is required' unless checksum?(value: expected_generation_id)

              if previous && previous[:rolled_back_from] == expected_generation_id
                authorize!(verification_id: previous[:verification_id])
                verified!(verification_id: previous[:verification_id])
                return evidence(pointer: previous, status: :already_rolled_back)
              end
              raise Rejected, 'No selected generation to roll back' unless previous && previous[:generation_id]
              raise Rejected, 'The selected generation changed' unless previous[:generation_id] == expected_generation_id

              authorize!(verification_id: previous[:verification_id])
              verified!(verification_id: previous[:verification_id])

              target = generation(pointer: previous)[:rollback_target]
              pointer = { generation_id: target, verification_id: previous[:verification_id], rollback_target: nil,
                          rolled_back_from: expected_generation_id }
              if target
                bytes = read!(path: manifest_path(id: target))
                pointer[:manifest_sha256] = Digest::SHA256.hexdigest(bytes)
                pointer[:rollback_target] = json_load(bytes).fetch(:rollback_target)
                generation(pointer: pointer)
              end
              pointer = publish(pointer: pointer)
              evidence(pointer: pointer, status: :rolled_back)
            end
          rescue Rejected => e
            handle_exception(e, level: :warn, operation: :rollback_local_generation)
            { success: false, status: :held, reason: :adoption_rejected, error: e.message }
          end

          # Read the durable selection and compare it with this process's
          # already-bound receipt. Selection itself never loads Ruby.
          def pending_selection(**)
            prepare!(recovery: managed_policy_requested?(policy: settings[:local_adoption]))
            return source_set_pending_selection if source_set_policy?

            pointer = selection
            authorize!(verification_id: pointer[:verification_id]) if pointer
            verified!(verification_id: pointer[:verification_id]) if pointer
            status = selection_status(pointer: pointer)
            result = evidence(pointer: pointer, status: status).merge(reference: nil)
            raise SecurityError, 'The selected generation changed while reading' unless selection == pointer

            result
          rescue Rejected, Legion::JSON::ParseError, KeyError, IOError, SystemCallError, SecurityError => e
            handle_exception(e, level: :warn, operation: :pending_local_generation)
            { success: false, status: :held, reason: :adoption_rejected, error: e.message }
          end

          # Return the registered original source set. This is a read-only G0
          # snapshot and is independent of the durable selected pointer.
          def baseline_snapshot(**)
            prepare!(reading: true)
            return unless source_set_policy?

            source_set_baseline
          rescue Rejected, Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected, Legion::JSON::ParseError, KeyError, IOError, SystemCallError,
                 SecurityError => e
            handle_exception(e, level: :warn, operation: :baseline_local_generation)
            nil
          end

          # Invalid selected bytes stop startup; no fallback can conceal them.
          def load_selected(**)
            policy = settings[:local_adoption]
            if policy.is_a?(Hash) && policy[:enabled] == false
              return registered_cold_baseline(policy: policy) if cold_worker_feature_set?(policy: policy)

              return { success: true, loaded: false, status: :disabled }
            end

            managed_requested = managed_policy_requested?(policy: policy)
            return unavailable_managed_descriptor(policy: policy) if managed_requested && !managed_owner_context?

            if adoption_command_absent?(policy: policy)
              @policy = policy
              result = evidence(pointer: nil, status: :baseline).merge(loaded: false, loaded_path: baseline_path,
                                                                       loaded_sha256: Digest::SHA256.file(baseline_path).hexdigest,
                                                                       pid: ::Process.pid)
              self.class.record_loaded(result: result)
              return result
            end

            prepare!(starting: true, recovery: managed_requested)
            return load_selected_source_set(managed: managed_requested) if source_set_policy?

            pointer = selection
            if pointer && pointer[:generation_id]
              authorize!(verification_id: pointer[:verification_id])
              verified!(verification_id: pointer[:verification_id])
              manifest = generation(pointer: pointer)
              raise SecurityError, 'Growth source is already bound' if Legion::Extensions::MindGrowth::Helpers.const_defined?(:CanaryPractice, false)

              path = source_path(id: manifest[:generation_id])
              require path
              loaded_sources = loaded_source_identities(path: path, expected_sha256: manifest[:candidate_sha256])
              result = evidence(pointer: pointer, status: :loaded).merge(loaded: true, loaded_path: path,
                                                                         loaded_sha256: manifest[:candidate_sha256], loaded_sources: loaded_sources,
                                                                         pid: ::Process.pid)
            else
              if pointer
                authorize!(verification_id: pointer[:verification_id])
                verified!(verification_id: pointer[:verification_id])
              end
              result = evidence(pointer: pointer, status: :baseline).merge(loaded: false, loaded_path: baseline_path,
                                                                           loaded_sha256: Digest::SHA256.file(baseline_path).hexdigest,
                                                                           pid: ::Process.pid)
            end
            self.class.record_loaded(result: result)
            result
          rescue Rejected => e
            return rejected_managed_descriptor(error: e, policy: policy) if managed_requested

            raise SecurityError, e.message
          end

          private

          def adoption_command_absent?(policy:)
            return false unless policy.is_a?(Hash)

            rollback = policy[:rollback]
            policy[:enabled] == true && policy[:mode] == 'explicit' &&
              policy[:worker_id].nil? && policy[:verification_id].nil? && policy[:scope_sha256].nil? &&
              policy[:feature_set].nil? && policy[:source_scopes].nil? && policy[:retained_parent].nil? &&
              rollback.is_a?(Hash) && (rollback[:enabled] == false || rollback[:expected_generation_id].nil?) &&
              !adoption_store_present?
          end

          def adoption_store_present?
            base_path = settings[:base_path]
            return false unless base_path.is_a?(String)

            path = File.join(File.expand_path(base_path), 'local-adoption')
            File.directory?(path) && !Dir.empty?(path)
          end

          def selection_status(pointer:)
            loaded = self.class.loaded
            return :baseline if pointer.nil? && !loaded&.dig(:loaded)

            expected = { pid: ::Process.pid, worker_store_path: @root, worker_id: @policy[:worker_id],
                         selection_id: pointer&.fetch(:selection_id), generation_id: pointer&.fetch(:generation_id),
                         verification_id: pointer&.fetch(:verification_id), loaded: !pointer.nil? }
            return :restart_required unless loaded && loaded.slice(*expected.keys) == expected

            pointer ? :active : :baseline
          end

          def canary_scope_available?
            return true if managed_release_policy?
            return true if settings[:canary].is_a?(Hash)

            enrollment = settings[:local_verification]
            enrollment.is_a?(Hash) && enrollment.dig(:enrollment, :job, :canary).is_a?(Hash)
          end

          def prepare!(reading: false, starting: false, recovery: false)
            @policy = settings[:local_adoption]
            @recovery_read = recovery
            @managed_record = managed_policy_record(policy: @policy, recovery: recovery)
            unless @policy.is_a?(Hash) && (reading || @policy[:enabled] == true) && @policy[:worker_id].is_a?(String) &&
                   @policy[:worker_id].match?(/\A[a-zA-Z0-9][\w.-]{0,127}\z/) && %w[explicit verified_scope].include?(@policy[:mode]) &&
                   settings[:enabled] == true && settings[:autonomous_build] == true && canary_scope_available?
              raise Rejected, 'A scoped local adoption policy is required'
            end

            builder = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new
            workspace = if starting && new_enrollment_workspace?
                          builder.preparation_root
                        else
                          builder.resolve
                        end
            raise Rejected, "Invalid local adoption workspace: #{workspace[:error]}" unless workspace[:success]

            @verification_root = workspace[:path]
            @root = source_store_root(workspace_root: @verification_root)
            @directory = File.join(@root, 'local-adoption', @policy[:worker_id])
            @source_set_engine = nil
            @source_set_authority = nil
            validate_mode!
          end

          # Only a configured initial enrollment can provision its private
          # controller. A selected child or historical read never creates one.
          def new_enrollment_workspace?
            root = settings[:base_path]
            return false unless root.is_a?(String) && !root.empty? && !File.exist?(root)
            return false unless @policy[:mode] == 'verified_scope' && @policy[:retained_parent].nil?

            settings.dig(:local_verification, :enrollment, :job).is_a?(Hash)
          end

          # Episodes keep their own execution and approval records. The native
          # source lineage stays in its existing store so parent generation IDs,
          # selection history and rollback remain real, not copied receipts.
          def source_store_root(workspace_root:)
            @retained_parent = Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.inherited_parent(
              root: workspace_root, policy: @policy
            )
            @retained_parent ? @retained_parent[:store_root] : workspace_root
          rescue ArgumentError => e
            raise Rejected, e.message
          end

          def validate_mode!
            if managed_release_policy?
              raise Rejected, 'Invalid managed source scopes' unless @policy[:source_scopes].nil? || @policy[:source_scopes].is_a?(Hash)

              source_set_engine
              return
            end

            if @policy[:feature_set] || @policy[:source_scopes]
              unless source_set_policy? && @policy[:mode] == 'verified_scope' && @policy[:source_scopes].is_a?(Hash)
                raise Rejected, 'An enrolled source-set policy is required'
              end

              source_set_engine
            elsif @policy[:mode] == 'explicit'
              raise Rejected, 'An explicit verification pin is required' unless checksum?(value: @policy[:verification_id])
            elsif !checksum?(value: @policy[:scope_sha256])
              raise Rejected, 'A preapproved generated scope is required'
            end
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            raise Rejected, e.message
          end

          def authorize!(verification_id:)
            raise Rejected, 'Invalid verification identity' unless checksum?(value: verification_id)

            return unless @policy[:mode] == 'explicit'
            raise Rejected, 'The verification must be pinned for this worker' unless verification_id == @policy[:verification_id]
          end

          def verified!(verification_id:)
            record = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verified(verification_id: verification_id)
            unless record.is_a?(Hash) && record[:qualified] == true && record[:approved] == true
              raise Rejected, 'The independent verification is missing or stale'
            end

            binding = record[:binding]
            record[:candidate_sources] = record.fetch(:candidate_sources).transform_keys(&:to_s)
            binding[:source_digests] = binding.fetch(:source_digests).transform_keys(&:to_s)
            binding[:candidate_digests] = binding.fetch(:candidate_digests).transform_keys(&:to_s)
            authorize_record!(record: record, verification_id: verification_id)

            changed = binding[:source_digests].keys.reject { |path| binding[:source_digests][path] == binding[:candidate_digests][path] }
            unless changed == [TARGET] && Digest::SHA256.file(baseline_path).hexdigest == binding[:source_digests][TARGET] &&
                   Digest::SHA256.hexdigest(record[:candidate_sources].fetch(TARGET)) == binding[:candidate_digests][TARGET]
              raise Rejected, 'The verified source does not match this worker'
            end

            @readonly_digests = readonly_dependencies(record: record)
            @record = record
          end

          def readonly_dependencies(record:)
            return {} unless record[:classification] == 'model_generated_repair'

            declared = record.dig(:binding, :source_snapshot, :source_digests)
            raise Rejected, 'Canonical readonly dependency binding is required' unless declared.is_a?(Hash)

            declared = declared.transform_keys(&:to_s)
            unless declared.keys.sort == [TARGET, FEEDBACK_TARGET].sort && declared.values.all? { |value| checksum?(value: value) }
              raise Rejected, 'Unsupported canonical readonly dependency binding'
            end

            expected = declared.fetch(FEEDBACK_TARGET)
            raise Rejected, 'The readonly feedback dependency changed' unless Digest::SHA256.hexdigest(read!(path: feedback_path)) == expected

            { FEEDBACK_TARGET => expected }
          end

          def loaded_source_identities(path:, expected_sha256:)
            {
              TARGET          => loaded_source(owner: Legion::Extensions::MindGrowth::Helpers::CanaryPractice, function: :location_input,
                                               expected_path: path, expected_sha256: expected_sha256),
              FEEDBACK_TARGET => loaded_source(owner: Legion::Extensions::MindGrowth::Helpers::RevisionFeedback, function: :feedback_input,
                                               expected_path: feedback_path, expected_sha256: @readonly_digests[FEEDBACK_TARGET])
            }
          end

          def loaded_source(owner:, function:, expected_path:, expected_sha256:)
            member = owner.instance_method(function)
            actual = member.source_location&.first
            unless member.owner == owner && actual && File.realpath(actual) == File.realpath(expected_path)
              raise SecurityError, 'Loaded context implementation has an unexpected origin'
            end

            checksum = Digest::SHA256.hexdigest(read!(path: actual))
            raise SecurityError, 'Loaded context implementation changed' if expected_sha256 && checksum != expected_sha256

            { path: actual, sha256: checksum, owner: owner.name, method: function.to_s }
          end

          def authorize_record!(record:, verification_id:)
            binding = record[:binding]
            producer_scope = binding.dig(:request, :scope_sha256)
            raise Rejected, 'The verified source binding is invalid' unless record[:verification_id] == verification_id && checksum?(value: producer_scope)
            if @policy[:mode] == 'verified_scope' && producer_scope != @policy[:scope_sha256]
              raise Rejected, 'The generated verification must match the preapproved scope'
            end

            raise Rejected, 'The verification provenance does not match this adoption policy' unless eligible_provenance?(record: record)
          end

          def eligible_provenance?(record:)
            # CandidateVerification authenticates the complete producer chain;
            # this additional gate limits which earned provenance is enrolled.
            return record[:classification] == 'assisted_mechanics_only' if @policy[:mode] == 'explicit'
            return true if record[:classification] == 'generated'
            return false unless record[:classification] == 'model_generated_repair'

            admission = record.dig(:binding, :admission)
            return false unless admission in { generation_id: String => generated, artifact_sha256: String => artifact,
                                              parent: { kind: String => kind, id: String => parent, **nil }, **nil }

            %w[verification evaluation].include?(kind) && [generated, artifact, parent].all? { |id| checksum?(value: id) }
          end

          def record_provenance
            detail = { classification: @record[:classification] }
            return detail unless @record[:classification] == 'model_generated_repair'

            detail.merge(@record[:binding].fetch(:admission))
          end

          def current_provenance?(manifest:)
            return manifest[:provenance] == record_provenance if manifest.key?(:provenance)

            @record[:classification] != 'model_generated_repair'
          end

          def locked
            [File.join(@root, 'local-adoption'), @directory].each do |path|
              FileUtils.mkdir_p(path, mode: 0o700)
              raise SecurityError, 'Invalid adoption directory' unless File.directory?(path) && File.realpath(path) == path
            end
            File.open(File.join(@directory, 'selection.lock'), File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
              raise SecurityError, 'Invalid adoption lock' unless lock.stat.file? && lock.stat.nlink == 1

              lock.flock(File::LOCK_EX)
              yield
            end
          end

          def selection
            path = selection_path
            return unless File.exist?(path)

            row = json_load(read!(path: path))
            unless row.is_a?(Hash) && (!row.key?(:schema_version) || [1, 2].include?(row[:schema_version])) &&
                   row[:selection_id] == selection_digest(value: row.except(:selection_id)) &&
                   checksum?(value: row[:verification_id]) && (row[:generation_id].nil? || checksum?(value: row[:generation_id]))
              raise SecurityError, 'Invalid generation selection'
            end

            row
          end

          def generation(pointer:)
            id = pointer[:generation_id]
            bytes = read!(path: manifest_path(id: id))
            row = json_load(bytes)
            unless legacy_generation?(row: row) &&
                   row[:generation_id] == id && digest(value: row.except(:generation_id)) == id &&
                   Digest::SHA256.hexdigest(bytes) == pointer[:manifest_sha256] && row[:worker_id] == @policy[:worker_id] &&
                   row[:verification_id] == @record[:verification_id] && row[:path] == TARGET &&
                   row[:candidate_id] == @record[:binding][:candidate_id] && row[:scope_sha256] == @record[:binding][:request][:scope_sha256] &&
                   current_provenance?(manifest: row) &&
                   row.fetch(:readonly_digests, {}).transform_keys(&:to_s) == @readonly_digests &&
                   generation_sources_match?(manifest: row, id: id)
              raise SecurityError, 'Invalid verified generation'
            end

            row
          end

          def legacy_generation?(row:)
            row.is_a?(Hash) && (!row.key?(:schema_version) || row[:schema_version] == 1)
          end

          def generation_sources_match?(manifest:, id:)
            manifest[:source_sha256] == @record[:binding][:source_digests][TARGET] &&
              manifest[:candidate_sha256] == @record[:binding][:candidate_digests][TARGET] &&
              Digest::SHA256.hexdigest(read!(path: source_path(id: id))) == manifest[:candidate_sha256]
          end

          def publish(pointer:)
            row = pointer.merge(selection_id: selection_digest(value: pointer))
            bytes = pointer[:schema_version] == 2 ? canonical_source_json(value: row) : json_dump(row)
            write_once(path: File.join(@directory, "selection-#{row[:selection_id]}.json"), bytes: bytes)
            File.open(@directory, File::RDONLY, &:fsync)
            temporary = File.join(@directory, "selected-#{SecureRandom.hex(12)}.tmp")
            File.open(temporary, 'wx', 0o600) do |file|
              file.write(bytes)
              file.flush
              file.fsync
            end
            File.rename(temporary, selection_path)
            File.open(@directory, File::RDONLY, &:fsync)
            row
          end

          def evidence(pointer:, status:)
            selected = pointer || {}
            id = selected[:generation_id]
            manifest = id ? generation(pointer: selected) : {}
            provenance = manifest.fetch(:provenance, {})
            { success: true, status: status, worker_id: @policy[:worker_id], generation_id: id,
              worker_store_path: @root, selection_path: @directory && selection_path, selection_id: selected[:selection_id],
              parent_generation_id: manifest[:parent_generation_id], rollback_target: selected[:rollback_target],
              rolled_back_from: selected[:rolled_back_from], classification: provenance[:classification],
              producer_generation_id: provenance[:generation_id], producer_parent: provenance[:parent], producer_artifact_sha256: provenance[:artifact_sha256],
              verification_id: selected.fetch(:verification_id, @policy[:verification_id]), candidate_id: manifest[:candidate_id],
              source_sha256: manifest.fetch(:source_sha256) { Digest::SHA256.file(baseline_path).hexdigest },
              candidate_sha256: manifest[:candidate_sha256], selected_manifest_path: id && manifest_path(id: id),
              selected_manifest_sha256: selected[:manifest_sha256] }
          end

          def read!(path:)
            raise SecurityError, 'Invalid adoption path' unless File.file?(path) && File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              raise SecurityError, 'Invalid adoption file' unless file.stat.file? && file.stat.nlink == 1

              bytes = file.read((settings[:canary_limits][:input_bytes] * 8) + 1)
              raise SecurityError, 'Oversized adoption file' if bytes.bytesize > settings[:canary_limits][:input_bytes] * 8

              bytes
            end
          end

          def write_once(path:, bytes:)
            if File.exist?(path)
              raise SecurityError, 'An immutable generation changed' unless read!(path: path) == bytes

              return
            end
            File.open(path, 'wx', 0o400) do |file|
              file.write(bytes)
              file.flush
              file.fsync
            end
          end

          # A G0 cold worker preserves the trial's feature_set but disables
          # adoption. Require the actual registered baseline sources and verify
          # each owner/method source_location and digest. No selected-generation
          # load; ordinary non-worker disabled stays exactly :disabled.
          def cold_worker_feature_set?(policy:)
            policy[:feature_set].is_a?(String) && Thread.current[:mind_growth_successor_channel]
          end

          def registered_cold_baseline(policy:)
            features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: policy[:feature_set])
            root = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.source_root(feature_set: policy[:feature_set], fallback: Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::PROJECT_ROOT)
            paths = features.to_h { |_, feature| [feature[:path], File.join(root, feature[:path])] }
            context_path = features.fetch('context')[:path]

            features.each_value { |feature| require paths.fetch(feature[:path]) }

            observed = features.to_h do |_, feature|
              [feature[:path], cold_observed_role(feature: feature, expected_path: paths.fetch(feature[:path]))]
            end
            digests = observed.transform_values { |row| row[:sha256] }
            authorities = digests.transform_values { { kind: 'baseline' } }
            checksum = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(
              value: { feature_set: policy[:feature_set], source_digests: digests, authorities: authorities }
            )
            result = { success: true, loaded: false, status: :baseline, pid: ::Process.pid,
                       feature_set: policy[:feature_set], source_digests: digests,
                       source_set_sha256: checksum,
                       loaded_path: paths.fetch(context_path), loaded_sha256: digests.fetch(context_path),
                       loaded_sources: observed, generation_id: nil, reference: nil,
                       verification_id: nil, selection_id: nil, worker_store_path: nil, selection_path: nil }
            self.class.record_loaded(result: result)
            result
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :registered_cold_baseline)
            { success: true, loaded: false, status: :disabled }
          end

          def cold_observed_role(feature:, expected_path:)
            owner = feature[:owner].split('::').reject(&:empty?).inject(Object) { |ns, name| ns.const_get(name, false) }
            name = feature[:method].to_sym
            method_obj = if owner.is_a?(Module) && (owner.method_defined?(name, false) || owner.private_method_defined?(name, false))
                           owner.instance_method(name)
                         elsif owner.respond_to?(name)
                           owner.method(name)
                         end
            raise SecurityError, "Registered method #{name} not loaded on #{feature[:owner]}" unless method_obj

            actual_path = method_obj.source_location&.first
            raise SecurityError, "Loaded #{name} has unexpected origin" unless actual_path && File.realpath(actual_path) == File.realpath(expected_path)

            { path: actual_path, sha256: Digest::SHA256.file(actual_path).hexdigest, owner: feature[:owner], method: feature[:method] }
          end

          def checksum?(value:) = value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)
          def digest(value:) = Digest::SHA256.hexdigest(json_dump(value))
          def baseline_path = File.expand_path('canary_practice.rb', __dir__)
          def feedback_path = File.expand_path('revision_feedback.rb', __dir__)
          def source_path(id:) = File.join(@directory, "generation-#{id}.rb")
          def manifest_path(id:) = File.join(@directory, "generation-#{id}.json")
          def selection_path = File.join(@directory, 'selected.json')
        end
      end
    end
  end
end
