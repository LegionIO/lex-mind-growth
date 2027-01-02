# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/retained_repair_use'
require 'legion/extensions/mind_growth/helpers/source_set_authority'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Source sets share LocalAdoption's existing lock and atomic publisher.
        # Selecting bytes never loads them or repeats evaluation.
        module LocalAdoptionSources
          SOURCE_DOT_ENTRIES = %w[. ..].freeze

          # Re-authenticate the published selection, not a job's proposed ID.
          # A rollback can select the same generation with a new selection ID.
          def source_set_pending_selection
            prepare!(reading: true, recovery: @recovery_read == true)
            source_set_reject!('An enrolled source-set policy is required') unless source_set_policy?

            pointer = selection
            state = current_source_set(pointer: pointer)
            if managed_release_policy? && !current_managed_parent?(state: state)
              return source_set_evidence(pointer: pointer, state: state, status: :held).merge(success: false, reason: :current_qualification_unavailable)
            end

            status = source_selection_status(pointer: pointer, state: state)
            result = source_set_evidence(pointer: pointer, state: state, status: status)
            source_set_reject!('The selected generation changed while reading') unless selection == pointer

            result
          rescue Legion::Extensions::MindGrowth::Helpers::LocalAdoption::Rejected, Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected,
                 Legion::JSON::ParseError, KeyError, IOError, SystemCallError, SecurityError => e
            handle_exception(e, level: :warn, operation: :pending_local_generation)
            { success: false, status: :held, reason: :adoption_rejected, error: e.message }
          end

          def snapshot(reference:, current:, **)
            return unless [true, false].include?(current)

            loaded = self.class.loaded
            if loaded && loaded[:reference] == reference && !settings.dig(:local_adoption, :retained_parent) &&
               Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.inherited_root
              return Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.snapshot(reference: reference, current: current)
            end

            managed = managed_policy_requested?(policy: settings[:local_adoption])
            prepare!(reading: true, recovery: managed)
            return unless source_set_policy?

            state = source_set_archive(reference: reference, current: current).fetch(:state)
            return if managed && current && !current_managed_parent?(state: state)

            state
          rescue Legion::Extensions::MindGrowth::Helpers::LocalAdoption::Rejected, Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected,
                 Legion::JSON::ParseError, KeyError, IOError, SystemCallError, SecurityError => e
            handle_exception(e, level: :warn, operation: :snapshot_local_generation)
            nil
          end

          # The restoration invocation identifies the NEW rollback selection,
          # not the original selection of the same generation. Authenticate its
          # archived rollback edge without depending on today's active pointer.
          def rollback_snapshot(reference:, successor_reference:, **)
            prepare!(reading: true)
            return unless source_set_policy?

            archive = source_set_archive(reference: reference, current: false)
            return unless archive[:selection][:rolled_back_reference] == successor_reference &&
                          archive[:selection][:rolled_back_from] == successor_reference[:generation_id]

            archive[:state]
          rescue Legion::Extensions::MindGrowth::Helpers::LocalAdoption::Rejected, Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected,
                 Legion::JSON::ParseError, KeyError, IOError, SystemCallError, SecurityError => e
            handle_exception(e, level: :warn, operation: :snapshot_restored_generation)
            nil
          end

          # Resolve producer identities in their original verification contexts.
          # A new workspace must not reinterpret an absent local approval as
          # permission to replay the selected generation's spent producer job.
          def producer_requests(reference:, **)
            state = snapshot(reference: reference, current: true)
            return unless state

            ids = state[:authorities].values.filter_map { |entry| entry[:verification_id] }.uniq
            return if ids.empty?

            requests = ids.map do |id|
              record = source_set_authority.verified(verification_id: id)
              if record && record[:record_kind] == 'managed_qualification'
                record[:binding].slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref, :origin)
              else
                record&.dig(:binding, :request)
              end
            end
            requests if requests.all?(Hash)
          end

          # Authenticate the child by reference, then return its immediate
          # parent's archived state. For root transitions (parent_reference nil)
          # returns the genuine installed baseline. Never fabricates ancestry;
          # returns nil on any invalid child, parent or cycle.
          def parent_snapshot(reference:, current:, **)
            return unless [true, false].include?(current)

            prepare!(reading: true)
            return unless source_set_policy?

            child = source_set_archive(reference: reference, current: current)
            manifest = child[:manifest]
            parent_ref = manifest.dig(:source_set, :transition, :parent_reference)
            if parent_ref
              parent = source_set_archive(reference: parent_ref, current: false)
              parent[:state]
            else
              source_set_baseline
            end
          rescue Legion::Extensions::MindGrowth::Helpers::LocalAdoption::Rejected, Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected,
                 Legion::JSON::ParseError, KeyError, IOError, SystemCallError, SecurityError => e
            handle_exception(e, level: :warn, operation: :parent_snapshot_local_generation)
            nil
          end

          # Cold-load the authenticated G0 parent of the given G1 child
          # reference into this fresh interpreter. For a non-nil parent:
          # requires from the archived source tree; for a root transition:
          # requires from the registered installed paths. Both observe actual
          # loaded method source_location and digest after require, then
          # record via LOADED. The G1 durable pointer must be unchanged
          # before and after binding. Growth source modules must NOT already
          # be defined (SecurityError, same as load_source_set).
          #
          # Child discovery contract: the caller sets
          # Thread.current[:mind_growth_comparison_parent] to the G1 child
          # reference before Canary startup. load_comparison_parent runs
          # instead of load_selected; never both in one process.
          def load_comparison_parent(reference:, **)
            prepare!(reading: true)
            source_set_reject!('An enrolled source-set policy is required') unless source_set_policy?

            pointer = selection
            child = source_set_archive(reference: reference, current: true)
            parent_ref = child[:manifest].dig(:source_set, :transition, :parent_reference)
            result = if parent_ref
                       parent = source_set_archive(reference: parent_ref, current: false)
                       load_source_generation(pointer: parent[:selection], state: parent[:state], selected_pointer: pointer)
                     else
                       load_comparison_baseline(pointer: pointer)
                     end
            result = result.merge(comparison_child_reference: reference)
            result = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.deep_freeze(result)
            self.class.record_loaded(result: result)
            result
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            source_set_reject!(e.message)
          end

          private

          def source_set_policy? = @policy[:feature_set].is_a?(String)

          def source_selection_status(pointer:, state:)
            loaded = self.class.loaded
            if loaded && loaded[:descriptor_ready] == true && loaded[:pid] == ::Process.pid && loaded[:reference] == state[:reference] &&
               loaded[:selection_id] == pointer&.[](:selection_id)
              return state[:reference] ? :active : :baseline
            end
            return :baseline if pointer.nil? && !loaded&.dig(:loaded)

            expected = { pid: ::Process.pid, worker_store_path: @root, worker_id: @policy[:worker_id],
                         selection_id: pointer&.fetch(:selection_id), reference: state[:reference], loaded: !state[:reference].nil?,
                         source_set_sha256: state[:source_set_sha256] }
            return :restart_required unless loaded && loaded.slice(*expected.keys) == expected

            state[:reference] ? :active : :baseline
          end

          def source_set_engine
            scopes = @policy[:source_scopes]
            scopes = {} if managed_release_policy? && scopes.nil?
            @source_set_engine ||= Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.new(
              feature_set: @policy[:feature_set], source_scopes: scopes, authority: source_set_authority
            )
          end

          def source_set_authority
            @source_set_authority ||= Legion::Extensions::MindGrowth::Helpers::SourceSetAuthority.new(
              parent_context: @retained_parent&.fetch(:context, nil) || @retained_parent&.dig(:decision, :retained_context),
              recovery:       @recovery_read == true && managed_release_policy?
            )
          end

          # An archived transition keeps the scope that independently approved
          # it. A later contract's scopes govern new edits, not prior ancestry.
          def source_archive_engine(manifest:)
            authorities = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical(manifest.fetch(:authorities))
            scopes = source_set_features.filter_map do |role, feature|
              descriptor = authorities.fetch(feature[:path])
              [role, descriptor.fetch('scope_sha256')] if descriptor['kind'] == 'verified'
            end.to_h
            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.new(feature_set: @policy[:feature_set], source_scopes: scopes,
                                                                           authority: source_set_authority)
          end

          def select_source_set(verification_id:)
            locked do
              previous = selection
              base = current_source_set(pointer: previous) do |child|
                if child[:manifest][:schema_version] == 2 && child[:manifest][:verification_id] == verification_id
                  return reselect_source_child(previous: previous, child: child)
                end
              end
              if previous && previous[:generation_id] && previous[:verification_id] == verification_id
                return source_set_evidence(pointer: previous, state: base, status: :already_selected)
              end

              draft = source_set_engine.compose(base: base, verification_id: verification_id)
              earned = source_set_authority.verified(verification_id: verification_id)
              candidate_id = earned&.dig(:binding, :candidate_id)
              source_set_reject!('Invalid verified candidate identity') unless checksum?(value: candidate_id)

              parent = base[:reference]&.fetch(:generation_id)
              manifest = { schema_version: 2, worker_id: @policy[:worker_id], parent_generation_id: parent, rollback_target: parent,
                           verification_id: verification_id, candidate_id: candidate_id, source_set: draft[:manifest] }
              if @retained_parent
                context = Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.context(root: @verification_root)
                source_set_reject!('The new episode verification context is unavailable') unless context

                manifest[:verification_context] = context
                ancestor = @retained_parent[:context] || @retained_parent.dig(:decision, :retained_context)
                manifest[:parent_episode_context] = ancestor if ancestor
              end
              manifest[:generation_id] = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: manifest)
              id = manifest[:generation_id]
              stage_source_tree(id: id, sources: draft[:sources])
              bytes = canonical_source_json(value: manifest)
              write_once(path: manifest_path(id: id), bytes: bytes)
              File.open(@directory, File::RDONLY, &:fsync)
              state = source_set_engine.verify(manifest: draft[:manifest], sources: read_source_tree(id: id), base: base)
              pointer = { schema_version: 2, generation_id: id, verification_id: verification_id, manifest_sha256: Digest::SHA256.hexdigest(bytes),
                          rollback_target: parent, feature_set: @policy[:feature_set], source_set_sha256: state[:source_set_sha256] }
              pointer = publish(pointer: pointer)
              state = source_set_engine.with_reference(state: state, reference: source_set_reference(pointer: pointer))
              source_set_evidence(pointer: pointer, state: state, status: :selected)
            end
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected, Legion::JSON::ParseError, KeyError, IOError, SystemCallError,
                 SecurityError => e
            source_set_reject!(e.message)
          end

          # A rollback gives the parent a new selection ID. The child's
          # approval belongs to the original parent selection, not a new edit
          # against that ID. Republish only the authenticated archived child.
          def reselect_source_child(previous:, child:)
            pointer = child[:selection].except(:selection_id).merge(reselected_after: previous[:selection_id])
            pointer = publish(pointer: pointer)
            state = source_set_engine.with_reference(state: child[:state], reference: source_set_reference(pointer: pointer))
            source_set_evidence(pointer: pointer, state: state, status: :selected)
          end

          def rollback_source_set(expected_generation_id:)
            locked do
              source_set_reject!('An expected generation identity is required') unless checksum?(value: expected_generation_id)
              previous = selection
              state = current_source_set(pointer: previous)
              if previous && previous[:rolled_back_from] == expected_generation_id
                return source_set_evidence(pointer: previous, state: state, status: :already_rolled_back)
              end

              source_set_reject!('The selected generation changed') unless previous && previous[:generation_id] == expected_generation_id

              manifest = source_set_manifest(pointer: previous)
              parent_ref = manifest.dig(:source_set, :transition, :parent_reference)
              parent = parent_ref && source_set_archive(reference: parent_ref, current: false)
              target = parent ? parent[:state] : source_set_baseline
              if managed_generation?(manifest: manifest) && !current_managed_parent?(state: target)
                source_set_reject!('The original parent is not currently eligible')
              end
              pointer = publish(pointer: source_set_rollback_pointer(previous: previous, parent: parent, state: target))
              target = source_set_engine.with_reference(state: target, reference: source_set_reference(pointer: pointer)) if pointer[:generation_id]
              source_set_evidence(pointer: pointer, state: target, status: :rolled_back)
            end
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected, Legion::JSON::ParseError, KeyError, IOError, SystemCallError,
                 SecurityError => e
            source_set_reject!(e.message)
          end

          def source_set_rollback_pointer(previous:, parent:, state:)
            selected = parent ? parent[:selection] : {}
            { schema_version: 2, generation_id: selected[:generation_id],
              verification_id: parent ? parent[:manifest][:verification_id] : previous[:verification_id],
              manifest_sha256: selected[:manifest_sha256], rollback_target: parent && parent[:manifest][:rollback_target],
              feature_set: @policy[:feature_set], source_set_sha256: state[:source_set_sha256],
              rolled_back_from: previous[:generation_id], rolled_back_reference: source_set_reference(pointer: previous) }
          end

          def current_source_set(pointer:)
            source_set_reject!('The retained source selection is missing') if @retained_parent && !pointer
            state = pointer && pointer[:generation_id] ? source_set_state(pointer: pointer, seen: []) : source_set_baseline
            return state unless pointer

            if pointer[:schema_version] == 2
              archive = read!(path: File.join(@directory, "selection-#{pointer[:selection_id]}.json"))
              unless json_load(archive) == pointer && pointer[:feature_set] == state[:feature_set] && pointer[:source_set_sha256] == state[:source_set_sha256]
                source_set_reject!('Invalid selected source vector')
              end
              source_set_reject!('Missing rollback ancestry') if (!pointer[:generation_id] || pointer[:rolled_back_from]) && !pointer[:rolled_back_reference]
            end
            assert_episode_selection!(pointer: pointer, state: state)
            if pointer[:rolled_back_reference]
              child = verify_source_rollback!(pointer: pointer, state: state, seen: [])
              yield child if block_given?
            end
            state
          end

          def source_set_archive(reference:, current:, seen: [])
            reference = normalize_source_reference(reference: reference)
            pointer = json_load(read!(path: File.join(@directory, "selection-#{reference[:selection_id]}.json")))
            validate_source_selection!(pointer: pointer)
            source_set_reject!('The selected parent changed') unless source_set_reference(pointer: pointer) == reference && (!current || selection == pointer)

            state = source_set_state(pointer: pointer, seen: seen)
            verify_source_rollback!(pointer: pointer, state: state, seen: seen) if pointer[:rolled_back_reference]
            assert_episode_selection!(pointer: pointer, state: state) if current
            { reference: reference, selection: pointer, manifest: source_set_manifest(pointer: pointer), state: state }
          end

          def assert_episode_selection!(pointer:, state:)
            return unless @retained_parent

            parent = @retained_parent[:snapshot]
            return if state[:reference] == parent[:reference] && state[:source_set_sha256] == parent[:source_set_sha256]

            selected = if pointer[:rolled_back_reference]
                         source_set_archive(reference: pointer[:rolled_back_reference], current: false)[:manifest]
                       elsif pointer[:generation_id]
                         source_set_manifest(pointer: pointer)
                       end
            context = selected&.[](:verification_context)
            unless context.is_a?(Hash) && context[:root] == @verification_root &&
                   context.dig(:growth, :local_adoption, :retained_parent) == @policy[:retained_parent]
              source_set_reject!('The active source belongs to another episode')
            end
          end

          def source_set_state(pointer:, seen:)
            reference = source_set_reference(pointer: pointer)
            identity = reference[:selection_id]
            source_set_reject!('Invalid source generation ancestry') if seen.include?(identity)

            manifest = source_set_manifest(pointer: pointer)
            state = if manifest[:schema_version] == 2
                      parent_ref = manifest.dig(:source_set, :transition, :parent_reference)
                      base = parent_ref ? source_set_archive(reference: parent_ref, current: false, seen: seen + [identity])[:state] : source_set_baseline
                      unless manifest[:parent_generation_id] == parent_ref&.fetch(:generation_id) &&
                             manifest[:rollback_target] == manifest[:parent_generation_id] &&
                             manifest.dig(:source_set, :transition, :verification_id) == manifest[:verification_id]
                        source_set_reject!('Invalid generation parent binding')
                      end
                      source_archive_engine(manifest: manifest[:source_set]).verify(
                        manifest: manifest[:source_set], sources: read_source_tree(id: manifest[:generation_id]), base: base
                      )
                    else
                      legacy_source_set(manifest: manifest)
                    end
            if pointer[:schema_version] == 2 &&
               (pointer[:feature_set] != @policy[:feature_set] || pointer[:source_set_sha256] != state[:source_set_sha256])
              source_set_reject!('Invalid selected source vector')
            end
            source_set_engine.with_reference(state: state, reference: reference)
          end

          def legacy_source_set(manifest:)
            source_set_reject!('Legacy generation requires the original feature set') unless @policy[:feature_set] == 'mind_growth_context_v1'

            base = source_set_baseline
            draft = source_set_engine.compose(base: base, verification_id: manifest[:verification_id])
            candidate = draft[:sources].fetch(Legion::Extensions::MindGrowth::Helpers::LocalAdoption::TARGET)
            provenance = draft[:manifest][:authorities].fetch(Legion::Extensions::MindGrowth::Helpers::LocalAdoption::TARGET).fetch(:provenance)
            readonly = manifest.fetch(:readonly_digests, {})
            unless manifest[:path] == Legion::Extensions::MindGrowth::Helpers::LocalAdoption::TARGET &&
                   manifest[:parent_generation_id].nil? && manifest[:rollback_target].nil? &&
                   manifest[:source_sha256] == base[:source_digests][Legion::Extensions::MindGrowth::Helpers::LocalAdoption::TARGET] &&
                   manifest[:candidate_sha256] == Digest::SHA256.hexdigest(candidate) &&
                   manifest[:provenance] == provenance && read!(path: source_path(id: manifest[:generation_id])) == candidate &&
                   readonly.is_a?(Hash) && readonly.transform_keys(&:to_s) ==
                                           { Legion::Extensions::MindGrowth::Helpers::LocalAdoption::FEEDBACK_TARGET => base[:source_digests][Legion::Extensions::MindGrowth::Helpers::LocalAdoption::FEEDBACK_TARGET] }
              source_set_reject!('Invalid legacy source generation')
            end
            source_set_engine.verify(manifest: draft[:manifest], sources: draft[:sources], base: base)
          end

          def verify_source_rollback!(pointer:, state:, seen:)
            child = source_set_archive(reference: pointer[:rolled_back_reference], current: false, seen: seen + [pointer[:selection_id]])
            manifest = child[:manifest]
            parent = manifest.dig(:source_set, :transition, :parent_reference)
            parent_sha = if manifest[:schema_version] == 2
                           manifest.dig(:source_set, :transition,
                                        :parent_source_set_sha256)
                         else
                           source_set_baseline[:source_set_sha256]
                         end
            unless pointer[:rolled_back_from] == child[:reference][:generation_id] && manifest[:rollback_target] == pointer[:generation_id] &&
                   parent&.fetch(:generation_id) == pointer[:generation_id] && parent_sha == state[:source_set_sha256]
              source_set_reject!('Invalid rollback ancestry')
            end
            child
          end

          def read_source_manifest(pointer:)
            validate_source_selection!(pointer: pointer)
            id = pointer[:generation_id]
            source_set_reject!('A selected generation is required') unless checksum?(value: id)
            bytes = read!(path: manifest_path(id: id))
            row = json_load(bytes)
            source_set_reject!('Invalid generation manifest shape') unless row.is_a?(Hash) && (!row.key?(:schema_version) || row[:schema_version] == 2)
            unsigned = row.except(:generation_id)
            identity = if row[:schema_version] == 2
                         Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: unsigned)
                       else
                         digest(value: unsigned)
                       end
            unless row[:generation_id] == id && identity == id && Digest::SHA256.hexdigest(bytes) == pointer[:manifest_sha256] &&
                   row[:worker_id] == @policy[:worker_id] && row[:verification_id] == pointer[:verification_id]
              source_set_reject!('Invalid immutable generation manifest')
            end
            row
          end

          def source_set_manifest(pointer:)
            row = read_source_manifest(pointer: pointer)
            source_set_authority.register_ancestor(context: row[:parent_episode_context]) if row.key?(:parent_episode_context)
            source_set_authority.register(verification_id: row[:verification_id], context: row[:verification_context]) if row.key?(:verification_context)
            earned = source_set_authority.verified(verification_id: pointer[:verification_id])
            source_set_reject!('Invalid immutable generation manifest') unless earned.is_a?(Hash) && row[:candidate_id] == earned.dig(:binding, :candidate_id)
            if row[:schema_version] != 2 && row[:scope_sha256] != earned.dig(:binding, :request, :scope_sha256)
              source_set_reject!('Invalid legacy producer scope')
            end
            row
          end

          def source_set_baseline
            sources = source_set_baseline_paths.transform_values { |path| read!(path: path) }
            source_set_engine.baseline(sources: sources)
          end

          def source_set_baseline_paths
            root = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.source_root(feature_set: @policy[:feature_set], fallback: Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::PROJECT_ROOT)
            source_set_features.to_h { |_, feature| [feature[:path], File.join(root, feature[:path])] }
          end

          def source_set_features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: @policy[:feature_set])

          def normalize_source_reference(reference:)
            value = json_load(json_dump(reference))
            unless value.is_a?(Hash) && value.keys.sort == %i[generation_id manifest_sha256 selection_id worker_id] &&
                   value[:worker_id] == @policy[:worker_id] && value.except(:worker_id).values.all? { |item| checksum?(value: item) }
              source_set_reject!('Invalid selected generation reference')
            end
            value
          end

          def source_set_reference(pointer:)
            normalize_source_reference(reference: pointer.slice(:generation_id, :selection_id, :manifest_sha256).merge(worker_id: @policy[:worker_id]))
          end

          def validate_source_selection!(pointer:)
            unless pointer.is_a?(Hash) && pointer[:selection_id] == selection_digest(value: pointer.except(:selection_id)) &&
                   (!pointer.key?(:schema_version) || pointer[:schema_version] == 2) &&
                   checksum?(value: pointer[:verification_id]) && (pointer[:generation_id].nil? || checksum?(value: pointer[:generation_id]))
              source_set_reject!('Invalid immutable selection')
            end
          end

          def selection_digest(value:)
            value[:schema_version] == 2 ? Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: value) : digest(value: value)
          end

          def canonical_source_json(value:) = json_dump(Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical(value))
          def source_set_reject!(message) = raise(Legion::Extensions::MindGrowth::Helpers::LocalAdoption::Rejected, message)

          def stage_source_tree(id:, sources:)
            paths = source_set_features.values.map { |feature| feature[:path] }
            unless checksum?(value: id) && sources.is_a?(Hash) && sources.keys.sort == paths.sort && sources.values.all?(String)
              source_set_reject!('Unregistered generation source')
            end
            target = source_tree_path(id: id)
            if File.exist?(target) || File.symlink?(target)
              source_set_reject!('Immutable generation sources changed') unless read_source_tree(id: id) == sources
              return
            end
            temporary = File.join(@directory, "generation-#{id}-#{SecureRandom.hex(12)}.tmp")
            Dir.mkdir(temporary, 0o700)
            sources.each do |path, bytes|
              destination = File.join(temporary, path)
              FileUtils.mkdir_p(File.dirname(destination), mode: 0o700)
              write_once(path: destination, bytes: bytes)
            end
            directories = [temporary, *Dir.glob(File.join(temporary, '**', '*')).select { |path| File.directory?(path) }]
            directories.reverse_each { |path| File.open(path, File::RDONLY, &:fsync) }
            File.rename(temporary, target)
            File.open(@directory, File::RDONLY, &:fsync)
            source_set_reject!('Staged generation sources changed') unless read_source_tree(id: id) == sources
          end

          def read_source_tree(id:)
            source_set_reject!('Invalid generation identity') unless checksum?(value: id)
            tree = source_tree_path(id: id)
            paths = source_set_features.values.map { |feature| feature[:path] }
            expected = paths.flat_map { |path| path.split('/').each_index.map { |index| path.split('/').take(index + 1).join('/') } }.uniq.sort
            unless File.directory?(tree) && File.realpath(tree) == tree && private_source_entry?(path: tree)
              source_set_reject!('Invalid generation source tree')
            end
            entries = Dir.glob(File.join(tree, '**', '*'), File::FNM_DOTMATCH).reject { |path| SOURCE_DOT_ENTRIES.include?(File.basename(path)) }
            source_set_reject!('Unexpected generation source entry') unless valid_source_tree_entries?(entries: entries, tree: tree, expected: expected)
            paths.to_h { |path| [path, read!(path: File.join(tree, path))] }
          end

          def private_source_entry?(path:)
            entry = File.stat(path)
            entry.uid == ::Process.uid && entry.mode.nobits?(0o077) &&
              (entry.directory? || (entry.file? && entry.nlink == 1 && entry.mode.nobits?(0o222)))
          end

          def valid_source_tree_entries?(entries:, tree:, expected:)
            entries.map { |path| path.delete_prefix("#{tree}/") }.sort == expected &&
              entries.all? { |path| !File.symlink?(path) && File.realpath(path) == path && private_source_entry?(path: path) }
          end

          def load_source_set
            pointer = selection
            state = current_source_set(pointer: pointer)
            context_path = source_set_context_path
            unless pointer && pointer[:generation_id]
              baseline_paths = source_set_baseline_paths
              result = source_set_evidence(pointer: pointer, state: state, status: :baseline).merge(
                loaded: false, loaded_path: baseline_paths.fetch(context_path),
                loaded_sha256: state[:source_digests][context_path], pid: ::Process.pid
              )
              return load_original_parent_descriptor(result: result, pointer: pointer, state: state)
            end

            load_source_generation(pointer: pointer, state: state, selected_pointer: pointer)
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            source_set_reject!(e.message)
          end

          def source_set_unbound!
            source_set_features.each_value do |feature|
              owner = feature[:owner].split('::').reject(&:empty?).reduce(Object) do |namespace, name|
                break unless namespace.is_a?(Module) && namespace.const_defined?(name, false)

                namespace.const_get(name, false)
              end
              raise SecurityError, 'Growth source is already bound' if owner
            end
          end

          def load_source_generation(pointer:, state:, selected_pointer:)
            manifest = source_set_manifest(pointer: pointer)
            return load_managed_descriptor(pointer: pointer, state: state, selected_pointer: selected_pointer) if managed_generation?(manifest: manifest)

            source_set_unbound!
            paths = source_set_load_paths(manifest: manifest)
            source_set_reject!('The selected generation changed before binding') unless selection == selected_pointer
            require_source_set(paths: paths, manifest: manifest)
            observed = source_set_features.to_h do |_, feature|
              owner = feature[:owner].split('::').reject(&:empty?).inject(Object) { |namespace, name| namespace.const_get(name, false) }
              [feature[:path], loaded_source(owner: owner, function: feature[:method].to_sym, expected_path: paths.fetch(feature[:path]),
                                             expected_sha256: state[:source_digests].fetch(feature[:path]))]
            end
            source_set_reject!('The selected generation changed while binding') unless selection == selected_pointer
            context_path = source_set_context_path
            source_set_evidence(pointer: pointer, state: state, status: :loaded).merge(
              loaded: true, loaded_path: paths.fetch(context_path),
              loaded_sha256: state[:source_digests].fetch(context_path),
              loaded_sources: observed, pid: ::Process.pid
            )
          end

          def load_comparison_baseline(pointer:)
            source_set_unbound!
            paths = source_set_baseline_paths
            state = source_set_baseline
            source_set_reject!('The selected generation changed before G0 baseline binding') unless selection == pointer
            source_set_features.each_value { |feature| require paths.fetch(feature[:path]) }
            observed = source_set_features.to_h do |_, feature|
              [feature[:path], cold_observed_role(feature: feature, expected_path: paths.fetch(feature[:path]))]
            end
            source_set_reject!('The selected generation changed while G0 baseline binding') unless selection == pointer
            context_path = source_set_context_path
            {
              success: true, status: :baseline, loaded: false, pid: ::Process.pid,
              worker_id: @policy[:worker_id], generation_id: nil,
              worker_store_path: @root, selection_path: selection_path, selection_id: nil,
              feature_set: state[:feature_set], source_set_sha256: state[:source_set_sha256],
              source_digests: state[:source_digests], authorities: state[:authorities],
              reference: nil, verification_id: nil,
              loaded_path: paths.fetch(context_path), loaded_sha256: observed.fetch(context_path)[:sha256],
              loaded_sources: observed
            }
          end

          def require_source_set(paths:, manifest:)
            context_path = source_set_context_path
            return require paths.fetch(context_path) unless manifest[:schema_version] == 2

            # Only the registered, already authenticated canonical features are
            # present under this root. Ordinary Ruby require owns its cache.
            root = File.join(source_tree_path(id: manifest[:generation_id]), 'lib')
            $LOAD_PATH.unshift(root) unless $LOAD_PATH.include?(root)
            source_set_features.each_value do |feature|
              require feature[:path].delete_prefix('lib/').delete_suffix('.rb')
            end
          end

          def source_set_load_paths(manifest:)
            unless manifest[:schema_version] == 2
              return { Legion::Extensions::MindGrowth::Helpers::LocalAdoption::TARGET => source_path(id: manifest[:generation_id]), Legion::Extensions::MindGrowth::Helpers::LocalAdoption::FEEDBACK_TARGET => feedback_path }
            end

            source_set_features.to_h { |_, feature| [feature[:path], File.join(source_tree_path(id: manifest[:generation_id]), feature[:path])] }
          end

          def source_set_context_path
            source_set_features.fetch('context')[:path]
          end

          def source_tree_path(id:) = File.join(@directory, "generation-#{id}")

          def source_set_evidence(pointer:, state:, status:)
            selected = pointer || {}
            manifest = selected[:generation_id] ? source_set_manifest(pointer: selected) : {}
            descriptor = state[:authorities].values.find { |value| value[:verification_id] == selected[:verification_id] } || {}
            provenance = descriptor.fetch(:provenance, {})
            producer = source_set_producer_identity(pointer: selected)
            { success: true, status: status, worker_id: @policy[:worker_id], generation_id: selected[:generation_id],
              worker_store_path: @root, selection_path: selection_path, selection_id: selected[:selection_id],
              parent_generation_id: manifest[:parent_generation_id], rollback_target: selected[:rollback_target], rolled_back_from: selected[:rolled_back_from],
              transition_role: manifest.dig(:source_set, :transition, :feature),
              verification_id: selected[:verification_id], candidate_id: manifest[:candidate_id],
              selected_manifest_path: selected[:generation_id] && manifest_path(id: selected[:generation_id]),
              selected_manifest_sha256: selected[:manifest_sha256],
              feature_set: state[:feature_set], source_set_sha256: state[:source_set_sha256], source_digests: state[:source_digests],
              authorities: state[:authorities], reference: state[:reference], classification: provenance[:classification],
              producer_request_sha256: producer[:producer_request_sha256], producer_run_id: producer[:producer_run_id],
              producer_generation_id: provenance[:generation_id], producer_parent: provenance[:parent], producer_artifact_sha256: provenance[:artifact_sha256] }
          end

          def source_set_producer_identity(pointer:)
            return {} unless pointer[:generation_id]

            record = source_set_authority.verified(verification_id: pointer[:verification_id])
            if record && record[:record_kind] == 'managed_qualification'
              return { producer_request_sha256: record[:binding][:request_digest], producer_run_id: nil }
            end

            request = record&.dig(:binding, :request)
            source_set_reject!('The native producer request is unavailable') unless request.is_a?(Hash)

            { producer_request_sha256: Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: request), producer_run_id: request[:run_id] }
          end
        end
      end
    end
  end
end
