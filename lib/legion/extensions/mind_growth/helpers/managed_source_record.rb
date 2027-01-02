# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/assessment_input'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Resolve exact original source bytes and the independently assessed
        # implementation. Control observations are never source ancestry.
        module ManagedSourceRecord
          def source_verified(verification_id:, **)
            record = verified(verification_id: verification_id)
            return record unless record && record[:record_kind] == 'managed_qualification'

            materialize_managed_source(record: record)
          rescue Legion::JSON::ParseError, Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_managed_source)
            nil
          end

          def source_verification(verification_id:, **)
            record = verification(verification_id: verification_id)
            return record unless record && record[:record_kind] == 'managed_qualification'

            materialize_managed_source(record: record, recovery: true)
          rescue LoadError, Legion::JSON::ParseError, Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_archived_managed_source)
            nil
          end

          private

          def materialize_managed_source(record:, recovery: false, **)
            identity = record[:binding]
            custody = recovery ? managed_recovery_custody(record: record) : managed_source_custody(identity: identity)
            return unless custody

            request = custody[:original][:request]
            terminal = record[:terminal]
            reference = terminal[:result].slice(:candidate_ref, :candidate_digest)
            producer = managed_candidate_producer(request: request, reference: reference[:candidate_ref])
            return unless producer

            candidate = managed_source_material(custody: custody, operation_id: producer.first.to_s,
                                                reference: reference[:candidate_ref], checksum: reference[:candidate_digest], role: 'candidate')
            return unless candidate && managed_candidate_identity?(candidate: candidate, identity: identity)

            before = managed_original_sources(custody: custody, operation_id: producer.first.to_s, request: request)
            return unless before && candidate[:sources].is_a?(Hash)

            after = candidate[:sources].transform_keys(&:to_s)
            changed = managed_changed_source(before: before, after: after)
            return unless changed

            implementation = managed_implementation_material(custody: custody, assessment: record[:assessment])
            return unless managed_implementation_parent?(implementation: implementation, custody: custody)
            return unless managed_implementation_sources?(implementation: implementation, sources: after, assessment: record[:assessment])

            original_parent = managed_original_parent(custody: custody, assessment: record[:assessment], before: before, implementation: implementation)
            return if original_parent == false

            managed_source_projection(record: record, before: before, after: after, changed: changed,
                                      candidate_digest: reference[:candidate_digest], implementation: implementation, original_parent: original_parent)
          end

          def managed_changed_source(before:, after:, **)
            return unless before.keys.sort == after.keys.sort && after.values.all?(String)

            changed = before.keys.reject { |path| before[path] == after[path] }
            changed.first if changed.one?
          end

          def managed_original_parent(custody:, assessment:, before:, implementation:, **)
            pair = assessment[:artifact][:parent_ref]
            request = custody[:original][:request]
            return unless pair && managed_initial_material?(request: request, pair: pair, role: 'control')

            control = managed_source_material(custody: custody, operation_id: assessment[:operation_id], reference: pair[:reference],
                                              checksum: pair[:digest], role: 'control')
            return false unless control.is_a?(Hash)
            return unless control.key?(:implementation_ref)

            reference = control[:implementation_ref]
            return false unless control[:schema_version] == 1 && managed_reference_pair?(value: reference)
            return false unless managed_initial_material?(request: request, pair: reference, role: 'implementation')

            descriptor = managed_source_material(custody: custody, operation_id: assessment[:operation_id], reference: reference[:reference],
                                                 checksum: reference[:digest], role: 'implementation')
            return false unless managed_original_parent_descriptor?(descriptor: descriptor, before: before, implementation: implementation,
                                                                    scope_ref: custody[:original][:scope_ref])
            return false unless managed_original_parent_inputs?(control: control, request: request)

            { reference: reference[:reference], digest: reference[:digest], control_ref: pair, descriptor: descriptor }
          end

          def managed_initial_material?(request:, pair:, role:, **)
            declarations = request[:materials]
            declarations.is_a?(Array) && declarations.one? do |entry|
              entry.is_a?(Hash) && entry[:role] == role && entry[:reference] == pair[:reference] && entry[:sha256] == pair[:digest]
            end
          end

          def managed_original_parent_descriptor?(descriptor:, before:, implementation:, scope_ref:, **)
            return false unless descriptor.is_a?(Hash) && descriptor[:schema_version] == 1 && descriptor[:scope_ref] == scope_ref
            return false unless descriptor[:runtime].is_a?(Hash) && descriptor[:limits].is_a?(Hash)
            return false unless %i[runtime limits execution_limits].all? { |key| descriptor[key] == implementation[key] }

            manifest = descriptor[:manifest]
            current = implementation[:manifest]
            return false unless managed_original_parent_sources?(manifest: manifest, before: before)
            return false unless %i[entry receiver method calling_convention dependencies].all? { |key| manifest[key] == current[key] }

            require 'legion/extensions/exec/helpers/source_manifest'
            source = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: manifest)
            source.valid?(limits: descriptor[:limits], adapter: descriptor[:runtime][:adapter]) &&
              source.source_set_digest == descriptor[:source_set_digest] &&
              source.implementation_digest(runtime: descriptor[:runtime]) == descriptor[:implementation_digest]
          end

          def managed_original_parent_sources?(manifest:, before:, **)
            return false unless manifest.is_a?(Hash) && manifest[:entries].is_a?(Array) && manifest[:entries].all?(Hash)
            return false unless manifest[:entries].map { |entry| entry[:path] }.sort == before.keys.sort

            manifest[:entries].all? do |entry|
              bytes = before[entry[:path]]
              bytes && entry[:bytes] == bytes && entry[:byte_length] == bytes.bytesize && entry[:sha256] == Digest::SHA256.hexdigest(bytes)
            end
          end

          def managed_original_parent_inputs?(control:, request:, **)
            observations = control[:observations]
            return false unless observations.is_a?(Array) && observations.any?

            observations.all? do |observation|
              observation.is_a?(Hash) && managed_reference_pair?(value: observation[:public_input_ref]) &&
                managed_initial_material?(request: request, pair: observation[:public_input_ref], role: 'public_input') &&
                observation[:execution_ref].is_a?(String) && !observation[:execution_ref].empty?
            end
          end

          def managed_source_custody(identity:, **)
            custody = resolve_project_custody(project_ref: identity[:project_ref], request_ref: identity[:request_ref])
            return unless custody[:success] && identity[:custody] == project_custody_identity(custody: custody)
            return unless identity.except(:custody, :origin).all? { |key, value| custody[:original][key] == value }

            custody
          end

          def managed_candidate_producer(request:, reference:, **)
            return unless request.is_a?(Hash) && request[:operations].is_a?(Hash)

            matches = request[:operations].select do |_id, operation|
              operation[:action] == 'construct' && operation[:outputs].values.any? { |slot| slot[:role] == 'candidate' && slot[:reference] == reference }
            end
            matches.first if matches.one?
          end

          def managed_candidate_identity?(candidate:, identity:, **)
            candidate.is_a?(Hash) && candidate[:schema] == 1 && candidate[:claim] == 'project_candidate' &&
              identity.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref).all? { |key, value| candidate[key] == value }
          end

          def managed_original_sources(custody:, operation_id:, request:, **)
            entries = request.dig(:source_manifest, :entries)
            return unless entries.is_a?(Array) && entries.any?
            return if entries.size > settings[:canary_limits][:max_files]

            rows = entries.map do |entry|
              bytes = managed_source_bytes(custody: custody, operation_id: operation_id, reference: entry[:material_ref], checksum: entry[:sha256],
                                           role: entry[:role])
              next unless bytes && bytes.bytesize == entry[:byte_length]

              [entry[:path], bytes]
            end
            return unless rows.all?

            sources = rows.to_h
            sources if sources.size == entries.size
          end

          def managed_implementation_material(custody:, assessment:, **)
            pair = assessment[:artifact][:implementation_ref]
            managed_source_material(custody: custody, operation_id: assessment[:operation_id], reference: pair[:reference], checksum: pair[:digest],
                                    role: 'implementation')
          end

          def managed_implementation_parent?(implementation:, custody:, **)
            implementation.is_a?(Hash) &&
              implementation[:original_request] == custody[:original].slice(:project_ref, :request_ref, :request_revision, :request_digest) &&
              implementation[:scope_ref] == custody[:original][:scope_ref] &&
              implementation[:parent_source_manifest] == custody[:original].dig(:request, :source_manifest)
          end

          def managed_implementation_sources?(implementation:, sources:, assessment:, **)
            return false unless implementation.is_a?(Hash)

            manifest = implementation[:manifest]
            return false unless manifest.is_a?(Hash) && manifest[:entries].is_a?(Array)
            return false unless implementation[:source_set_digest] == assessment[:artifact][:source_set_digest]
            return false unless implementation[:parent_ref] == assessment[:artifact][:parent_ref]

            sources.all? do |path, bytes|
              matches = manifest[:entries].select { |entry| entry[:path] == path }
              matches.one? && matches.first[:bytes] == bytes && matches.first[:sha256] == Digest::SHA256.hexdigest(bytes)
            end
          end

          def managed_source_material(custody:, operation_id:, reference:, checksum:, role:, **)
            bytes = managed_source_bytes(custody: custody, operation_id: operation_id, reference: reference, checksum: checksum, role: role)
            return unless bytes

            limits = settings[:assessment_limits]
            Legion::Extensions::MindGrowth::Helpers::AssessmentInput.decode(bytes: bytes, max_bytes: limits[:result_bytes], max_depth: limits[:json_depth])
          end

          def managed_source_bytes(custody:, operation_id:, reference:, checksum:, role:, **)
            origin = custody.fetch(:origin, {})
            material = custody[:owner].read_material(scope_ref: custody[:original][:scope_ref], operation_id: operation_id,
                                                     reference: reference, digest: checksum, role: role, task_context: custody[:task_context], **origin)
            return unless material[:success] && material[:material].is_a?(String)

            bytes = material[:material]
            bytes if bytes.bytesize <= settings[:canary_limits][:input_bytes] && Digest::SHA256.hexdigest(bytes) == checksum
          end

          def managed_source_projection(record:, before:, after:, changed:, candidate_digest:, implementation:, original_parent: nil, **)
            before_digests = before.transform_values { |bytes| Digest::SHA256.hexdigest(bytes) }
            after_digests = after.transform_values { |bytes| Digest::SHA256.hexdigest(bytes) }
            binding = record[:binding].merge(
              candidate_id: candidate_digest,
              request: { path: changed, scope_sha256: record[:binding][:request_digest] },
              source_digests: before_digests.slice(changed), candidate_digests: after_digests.slice(changed),
              source_snapshot: { source_digests: before_digests, target_path: changed,
                                 raw_target_sha256: before_digests.fetch(changed), raw_target_bytes: before.fetch(changed).bytesize }
            )
            material = { before: before, after: after, implementation: implementation }
            material[:original_parent] = original_parent if original_parent
            record.merge(binding: binding, candidate_sources: after.slice(changed), source_material: material)
          end
        end
      end
    end
  end
end
