# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Composition consumes independent verification; it never grants it.
        class ApprovedSourceSet
          include Legion::JSON::Helper
          extend Legion::JSON::Helper

          class Rejected < StandardError; end

          FEATURES = { 'mind_growth_context_v1' => {
            'context'  => { path: 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb', feature: 'context',
                           owner: 'Legion::Extensions::MindGrowth::Helpers::CanaryPractice', method: 'location_input' },
            'feedback' => { path: 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb', feature: 'feedback',
                            owner: 'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback', method: 'feedback_input' }
          }, 'mind_growth_context_v2' => {
            'context'  => { path: 'lib/legion/extensions/mind_growth/runners/governance.rb', feature: 'context',
                            owner: 'Legion::Extensions::MindGrowth::Runners::Governance', method: 'governance_stats' },
            'feedback' => { path: 'lib/legion/extensions/mind_growth/helpers/proposal_store.rb', feature: 'feedback',
                            owner: 'Legion::Extensions::MindGrowth::Helpers::ProposalStore', method: 'stats' }
          }, 'mind_growth_context_v3' => {
            'context'  => { path: 'lib/legion/extensions/mind_growth/helpers/verification_request_input.rb', feature: 'context',
                            owner: 'Legion::Extensions::MindGrowth::Helpers::VerificationRequestInput', method: 'prepare_verification_input' },
            'feedback' => { path: 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb', feature: 'feedback',
                            owner: 'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback', method: 'feedback_input' }
          }, 'factory_context_v1' => {
            'context'  => { path: 'lib/legion/extensions/factory/runners/factory.rb', feature: 'context',
                           owner: 'Legion::Extensions::Factory::Runners::Factory', method: 'run_pipeline' },
            'feedback' => { path: 'lib/legion/extensions/factory/helpers/quality_gate.rb', feature: 'feedback',
                            owner: 'Legion::Extensions::Factory::Helpers::QualityGate', method: 'measure' }
          } }.freeze

          PROJECT_ROOT = File.realpath('../../../../..', __dir__).freeze

          # The target repository is identity material for the scope pin: the
          # canary must pin the repository that owns the feature set's files.
          FEATURE_SET_REPOSITORIES = {
            'mind_growth_context_v1' => 'LegionIO/lex-mind-growth',
            'mind_growth_context_v2' => 'LegionIO/lex-mind-growth',
            'mind_growth_context_v3' => 'LegionIO/lex-mind-growth',
            'factory_context_v1'     => 'LegionIO/lex-factory'
          }.freeze
          STATE_FIELDS = %i[authorities feature_set reference source_digests source_set_sha256 sources].freeze

          def self.features(feature_set:)
            value = FEATURES[feature_set] || template_entry(feature_set: feature_set)&.fetch(:features)
            raise Rejected, 'unknown feature set' unless value

            deep_freeze(value)
          end

          def self.feature_sets
            require 'legion/extensions/mind_growth/contract/template_catalog'
            (FEATURES.keys + Legion::Extensions::MindGrowth::Contract::TemplateCatalog.entries.map { |entry| entry.fetch(:feature_set) }).uniq.freeze
          end

          def self.template_entry(feature_set:)
            require 'legion/extensions/mind_growth/contract/template_catalog'
            matches = Legion::Extensions::MindGrowth::Contract::TemplateCatalog.entries.select { |entry| entry[:feature_set] == feature_set }
            identities = matches.map { |entry| entry.values_at(:repository, :features) }.uniq
            raise Rejected, 'ambiguous template feature set' if identities.size > 1

            matches.first
          end
          private_class_method :template_entry
          def self.canonical_digest(value:) = Digest::SHA256.hexdigest(json_dump(canonical(value)))

          def self.source_root(feature_set:, fallback:, project_root: nil, **)
            name = File.basename(repository(feature_set: feature_set))
            return fallback if name == 'lex-mind-growth' && project_root.nil?

            installed = Gem.loaded_specs[name]
            root = if project_root
                     File.realpath(project_root)
                   elsif installed
                     File.realpath(installed.full_gem_path)
                   else
                     checkout_root(name: name)
                   end
            if project_root
              gemspec = File.join(root, "#{name}.gemspec")
              raise Rejected, 'source project does not match the registered owner' unless File.file?(gemspec) && File.realpath(gemspec) == gemspec
            end
            features(feature_set: feature_set).each_value do |feature|
              path = File.join(root, feature.fetch(:path))
              raise Rejected, "unresolvable source root for #{feature_set}: #{path}" unless File.file?(path) && File.realpath(path) == path
            end
            root
          rescue SystemCallError => e
            raise Rejected, "unresolvable source root for #{feature_set}: #{e.message}"
          end

          # Like the Gemfile, keep staged CI sources isolated from workspace siblings.
          # Installed gems use RubyGems' identity instead of an in-tree gemspec.
          def self.checkout_root(name:)
            companions = File.join(PROJECT_ROOT, '.ci-dependencies')
            root = File.directory?(companions) ? File.join(companions, name) : File.expand_path("../../extensions-code/#{name}", PROJECT_ROOT)
            gemspec = File.join(root, "#{name}.gemspec")
            raise Rejected, "unresolvable source root for #{name}: #{root}" unless File.file?(gemspec) && File.realpath(gemspec) == gemspec

            root
          end
          private_class_method :checkout_root

          def self.repository(feature_set:)
            FEATURE_SET_REPOSITORIES[feature_set] || template_entry(feature_set: feature_set)&.fetch(:repository) ||
              (raise Rejected, 'unknown feature set')
          end

          def self.canonical(value)
            case value
            when Hash
              keys = value.keys.map(&:to_s)
              raise Rejected, 'ambiguous keys' unless keys.uniq.size == keys.size

              value.to_h { |key, item| [key.to_s, canonical(item)] }.sort.to_h
            when Array then value.map { |item| canonical(item) }
            else value
            end
          end

          def self.deep_freeze(value)
            if value.is_a?(Hash)
              value.each do |key, item|
                deep_freeze(key)
                deep_freeze(item)
              end
            end
            value.each { |item| deep_freeze(item) } if value.is_a?(Array)
            value.freeze
          end

          def initialize(feature_set:, source_scopes:, authority:, **)
            @feature_set = feature_set
            @features = self.class.features(feature_set: feature_set)
            @source_scopes = normalized_map(source_scopes)
            @authority = authority
            unless @source_scopes.keys.all? { |key| @features.key?(key) } && @source_scopes.values.all? { |value| checksum?(value) } &&
                   authority.respond_to?(:verified)
              raise Rejected, 'invalid source authority'
            end
          end

          def baseline(sources:, **)
            state(reference: nil, sources: sources, authorities: feature_paths.to_h { |path| [path, { kind: 'baseline' }] })
          end

          def compose(base:, verification_id:, **)
            base = validate_state(base: base)
            record, binding = verified_record(verification_id: verification_id)
            role, feature = changed_feature(binding: binding)
            if record['classification'] == 'managed_assessment'
              verify_managed_parent!(base: base, record: record, binding: binding)
            else
              verify_parent!(base: base, binding: binding, feature: feature)
              verify_scope!(binding: binding, role: role)
            end
            candidate = candidate_source(record: record, binding: binding, path: feature[:path])
            authorities = base[:authorities].merge(feature[:path] => verified_authority(record: record, verification_id: verification_id))
            next_state = state(reference: nil, sources: base[:sources].merge(feature[:path] => candidate), authorities: authorities)
            manifest = next_state.slice(:feature_set, :source_digests, :authorities, :source_set_sha256).merge(
              schema_version: 1, transition: { feature: role, verification_id: verification_id,
                                               parent_reference: base[:reference], parent_source_set_sha256: base[:source_set_sha256] }
            )
            if record['classification'] == 'managed_assessment'
              manifest[:schema_version] = 2
              manifest[:execution_descriptor] = record.fetch('source_material').fetch('implementation')
              original_parent = record.fetch('source_material')['original_parent']
              manifest[:original_parent] = original_parent if original_parent
              manifest[:original_request] = binding.slice('project_ref', 'request_ref', 'request_revision', 'request_digest', 'scope_ref', 'origin', 'custody')
            end
            self.class.deep_freeze({ manifest: manifest, sources: next_state[:sources] })
          rescue KeyError, TypeError, ArgumentError => e
            raise Rejected, e.message
          end

          def verify(manifest:, sources:, base:, **)
            declared = normalized_map(manifest)
            transition = declared.fetch('transition')
            draft = compose(base: base, verification_id: transition.fetch('verification_id'))
            expected = declared.key?('original_parent') ? draft[:manifest] : draft[:manifest].except(:original_parent)
            unless self.class.canonical(manifest) == self.class.canonical(expected) && normalized_map(sources) == draft[:sources]
              raise Rejected, 'manifest mismatch'
            end

            state(reference: nil, sources: draft[:sources], authorities: draft[:manifest][:authorities])
          rescue KeyError, TypeError, ArgumentError => e
            raise Rejected, e.message
          end

          def with_reference(state:, reference:, **)
            valid = validate_state(base: state)
            self.class.deep_freeze(valid.merge(reference: reference_value(reference)))
          end

          private

          def state(reference:, sources:, authorities:)
            values = normalized_map(sources)
            raise Rejected, 'incomplete source set' unless values.keys.sort == feature_paths.sort
            raise Rejected, 'invalid source bytes' unless values.values.all? { |value| value.is_a?(String) && !value.empty? }

            values = values.transform_values(&:dup)
            descriptors = normalized_map(authorities)
            raise Rejected, 'incomplete source authority' unless descriptors.keys.sort == feature_paths.sort

            descriptors = descriptors.to_h { |path, value| [path, authority_value(value)] }
            result = { reference: reference, feature_set: @feature_set, sources: values,
                       source_digests: values.transform_values { |value| sha(value) }, authorities: descriptors }
            result[:source_set_sha256] = self.class.canonical_digest(value: result.slice(:feature_set, :source_digests, :authorities))
            self.class.deep_freeze(result)
          end

          def validate_state(base:)
            raise Rejected, 'invalid base state' unless base.is_a?(Hash) && base.keys.sort == STATE_FIELDS
            raise Rejected, 'wrong feature set' unless base[:feature_set] == @feature_set

            rebuilt = state(reference: base[:reference] && reference_value(base[:reference]), sources: base[:sources], authorities: base[:authorities])
            unless rebuilt[:source_digests] == normalized_map(base[:source_digests]) && rebuilt[:source_set_sha256] == base[:source_set_sha256]
              raise Rejected, 'base source identity mismatch'
            end

            validate_inherited_authorities(base: rebuilt)
            rebuilt
          rescue KeyError, TypeError, ArgumentError => e
            raise Rejected, e.message
          end

          def validate_inherited_authorities(base:)
            base[:authorities].each do |path, descriptor|
              next if descriptor[:kind] == 'baseline'

              record, binding = verified_record(verification_id: descriptor[:verification_id])
              _, feature = changed_feature(binding: binding)
              raise Rejected, 'inherited target mismatch' unless feature[:path] == path

              actual = candidate_source(record: record, binding: binding, path: path)
              expected = verified_authority(record: record, verification_id: descriptor[:verification_id])
              raise Rejected, 'inherited authority mismatch' unless expected == descriptor && actual == base[:sources][path]
            end
          end

          def verified_record(verification_id:)
            raise Rejected, 'invalid verification identity' unless checksum?(verification_id)

            record = normalized_map(@authority.verified(verification_id: verification_id))
            managed = record['schema_version'] == 2 && record['record_kind'] == 'managed_qualification' && record['classification'] == 'managed_assessment'
            approved = managed ? !record.key?('approved') && !record.key?('approval') : record['approved'] == true
            unless record['verification_id'] == verification_id && record['qualified'] == true && approved &&
                   (managed || %w[generated model_generated_repair].include?(record['classification']))
              raise Rejected, 'unapproved verification'
            end

            [record, normalized_map(record['binding'])]
          end

          def verify_managed_parent!(base:, record:, binding:)
            material = normalized_map(record['source_material'])
            before = normalized_map(material['before'])
            after = normalized_map(material['after'])
            unless before == base[:sources] && after == before.merge(normalized_map(record['candidate_sources'])) && after.keys.sort == feature_paths.sort &&
                   binding.dig('request', 'scope_sha256') == binding['request_digest'] && checksum?(binding['request_digest'])
              raise Rejected, 'managed parent source vector mismatch'
            end
          end

          def changed_feature(binding:)
            request = normalized_map(binding['request'])
            role, feature = @features.find { |_, item| item[:path] == request['path'] }
            raise Rejected, 'unregistered target' unless role

            before = normalized_map(binding['source_digests'])
            after = normalized_map(binding['candidate_digests'])
            unless before.keys == [feature[:path]] && after.keys == before.keys && checksum?(before[feature[:path]]) &&
                   checksum?(after[feature[:path]]) && before != after
              raise Rejected, 'one registered change required'
            end

            [role, feature]
          end

          def verify_parent!(base:, binding:, feature:)
            path = feature[:path]
            before = normalized_map(binding['source_digests'])
            snapshot = normalized_map(binding['source_snapshot'])
            unless before == { path => base[:source_digests][path] } && normalized_map(snapshot['source_digests']) == base[:source_digests] &&
                   snapshot['target_path'] == path && snapshot['raw_target_sha256'] == before[path] &&
                   snapshot['raw_target_bytes'] == base[:sources][path].bytesize
              raise Rejected, 'source vector mismatch'
            end

            selected = binding['selected_baseline']
            if base[:reference]
              expected = base.slice(:reference, :feature_set, :source_set_sha256, :source_digests, :authorities)
              request = normalized_map(binding['request'])
              unless self.class.canonical(selected) == self.class.canonical(expected) &&
                     self.class.canonical(request['selected_baseline']) == self.class.canonical(base[:reference])
                raise Rejected, 'selected parent mismatch'
              end
            elsif selected || base[:authorities].values.any? { |value| value[:kind] == 'verified' }
              raise Rejected, 'parent reference required'
            end
          end

          def verify_scope!(binding:, role:)
            request = normalized_map(binding['request'])
            expected = @source_scopes[role]
            return if checksum?(expected) && request['scope_sha256'] == expected && request['path'] == @features.fetch(role)[:path]

            raise Rejected, 'scope mismatch'
          end

          def candidate_source(record:, binding:, path:)
            sources = normalized_map(record['candidate_sources'])
            digests = normalized_map(binding['candidate_digests'])
            unless sources.keys == [path] && sources[path].is_a?(String) && !sources[path].empty? && digests == { path => sha(sources[path]) }
              raise Rejected, 'candidate digest mismatch'
            end

            sources[path]
          end

          def verified_authority(record:, verification_id:)
            provenance = { classification: record['classification'] }
            if record['classification'] == 'managed_assessment'
              request = normalized_map(record['binding']).slice(
                'project_ref', 'request_ref', 'request_revision', 'request_digest', 'scope_ref', 'origin', 'custody'
              )
              provenance.merge!(request:           request,
                                assessment:        normalized_map(record['assessment']).slice('reference', 'digest'),
                                source_set_digest: record.dig('assessment', 'artifact', 'source_set_digest'))
            end
            if record['classification'] == 'model_generated_repair'
              admission = normalized_map(record.dig('binding', 'admission'))
              parent = normalized_map(admission['parent'])
              unless admission.keys.sort == %w[artifact_sha256 generation_id parent] && parent.keys.sort == %w[id kind] &&
                     %w[evaluation verification].include?(parent['kind']) &&
                     [admission['generation_id'], admission['artifact_sha256'], parent['id']].all? { |value| checksum?(value) }
                raise Rejected, 'invalid generated provenance'
              end

              provenance.merge!(generation_id: admission['generation_id'], artifact_sha256: admission['artifact_sha256'],
                                parent: { kind: parent['kind'], id: parent['id'] })
            end
            scope = normalized_map(record.dig('binding', 'request'))['scope_sha256']
            authority_value({ kind: 'verified', verification_id: verification_id, scope_sha256: scope, provenance: provenance })
          end

          def authority_value(value)
            descriptor = normalized_map(value)
            return { kind: 'baseline' } if descriptor == { 'kind' => 'baseline' }
            unless descriptor.keys.sort == %w[kind provenance scope_sha256 verification_id] && descriptor['kind'] == 'verified' &&
                   checksum?(descriptor['verification_id']) && checksum?(descriptor['scope_sha256']) && descriptor['provenance'].is_a?(Hash)
              raise Rejected, 'invalid authority descriptor'
            end

            json_load(json_dump(descriptor))
          end

          def reference_value(value)
            reference = normalized_map(value)
            worker = reference['worker_id']
            unless reference.keys.sort == %w[generation_id manifest_sha256 selection_id worker_id] &&
                   worker.is_a?(String) && worker.match?(/\A[a-zA-Z0-9][\w.-]{0,127}\z/) &&
                   %w[generation_id selection_id manifest_sha256].all? { |key| checksum?(reference[key]) }
              raise Rejected, 'invalid reference'
            end

            json_load(json_dump(reference))
          end

          def normalized_map(value)
            raise Rejected, 'invalid map' unless value.is_a?(Hash)

            self.class.canonical(value)
          end

          def feature_paths = @features.values.map { |entry| entry[:path] }
          def sha(bytes) = Digest::SHA256.hexdigest(bytes)
          def checksum?(value) = value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)
        end
      end
    end
  end
end
