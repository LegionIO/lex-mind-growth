# frozen_string_literal: true

require 'digest/sha2'
require 'open3'
require 'prism'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/contract/author'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          # Extended only by compiled template builders. DEFINITION belongs to
          # that builder, not the observed weakness, a package, or runtime settings.
          # Materialization makes no claim that the parent failed: the independent
          # native preparation gate must establish that before enrollment.
          module PinnedMaterials
            include Legion::JSON::Helper

            def materialize(weakness:, source_root:, route:, limits:, trial_id:, retained_parent: nil, **)
              definition = const_get(:DEFINITION, false)
              return { reason: :unsupported_observation } unless matching_operation?(weakness: weakness, definition: definition)
              raise ArgumentError, 'trial_id must be a non-empty String' unless trial_id.is_a?(String) && !trial_id.empty?

              root = File.realpath(source_root)
              revision = checkout_revision(root: root)
              return { reason: :stale_observation } unless revision && revision == weakness.fetch(:revision)

              parents = role_sources(root: root, definition: definition)
              return { reason: :unsupported_source } unless parents

              if retained_parent
                parents = retained_sources(descriptor: retained_parent, definition: definition)
                return { reason: :retained_parent_unavailable } unless parents
              end
              return { reason: :stale_observation } unless sha(bytes: parents.fetch(:context)) == weakness.fetch(:source_sha256)

              grounding = grounding_sources(root: root, definition: definition)
              return { reason: :unsupported_requirements } unless grounding

              material = assemble(definition: definition, weakness: weakness, parents: parents, grounding: grounding,
                                  revision: revision, route: route, limits: limits, trial_id: trial_id)
              material[:manifest][:retained_parent] = retained_parent if retained_parent
              material
            end

            private

            def retained_sources(descriptor:, definition:)
              require 'legion/extensions/mind_growth/helpers/retained_repair_use'
              retained = Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.authenticate_parent(
                descriptor: descriptor, feature_set: definition.fetch(:feature_set)
              )
              return unless retained

              %i[context feedback].to_h do |role|
                path = definition.fetch(:features).fetch(role.to_s).fetch(:path)
                [role, retained.fetch(:snapshot).fetch(:sources).fetch(path)]
              end
            end

            def matching_operation?(weakness:, definition:)
              return false unless weakness.is_a?(Hash)

              feature = definition.fetch(:features).fetch('context')
              weakness.values_at(:runner_class, :function, :repository) ==
                [feature.fetch(:owner), feature.fetch(:method), definition.fetch(:repository)] &&
                weakness[:revision].is_a?(String) && weakness[:source_sha256].is_a?(String)
            end

            def checkout_revision(root:)
              output, error, status = Open3.capture3('git', '-C', root, 'rev-parse', '--verify', 'HEAD')
              raise IOError, "cannot identify template source revision: #{error}" unless status.success?

              revision = output.strip
              revision if revision.match?(/\A[0-9a-f]{40,64}\z/)
            end

            def role_sources(root:, definition:)
              parents = %i[context feedback].to_h do |role|
                feature = definition.fetch(:features).fetch(role.to_s)
                bytes = pinned_source(root: root, pin: { path: feature.fetch(:path), sha256: definition.fetch(:roles).fetch(role).fetch(:source_sha256) })
                [role, bytes]
              end
              parents unless parents.values.any?(nil)
            end

            def grounding_sources(root:, definition:)
              pins = definition.fetch(:grounding)
              raise ArgumentError, 'template requires independent grounding' unless pins.is_a?(Array) && pins.any?

              sources = pins.to_h { |pin| [pin.fetch(:path), pinned_source(root: root, pin: pin)] }
              sources unless sources.values.any?(nil)
            end

            def pinned_source(root:, pin:)
              relative = pin.fetch(:path)
              raise ArgumentError, 'unsafe template source path' unless relative_path?(path: relative)

              path = File.join(root, relative)
              return unless File.file?(path) && File.realpath(path) == path

              bytes = File.binread(path)
              bytes if sha(bytes: bytes) == pin.fetch(:sha256)
            end

            def assemble(definition:, weakness:, parents:, grounding:, revision:, route:, limits:, trial_id:)
              files = {}
              manifest = copy(value: definition.fetch(:manifest))
              manifest.merge!(schema_version: 2, trial_id: trial_id, feature_set: definition.fetch(:feature_set),
                              route: copy(value: route), route_policy: 'enrollment_pinned_v1', limits: copy(value: limits))
              feature = definition.fetch(:features).fetch('context')
              identity = Legion::Extensions::MindGrowth::Contract::Author.weakness_id(
                owner: feature.fetch(:owner), method: feature.fetch(:method), repository: definition.fetch(:repository)
              )
              manifest[:weakness] = feature.slice(:owner, :method, :path).merge(
                id: identity, label: "#{feature.fetch(:owner)}##{feature.fetch(:method)}", base_revision: revision,
                objective: definition.fetch(:roles).fetch(:context).fetch(:objective),
                evidence: { kind: 'observed_operation', observed: copy(value: weakness) }
              )
              manifest[:proposer_policy] = { may_author: false, may_alter: false, may_select: false }
              parent_sha256 = sha(bytes: parents.fetch(:context))
              manifest[:parent_provenance] = { checkout_revision: revision, original_a_sha256: parent_sha256,
                                               frozen_a_sha256: parent_sha256, preparation_assistance: definition.fetch(:assistance) }
              manifest[:input_comparison] = copy(value: definition.fetch(:input_comparison)).merge(
                parent_revision: revision,
                source_files:    %i[context feedback].map do |role|
                  { path: definition.fetch(:features).fetch(role.to_s).fetch(:path), sha256: sha(bytes: parents.fetch(role)) }
                end
              )
              expected = %i[context feedback].to_h do |role|
                section, partition = role_materials(role: role, definition: definition, parent: parents.fetch(role), revision: revision, files: files)
                manifest[role] = section
                [role, partition]
              end
              manifest[:context][:verification_dependencies_file] = feedback_dependency(definition: definition, parents: parents, files: files)
              transfer_materials(definition: definition, manifest: manifest, files: files)
              manifest[:preparation] = preparation_materials(definition: definition, grounding: grounding, expected: expected, files: files)
              confirmation = confirmation_materials(definition: definition, files: files, existing_case_ids: manifest[:case_identities])
              manifest[:confirmation_cases] = confirmation if confirmation
              { manifest: manifest, files: files }
            end

            def transfer_materials(definition:, manifest:, files:)
              manifest[:cases] = case_materials(definition: definition, files: files)
              manifest[:case_identities] = manifest[:cases].map { |entry| entry.fetch(:case_id) }
              if const_defined?(:TRANSFER_CASES, false)
                document = const_get(:TRANSFER_CASES, false).case_manifest(rows: manifest[:cases])
                manifest[:transfer_manifest_file] = store_json(files: files, path: 'transfer/case_manifest.json', value: document)
              end
              return unless definition[:retention_rule]

              rule = store_json(files: files, path: 'retention_rule.json', value: definition[:retention_rule])
              manifest[:retention] = manifest.fetch(:retention, {}).merge(rule_file: rule)
            end

            def feedback_dependency(definition:, parents:, files:)
              feedback = definition.fetch(:features).fetch('feedback')
              dependency = { schema_version:   1,
                             readonly_sources: [{ path: feedback.fetch(:path), sha256: sha(bytes: parents.fetch(:feedback)),
                                                  source: parents.fetch(:feedback) }] }
              store_json(files: files, path: 'a/verification_dependencies.json', value: dependency)
            end

            def role_materials(role:, definition:, parent:, revision:, files:)
              recipe = definition.fetch(:roles).fetch(role)
              feature = definition.fetch(:features).fetch(role.to_s)
              prefix = role == :context ? 'a' : 'b'
              selector = selected_statement(parent: parent, feature: feature, original: recipe.fetch(:original))
              scope = role_scope(role: role, definition: definition, feature: feature, recipe: recipe, parent: parent,
                                 revision: revision, selector: selector)
              controls = role_controls(selector: selector, recipe: recipe)
              checks = role_checks(recipe: recipe, spec_sha256: sha(bytes: recipe.fetch(:spec)))
              partition = role_partition(recipe: recipe, checks: checks)
              if recipe.fetch(:checks).any? { |row| row.key?(:obligation) }
                scope[:public_obligations] = checks.zip(recipe[:checks]).to_h do |check, row|
                  obligation = row.fetch(:obligation)
                  raise ArgumentError, 'invalid public obligation' unless obligation.is_a?(String) && !obligation.strip.empty?

                  [check.fetch(:opaque_example_id), obligation]
                end
              end
              section = role_section(prefix: prefix, parent: parent, scope: scope, controls: controls, recipe: recipe, files: files)
              role_mappings(prefix: prefix, section: section, checks: checks, revision: revision, parent: parent, recipe: recipe, files: files)
              [section, partition]
            end

            def role_scope(role:, definition:, feature:, recipe:, parent:, revision:, selector:)
              scope = { source: 'operator', repository: definition.fetch(:repository), base_revision: revision,
                        objective: recipe.fetch(:objective), target: feature.slice(:owner, :method, :path).merge(line: selector.fetch(:line)),
                        files: [{ path: feature.fetch(:path), sha256: sha(bytes: parent) }],
                        allowed_statement_lines: [selector.fetch(:line)], structural_symbol_keys: recipe.fetch(:structural_symbol_keys) }
              scope[:comparison] = 'static_public_interface' if role == :feedback
              fixture = definition.dig(:causal, :fixture)
              if role == :feedback && (fixture in { code: String, siblings: Array })
                scope[:sibling_evidence] = copy(value: fixture.slice(:code, :siblings))
              end
              scope
            end

            def role_controls(selector:, recipe:)
              %i[known_good wrong].to_h { |kind| [kind, selector.merge(code: recipe.fetch(:controls).fetch(kind))] }
            end

            def role_section(prefix:, parent:, scope:, controls:, recipe:, files:)
              { parent_file:            store(files: files, path: "#{prefix}/parent.rb", bytes: parent),
                scope_file:             store_json(files: files, path: "#{prefix}/scope.json", value: scope),
                controls_file:          store_json(files: files, path: "#{prefix}/controls.json", value: controls),
                spec_file:              store(files: files, path: "#{prefix}/spec.rb", bytes: recipe.fetch(:spec)),
                prelude_file:           store(files: files, path: "#{prefix}/setup.preload.rb", bytes: recipe.fetch(:prelude)),
                checks:                 recipe.fetch(:checks).map { |check| check.fetch(:id) },
                structural_symbol_keys: recipe.fetch(:structural_symbol_keys) }
            end

            def role_checks(recipe:, spec_sha256:)
              recipe.fetch(:checks).each_with_index.map do |check, index|
                native = "./spec/generated_spec.rb[1:#{index + 1}]"
                { check_id: check.fetch(:id), native_rspec_id: native,
                  opaque_example_id: sha(bytes: json_generate([spec_sha256, native])) }
              end
            end

            def role_partition(recipe:, checks:)
              partition = %i[failed retained].to_h do |status|
                [status, checks.each_with_index.filter_map do |check, index|
                  check[:opaque_example_id] if recipe.fetch(:checks)[index].fetch(:parent_status) == status
                end]
              end
              raise ArgumentError, 'template must protect passing checks and reproduce a failure' if partition.values.any?(&:empty?)
              raise ArgumentError, 'duplicate template check IDs' unless checks.map { |c| c[:check_id] }.uniq.size == checks.size
              raise ArgumentError, 'unknown template check status' unless partition.values.sum(&:size) == checks.size

              partition
            end

            def role_mappings(prefix:, section:, checks:, revision:, parent:, recipe:, files:)
              case_manifest = { schema_version: 1, source_revision: revision, source_sha256: sha(bytes: parent),
                                spec_sha256: section[:spec_file][:sha256], setup_sha256: section[:prelude_file][:sha256],
                                required_example_count: checks.size, required_pending: 0, required_suite_errors: 0, checks: checks }
              section[:case_manifest_file] = store_json(files: files, path: "#{prefix}/case_manifest.json", value: case_manifest)
              mapping = case_manifest.except(:checks, :setup_sha256).merge(
                prelude_sha256: section[:prelude_file][:sha256], verifier_sha256: section[:spec_file][:sha256],
                case_manifest_sha256: section[:case_manifest_file][:sha256], required_checks: checks
              )
              section[:mapping_file] = store_json(files: files, path: "#{prefix}/mapping.json", value: mapping)
              recipe.fetch(:additional_files, {}).each do |name, material|
                section[name] = store(files: files, path: "#{prefix}/#{material.fetch(:path)}", bytes: material.fetch(:bytes))
              end
            end

            def selected_statement(parent:, feature:, original:)
              parsed = Prism.parse(parent)
              raise ArgumentError, 'template parent is not valid Ruby' unless parsed.success?

              matches = []
              parsed.value.breadth_first_search do |node|
                if node.is_a?(Prism::DefNode) && node.name.to_s == feature.fetch(:method)
                  node.body&.breadth_first_search do |entry|
                    matches << entry if entry.slice == original
                    false
                  end
                end
                false
              end
              raise ArgumentError, 'template statement does not identify one source location' unless matches.one?

              { line: matches.first.location.start_line, original: original }
            end

            def case_materials(definition:, files:)
              cases = definition.fetch(:cases)
              raise ArgumentError, 'template requires three disjoint transfer cases' unless cases.size == 3 && cases.map do |entry|
                entry.fetch(:case_id)
              end.uniq.size == 3

              cases.map do |entry|
                result = copy(value: entry.fetch(:metadata)).merge(case_id: entry.fetch(:case_id))
                entry.fetch(:files).each do |name, material|
                  result[name] = store(files: files, path: "transfer/#{entry.fetch(:case_id)}/#{material.fetch(:path)}", bytes: material.fetch(:bytes))
                end
                result
              end
            end

            # Optional confirmation panel for future packages. Never invents
            # cases for historical packages that lack them.
            def confirmation_materials(definition:, files:, existing_case_ids:)
              confirmation = definition[:confirmation_cases]
              return unless confirmation.is_a?(Array) && !confirmation.empty?

              ids = confirmation.map { |entry| entry.fetch(:case_id) }
              unless ids.uniq.size == ids.size && !ids.intersect?(existing_case_ids)
                raise ArgumentError,
                      'confirmation cases must be unique and disjoint from transfer cases'
              end

              confirmation.map do |entry|
                result = copy(value: entry.fetch(:metadata)).merge(case_id: entry.fetch(:case_id))
                entry.fetch(:files).each do |name, material|
                  result[name] = store(files: files, path: "confirmation/#{entry.fetch(:case_id)}/#{material.fetch(:path)}", bytes: material.fetch(:bytes))
                end
                result
              end
            end

            def preparation_materials(definition:, grounding:, expected:, files:)
              causal = definition.fetch(:causal)
              { schema_version: 1, template_id: definition.fetch(:id), expected: expected,
                grounding: grounding.map { |path, bytes| store(files: files, path: "grounding/#{path}", bytes: bytes) },
                causal: { probe_file: store(files: files, path: 'causal/probe.rb', bytes: causal.fetch(:probe)),
                          fixture_file: store_json(files: files, path: 'causal/fixture.json', value: causal.fetch(:fixture)),
                          fact_path: copy(value: causal.fetch(:fact_path)), expected_fact: copy(value: causal.fetch(:expected_fact)) } }
            end

            def store_json(files:, path:, value:)
              store(files: files, path: path, bytes: "#{json_generate(value)}\n")
            end

            def store(files:, path:, bytes:)
              raise ArgumentError, 'unsafe or duplicate template material path' unless relative_path?(path: path) && !files.key?(path)
              raise ArgumentError, 'template material must be bytes' unless bytes.is_a?(String)

              files[path] = bytes.dup
              { path: path, sha256: sha(bytes: bytes) }
            end

            def relative_path?(path:)
              path.is_a?(String) && path.match?(%r{\A[\w-]+(?:[./][\w-]+)*\z}) && !path.split('/').intersect?(%w[. ..])
            end

            def copy(value:) = json_load(json_generate(value))
            def sha(bytes:) = Digest::SHA256.hexdigest(bytes)
          end
        end
      end
    end
  end
end
