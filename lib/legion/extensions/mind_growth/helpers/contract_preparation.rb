# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'open3'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/demand_assessment'
require 'legion/extensions/mind_growth/helpers/artifact_source'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Only installed, independently authored templates can create controls.
        # Reader evidence selects an operation, never executable code or a path.
        # Negative preparation receipts are durable work, not consumed attempts.
        class ContractPreparation
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::DemandAssessment

          SCHEMA_VERSION = 1
          PACKAGE_DIRECTORY = 'prepared-contracts'
          RECORD_DIRECTORY = 'contract-preparation'
          IDENTIFIER = /\A[0-9a-f]{16}\z/
          RELATIVE_PATH = %r{\A(?:[a-zA-Z0-9_-][a-zA-Z0-9_.-]*/)*[a-zA-Z0-9_-][a-zA-Z0-9_.-]*\z}

          def initialize(root:, gem_root: File.realpath('../../../../..', __dir__),
                         unavailable_feature_sets: [], source_root: nil, **)
            @root = File.realpath(root)
            @gem_root = File.realpath(gem_root)
            @unavailable_feature_sets = unavailable_feature_sets
            raise ArgumentError, 'source_root must be a source project path' unless source_root.nil? || source_root.is_a?(String)

            @project_source_root = source_root && File.realpath(source_root)
            return unless @project_source_root

            projects = Dir.glob(File.join(@project_source_root, '*.gemspec')).select { |path| File.file?(path) && File.realpath(path) == path }
            raise ArgumentError, 'source_root must identify one real source project' unless projects.one?

            @source_project = File.basename(projects.first, '.gemspec')
          end

          def project_source_root(feature_set:, **)
            repository = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.repository(feature_set: feature_set)
            project = @project_source_root if File.basename(repository) == @source_project
            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.source_root(
              feature_set: feature_set, fallback: @gem_root, project_root: project
            )
          end
          private :project_source_root

          def operation_targets(contracts:, **)
            targets = contracts.flat_map do |contract|
              repository = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.repository(feature_set: contract.fetch(:feature_set))
              Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: contract[:feature_set]).values.map do |feature|
                feature.slice(:owner, :method, :path).merge(repository: repository, revision: contract.dig(:weakness, :base_revision))
              end
            end
            catalog.each do |entry|
              source_root = project_source_root(feature_set: entry[:feature_set])
              revision = source_revision(root: source_root)
              next unless revision

              targets.concat(entry.fetch(:features).values.map do |feature|
                feature.slice(:owner, :method, :path).merge(repository: entry.fetch(:repository), revision: revision)
              end)
            end
            targets.uniq
          end

          # A monitored pipeline failure is a reason to inspect dependencies,
          # not proof that a dependency failed. Reproduce the template's own
          # public contract on its exact installed parent before ranking it.
          def diagnose(readers:, contracts: [], retained_parents: [], triggers: nil, **)
            outcomes = readers[:review_outcomes]
            return if triggers.nil? && !(outcomes.is_a?(Hash) && outcomes[:measured] == true)

            records = catalog.filter_map do |entry|
              definition = entry.fetch(:builder).const_get(:DEFINITION, false)
              trigger = triggers.nil? ? diagnostic_trigger(outcomes: outcomes, definition: definition) : triggers[entry.fetch(:id)]
              next unless trigger

              diagnose_template(entry: entry, definition: definition, trigger: trigger, contracts: contracts, retained_parents: retained_parents)
            end
            return if records.empty?

            measured = records.select { |record| record[:status].to_s == 'reproduced' }
            { measured: measured.any?, reason: measured.any? ? :observed : :diagnostic_not_reproduced,
              checks: measured.map { |record| record[:observation].merge(evidence_ids: [record[:record_sha256]]) },
              diagnostics: records.map { |record| record.slice(:weakness_id, :status, :record_sha256, :reason) } }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError, KeyError, TypeError,
                 Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :diagnose_growth_dependencies)
            { measured: false, reason: :unavailable, checks: [] }
          end

          # Return at most one newly validated package per tick. Unsupported
          # higher-ranked observations are recorded once and yield to the next.
          def reconcile(candidates:, contracts:, route:, limits:, blocked_ids: [], retained_parents: [], **context)
            request = context[:request]
            if request.is_a?(Hash) && request[:schema_version] == 1 && request[:kind] == 'technical_need'
              result = assess_request(request: request, inventory: context[:inventory], original_request: context[:original_request])
              return { success: result[:success], assessment: result, records: @assessment_record ? [@assessment_record] : [], contracts: [] }
            end
            directory = private_directory(name: RECORD_DIRECTORY)
            records = []
            known = contracts.map { |contract| contract.fetch(:weakness_id) }
            candidates.each do |weakness|
              next unless eligible_observation?(weakness: weakness) && !blocked_ids.include?(weakness[:id])
              break if known.include?(weakness[:id])

              next if known_operation?(weakness: weakness, contracts: contracts)

              record = prepare(weakness: weakness, route: route, limits: limits, directory: directory, retained_parents: retained_parents)
              records << record
              break if record[:status].to_s == 'ready'
            end
            { success: true, records: records, contracts: registered_contracts }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError, KeyError, TypeError,
                 Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :prepare_growth_contract)
            { success: false, status: :awaiting_preparation, reason: :preparation_unavailable, records: records || [], contracts: [] }
          end

          # A registered directory is not necessarily runnable. Cache negative
          # preflight by the exact package, source and policy implementation so
          # an invalid high-ranked contract yields without repeating its probes.
          def assess_registered(contracts:, candidates:, configured:, blocked_ids: [], retained_parents: [], **)
            ids = candidates.map { |candidate| candidate.fetch(:id) }
            directory = private_directory(name: RECORD_DIRECTORY)
            contracts.each_with_object({}) do |contract, dispositions|
              id = contract.fetch(:weakness_id)
              next unless ids.include?(id) && !blocked_ids.include?(id)

              record = registered_preflight(contract: contract, configured: configured, directory: directory, retained_parents: retained_parents)
              next if record[:status].to_s == 'validated'

              dispositions[id] = { status: :awaiting_preparation, reason: record[:reason]&.to_sym,
                                   reference: { kind: 'preparation', id: record[:record_sha256] } }
            end
          end

          def registered_contracts(**)
            directory = File.join(@root, RECORD_DIRECTORY)
            return [] unless File.directory?(directory) && File.realpath(directory) == directory

            contracts = Dir.glob(File.join(directory, '*.json')).filter_map do |path|
              record = read_record(path: path)
              next unless record && !record.key?(:record_kind) && record[:status] == 'ready'

              registered_contract(record: record)
            end
            contracts.uniq { |contract| contract[:weakness_id] }
          end

          def prepared_evaluation_records(source_contract:, source:, input:, obligation:, expected_data:, references:, **)
            Legion::Extensions::MindGrowth::Helpers::ArtifactSource.records(source_contract: source_contract, source: source, input: input,
                                                                            obligation: obligation, expected_data: expected_data, references: references)
          end

          def prepared_qualification(template_id:, role:, source_contract:, **)
            entry = catalog.find { |candidate| candidate[:id] == template_id }
            return { success: false, reason: :source_contract_unavailable } unless entry && entry[:repository] == 'LegionIO/lex-codegen'

            recipe = entry[:builder].const_get(:DEFINITION, false).fetch(:roles)[role]
            return { success: false, reason: :source_contract_unavailable } unless recipe

            Legion::Extensions::MindGrowth::Helpers::ArtifactSource.verifier(spec: recipe[:spec], source_contract: source_contract)
          end

          def verified_episode_identity(row:)
            return unless row.is_a?(Hash)

            episode = row[:failure_episode]
            return unless episode.is_a?(Hash) && episode.keys.sort == %i[fingerprint key template_id]
            return unless episode[:fingerprint].is_a?(String) && episode[:fingerprint].match?(/\A[0-9a-f]{64}\z/)

            entry = catalog.find { |candidate| candidate[:id] == episode[:template_id] }
            return unless entry && entry.fetch(:builder).const_get(:DEFINITION, false)[:failure_episode] == episode[:key]

            feature = entry.fetch(:features).fetch('context')
            identity = ['operation', feature.fetch(:owner), feature.fetch(:method), entry.fetch(:repository), episode[:key]]
            return unless row.values_at(:runner_class, :function, :repository) == identity[1, 3]

            id = Digest::SHA256.hexdigest(json_dump(identity))[0, 16]
            record = read_record(path: File.join(@root, 'contract-diagnostics', "#{id}-#{episode[:fingerprint]}.json"))
            return unless reproduced_episode?(record: record, entry: entry, row: row)

            identity
          end

          private

          def reproduced_episode?(record:, entry:, row:)
            return false unless record && record[:status] == 'reproduced' && record[:failure_episode] == row.dig(:failure_episode, :key) &&
                                record[:template_source_sha256] == template_digest(entry: entry) &&
                                record[:observation] == row.except(:evidence_ids) && row[:evidence_ids] == [record[:record_sha256]]

            proofs = record[:separation]
            proofs.is_a?(Array) && proofs.any? && proofs.all? do |proof|
              proof[:status] == 'distinct' && proof.dig(:binding, :source_sha256) == record[:source_sha256]
            end
          end

          def diagnostic_trigger(outcomes:, definition:)
            triggers = Array(definition[:diagnostic_triggers])
            Array(outcomes[:checks]).find do |row|
              next false unless row.is_a?(Hash) && row[:failures].is_a?(Integer) && row[:failures].positive?
              next false unless triggers.include?(row.slice(:runner_class, :function))

              ids = row[:evidence_ids]
              ids.is_a?(Array) && ids.any? && ids.all? { |id| id.is_a?(String) && id.match?(/\A[0-9a-f]{64}\z/) }
            end
          end

          def diagnose_template(entry:, definition:, trigger:, contracts:, retained_parents:)
            source = diagnostic_source(entry: entry, definition: definition, retained_parents: retained_parents)
            return unless source

            feature, bytes, source_sha256, recipe = source.values_at(:feature, :bytes, :source_sha256, :recipe)
            id, episode, priors, inputs = diagnostic_binding(entry: entry, definition: definition, source: source, contracts: contracts)
            directory = private_directory(name: 'contract-diagnostics')
            fingerprint = digest(value: inputs)
            prior = read_record(path: File.join(directory, "#{id}-#{fingerprint}.json"))
            return prior if prior

            result, separation = diagnostic_baseline(feature: feature, bytes: bytes, recipe: recipe, priors: priors, episode: episode)
            evidence = result.fetch(:evidence).map { |row| row.slice(:rspec_id, :status, :exception_class) }
            confirmed = diagnostic_reproduced?(recipe: recipe, result: result, evidence: evidence)
            confirmed &&= separation.any? && separation.all? { |row| row[:status] == :distinct } if episode
            observation = { runner_class: feature[:owner], function: feature[:method], repository: entry[:repository],
                            failures: evidence.count { |row| row[:status] == :failed }, source_sha256: source_sha256 }
            observation[:failure_episode] = { key: episode, template_id: entry[:id], fingerprint: fingerprint } if episode
            value = inputs.merge(status: confirmed ? :reproduced : :not_reproduced, trigger: trigger, evidence: evidence,
                                 observation: observation, exit_code: result[:exit_code], pending_count: result[:pending_count],
                                 errors_outside_examples: result[:errors_outside_examples],
                                 diagnostics: result.slice(:diagnostics, :evidence))
            value[:separation] = separation if episode
            persist_record(directory: directory, fingerprint: fingerprint, value: value)
          end

          def diagnostic_binding(entry:, definition:, source:, contracts:)
            feature = source.fetch(:feature)
            parent = source.fetch(:parent)
            episode = definition[:failure_episode]
            raise ArgumentError, 'invalid compiled failure episode' if episode && !(episode.is_a?(String) && episode.match?(/\A[a-z][a-z0-9_-]{2,127}\z/))

            identity = ['operation', feature[:owner], feature[:method], entry[:repository]]
            identity << episode if episode
            id = Digest::SHA256.hexdigest(json_dump(identity))[0, 16]
            verifier_path = Legion::Extensions::MindGrowth::Contract::Validation.instance_method(:baseline).source_location.first
            inputs = { schema_version: SCHEMA_VERSION, weakness_id: id, template_id: entry[:id],
                       template_source_sha256: template_digest(entry: entry), source_sha256: source.fetch(:source_sha256),
                       verifier_sha256: Digest::SHA256.file(verifier_path).hexdigest }
            inputs[:retained_parent] = parent[:descriptor] if parent[:descriptor]
            priors = episode_prior_recipes(entry: entry, contracts: contracts, weakness_id: id) if episode
            if episode
              builder = entry.fetch(:builder)
              if builder.respond_to?(:separation_priors_for_parent)
                priors = builder.separation_priors_for_parent(role: :context, parent: source.fetch(:bytes), priors: priors)
              end
              separation_path = Legion::Extensions::MindGrowth::Contract::FailureSeparation.instance_method(:compare).source_location.first
              inputs.merge!(failure_episode: episode, prior_recipes_sha256: digest(value: priors),
                            separation_verifier_sha256: Digest::SHA256.file(separation_path).hexdigest)
            end
            [id, episode, priors, inputs]
          end

          def diagnostic_source(entry:, definition:, retained_parents:)
            feature = entry.fetch(:features).fetch('context')
            installed_root = project_source_root(feature_set: entry[:feature_set])
            parent = preparation_parent(entry: entry, retained_parents: retained_parents)
            return unless parent

            source = File.join(parent.fetch(:root, installed_root), feature.fetch(:path))
            recipe = definition.fetch(:roles).fetch(:context)
            return unless File.file?(source) && File.realpath(source) == source

            bytes = File.binread(source)
            source_sha256 = Digest::SHA256.hexdigest(bytes)
            return unless parent[:descriptor] || source_sha256 == recipe[:source_sha256]

            builder = entry.fetch(:builder)
            recipe = builder.recipe_for_parent(role: :context, parent: bytes) if builder.respond_to?(:recipe_for_parent)
            { feature: feature, parent: parent, bytes: bytes, source_sha256: source_sha256, recipe: recipe }
          end

          def diagnostic_baseline(feature:, bytes:, recipe:, priors:, episode:)
            unless episode
              result = Legion::Extensions::MindGrowth::Contract::Validation.new.baseline(
                a_spec: recipe.fetch(:spec), parent_bytes: bytes, gem_root: @gem_root
              )
              return [result, nil]
            end

            proof = Legion::Extensions::MindGrowth::Contract::FailureSeparation.new(gem_root: @gem_root)
            separation = Array(priors).map do |prior|
              proof.compare(role: :context, feature: feature, parent: bytes, candidate: recipe, prior: prior)
            end
            result = separation.first&.dig(:observations, :candidate_baseline)
            [result || { evidence: [], pending_count: 0, errors_outside_examples: 0 }, separation]
          end

          def episode_prior_recipes(entry:, contracts:, weakness_id:)
            feature = entry.fetch(:features).fetch('context')
            prior_entries = Legion::Extensions::MindGrowth::Contract::TemplateCatalog.predecessors(builder: entry.fetch(:builder))
            matches = prior_entries.select do |candidate|
              candidate[:repository] == entry[:repository] && candidate.fetch(:features).fetch('context') == feature
            end
            recipes = matches.map { |candidate| candidate.fetch(:builder).const_get(:DEFINITION, false).fetch(:roles).fetch(:context) }
            contracts.each do |contract|
              next if contract[:weakness_id] == weakness_id
              next unless contract.fetch(:weakness).values_at(:owner, :method) == feature.values_at(:owner, :method)
              next unless Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.repository(feature_set: contract.fetch(:feature_set)) == entry[:repository]

              recipes << historical_episode_recipe(contract: contract)
            end
            recipes.uniq do |recipe|
              digest(value: { spec: recipe[:spec], original: recipe[:original], code: recipe.dig(:controls, :known_good),
                              checks: recipe.fetch(:checks).map { |row| row.slice(:id, :parent_status) },
                              structural_symbol_keys: recipe[:structural_symbol_keys] })
            end
          rescue Legion::Extensions::MindGrowth::Contract::Author::Incomplete, ArgumentError, KeyError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_prior_failure_controls)
            nil
          end

          def historical_episode_recipe(contract:)
            author = Legion::Extensions::MindGrowth::Contract::Author
            checked = author.verify_digests(root: contract.fetch(:package_path))
            raise ArgumentError, 'prior failure package is not intact' unless checked[:success] && checked[:manifest] == contract[:manifest]

            section = contract.fetch(:manifest).fetch(:context)
            read_file = lambda do |key|
              File.binread(author.package_file(root: contract.fetch(:package_path), path: section.fetch(key).fetch(:path)))
            end
            scope = json_load(read_file.call(:scope_file))
            controls = json_load(read_file.call(:controls_file))
            good = controls[:known_good] || controls.fetch(:good)
            scorer = contract.fetch(:manifest).fetch(:scorer).fetch(:a)
            mapping = json_load(read_file.call(:mapping_file)).fetch(:required_checks).to_h { |row| [row.fetch(:check_id), row.fetch(:native_rspec_id)] }
            checks = section.fetch(:checks).map do |id|
              status = if scorer.fetch(:weakness_check_ids).include?(id)
                         :failed
                       elsif scorer.fetch(:guard_check_ids).include?(id)
                         :retained
                       else
                         raise ArgumentError, 'prior failure check lacks a frozen partition'
                       end
              { id: id, parent_status: status, native_rspec_id: mapping.fetch(id) }
            end
            { spec: read_file.call(:spec_file), original: good.fetch(:original), controls: { known_good: good.fetch(:code) },
              checks: checks, objective: scope.fetch(:objective), structural_symbol_keys: section.fetch(:structural_symbol_keys) }
          end

          def diagnostic_reproduced?(recipe:, result:, evidence:)
            return false unless result[:status] == :reproduced && result[:exit_code] == 1
            return false unless result[:pending_count].zero? && result[:errors_outside_examples].zero?

            checks = recipe.fetch(:checks)
            return false unless evidence.size == checks.size && checks.any? { |row| row[:parent_status] == :retained }

            actual = evidence.to_h { |row| [row[:rspec_id], row] }
            checks.each_with_index.all? do |check, index|
              row = actual[check.fetch(:native_rspec_id, "./spec/generated_spec.rb[1:#{index + 1}]")]
              case check[:parent_status]
              when :failed then row && row[:status] == :failed && row[:exception_class] == 'RSpec::Expectations::ExpectationNotMetError'
              when :retained then row && row[:status] == :passed
              end
            end
          end

          def preflight_digests(feature_set:, root:)
            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: feature_set).values.to_h do |feature|
              path = File.join(root, feature[:path]) if root
              [feature[:path], path && File.file?(path) && File.realpath(path) == path ? Digest::SHA256.file(path).hexdigest : nil]
            end
          end

          def registered_preflight(contract:, configured:, directory:, retained_parents:)
            parent = preparation_parent(entry: contract, retained_parents: retained_parents)
            source_root = parent&.fetch(:root) do
              project_source_root(feature_set: contract[:feature_set])
            end
            sources = preflight_digests(feature_set: contract[:feature_set], root: source_root)
            inputs = { schema_version: SCHEMA_VERSION, weakness_id: contract[:weakness_id],
                       package_sha256: Digest::SHA256.file(contract[:manifest_path]).hexdigest,
                       source_digests: sources, source_root: source_root, retained_parent: parent && parent[:descriptor],
                       contract_root: contract.fetch(:gem_root), contract_parent: contract.dig(:manifest, :retained_parent),
                       preparation_sha256: Digest::SHA256.file(__FILE__).hexdigest,
                       enrollment_sha256: Digest::SHA256.file(File.join(__dir__, 'successor_enrollment.rb')).hexdigest,
                       validation_sha256: Digest::SHA256.file(File.join(__dir__, 'validated_contract_trial.rb')).hexdigest }
            fingerprint = digest(value: inputs)
            existing = read_record(path: File.join(directory, "#{contract[:weakness_id]}-#{fingerprint}.json"))
            return existing if existing
            unless parent
              return persist_record(directory: directory, fingerprint: fingerprint,
                                    value: inputs.merge(status: :awaiting_preparation, reason: :restored_parent_unavailable))
            end
            unless source_root == contract[:gem_root] && parent[:descriptor] == contract.dig(:manifest, :retained_parent)
              return persist_record(directory: directory, fingerprint: fingerprint,
                                    value: inputs.merge(status: :awaiting_preparation, reason: :stale_parent))
            end

            Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.for_contract(contract: contract, configured: configured, root: @root)

            gate = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.eligible_contract(contracts: [contract], root: @root)
            unless gate[:success]
              return persist_record(directory: directory, fingerprint: fingerprint,
                                    value: inputs.merge(status: :awaiting_preparation,
                                                        reason: gate.dig(:rejected, 0, :reason) || gate[:reason]))
            end

            persist_record(directory: directory, fingerprint: fingerprint, value: inputs.merge(status: :validated))
          rescue ArgumentError, KeyError, IOError, SystemCallError, Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :prepare_registered_contract)
            raise unless inputs && fingerprint

            persist_record(directory: directory, fingerprint: fingerprint,
                           value: inputs.merge(status: :awaiting_preparation, reason: :invalid_successor_contract, diagnostics: e.message))
          end

          def catalog
            require 'legion/extensions/mind_growth/contract/template_catalog'
            require 'legion/extensions/mind_growth/contract/failure_separation'
            require 'legion/extensions/mind_growth/helpers/validated_contract_trial'

            Legion::Extensions::MindGrowth::Contract::TemplateCatalog.entries
          end

          def eligible_observation?(weakness:)
            return false unless weakness.is_a?(Hash) && weakness[:id].is_a?(String) && IDENTIFIER.match?(weakness[:id]) &&
                                weakness[:confirmed] == true && weakness[:recovered] == false && weakness[:evidence].is_a?(Hash) &&
                                !weakness[:evidence].empty? && weakness[:identity].is_a?(Array) &&
                                weakness[:id] == Digest::SHA256.hexdigest(json_dump(weakness[:identity]))[0, 16]
            return true unless weakness[:identity].first == 'operation'
            return true if weakness[:identity].size == 4

            weakness[:identity].size == 5 && verified_episode_identity(row: weakness.dig(:evidence, :review_diagnostics)) == weakness[:identity]
          end

          def matching_template(weakness:)
            kind, owner, method, repository, episode = weakness[:identity]
            return unless kind == 'operation'

            matches = catalog.select do |entry|
              context = entry.fetch(:features).fetch('context')
              context[:owner] == owner && context[:method] == method && [entry.fetch(:repository), ''].include?(repository) &&
                entry.fetch(:builder).const_get(:DEFINITION, false)[:failure_episode] == episode
            end
            matches.first if matches.one?
          end

          def known_operation?(weakness:, contracts:)
            kind, owner, method, repository = weakness[:identity]
            return false if weakness[:identity].size == 5
            return false unless kind == 'operation'

            contracts.any? do |contract|
              target = contract.fetch(:weakness)
              !target.key?(:failure_episode) && target[:owner] == owner && target[:method] == method &&
                ['', Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.repository(feature_set: contract.fetch(:feature_set))].include?(repository)
            end
          end

          def preparation_parent(entry:, retained_parents:)
            return if @unavailable_feature_sets.include?(entry[:feature_set])

            descriptors = retained_parents.select { |row| row[:feature_set] == entry[:feature_set] }
            return {} if descriptors.empty?

            require 'legion/extensions/mind_growth/helpers/retained_repair_use'
            valid = descriptors.filter_map do |descriptor|
              root = Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.source_root(
                descriptor: descriptor, feature_set: entry[:feature_set], current: true
              )
              { root: root, descriptor: descriptor } if root
            end
            valid.first if valid.one?
          end

          def prepare(weakness:, route:, limits:, directory:, retained_parents:)
            entry = matching_template(weakness: weakness)
            observation = { schema_version: SCHEMA_VERSION, weakness_id: weakness[:id], observation: weakness,
                            observation_sha256: digest(value: weakness), route: route, limits: limits }
            unless entry
              return persist_record(directory: directory, value: observation.merge(status: :awaiting_preparation,
                                                                                   reason: :independent_template_required))
            end

            source_root = project_source_root(feature_set: entry[:feature_set])
            revision = source_revision(root: source_root)
            unless revision
              return persist_record(directory: directory, value: observation.merge(status: :awaiting_preparation,
                                                                                   reason: :source_revision_unavailable))
            end

            parent = preparation_parent(entry: entry, retained_parents: retained_parents)
            unless parent
              return persist_record(directory: directory, value: observation.merge(status: :awaiting_preparation,
                                                                                   reason: :retained_parent_unavailable))
            end
            sources = preparation_source_digests(entry: entry, root: parent.fetch(:root, source_root))
            inputs = observation.merge(template_id: entry.fetch(:id), feature_set: entry.fetch(:feature_set), base_revision: revision, source_root: source_root,
                                       template_source_sha256: template_digest(entry: entry), source_digests: sources)
            inputs[:retained_parent] = parent[:descriptor] if parent[:descriptor]
            fingerprint = digest(value: inputs)
            path = File.join(directory, "#{weakness[:id]}-#{fingerprint}.json")
            existing = read_record(path: path)
            return existing if existing
            unless claim_preparation(directory: directory, record_name: File.basename(path))
              return inputs.merge(status: :awaiting_preparation, reason: :preparation_return_unavailable)
            end

            trial_id = "growth-prepared-#{weakness[:id]}-#{fingerprint[0, 16]}"
            material = materialize_template(entry: entry, source_root: source_root, inputs: inputs, trial_id: trial_id, parent: parent)

            unless material.is_a?(Hash) && material[:manifest].is_a?(Hash) && material[:files].is_a?(Hash)
              reason = material.is_a?(Hash) ? material[:reason] : :invalid_template_material
              return publish_preparation(directory: directory, value: inputs.merge(status: :awaiting_preparation,
                                                                                   reason: reason),
                                         fingerprint: fingerprint)
            end

            package = freeze_package(entry: entry, material: material, weakness: weakness, revision: revision, fingerprint: fingerprint)
            value = validated_package_record(package: package, inputs: inputs)
            publish_preparation(directory: directory, value: value, fingerprint: fingerprint)
          rescue Legion::JSON::ParseError, ArgumentError, KeyError, IOError, SystemCallError,
                 Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :materialize_growth_contract)
            raise unless inputs && fingerprint

            publish_preparation(directory: directory, fingerprint: fingerprint,
                                value: inputs.merge(status: :awaiting_preparation, reason: :invalid_template_material, diagnostics: e.message))
          end

          def materialize_template(entry:, source_root:, inputs:, trial_id:, parent:)
            feature = entry.fetch(:features).fetch('context')
            observed = { runner_class: feature[:owner], function: feature[:method], repository: entry[:repository],
                         revision: inputs[:base_revision], source_sha256: inputs.fetch(:source_digests).fetch(feature[:path]),
                         evidence: inputs.fetch(:observation) }
            entry.fetch(:builder).materialize(weakness: observed, source_root: source_root, route: inputs[:route], limits: inputs[:limits],
                                              trial_id: trial_id, retained_parent: parent[:descriptor])
          end

          def preparation_source_digests(entry:, root:)
            entry.fetch(:features).values.to_h do |feature|
              path = File.join(root, feature.fetch(:path))
              raise IOError, 'invalid preparation source' unless File.file?(path) && File.realpath(path) == path

              [feature[:path], Digest::SHA256.file(path).hexdigest]
            end
          end

          # Reuse the original preparation lock as a short publication claim.
          # A prior claim needs its own authenticated result before replacement.
          def claim_preparation(directory:, record_name:)
            path = File.join(directory, 'prepare.lock')
            new_claim = !File.exist?(path)
            File.open(path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |file|
              raise IOError, 'invalid preparation lock' unless file.stat.file? && file.stat.nlink == 1
              next false unless file.flock(File::LOCK_EX | File::LOCK_NB)

              bytes = file.read(257) || ''
              next false unless preparation_claim_complete?(bytes: bytes, directory: directory, new_claim: new_claim)

              file.rewind
              file.truncate(0)
              file.write(json_dump({ record: record_name }))
              file.flush
              file.fsync
              true
            end
          end

          def preparation_claim_complete?(bytes:, directory:, new_claim:)
            return new_claim if bytes.empty?
            return false if bytes.bytesize > 256

            prior = json_load(bytes)
            return false unless prior in { record: String => name, **nil }
            return false unless name.match?(/\A[0-9a-f]{16}-[0-9a-f]{64}\.json\z/)

            !read_record(path: File.join(directory, name)).nil?
          end

          def publish_preparation(directory:, value:, fingerprint:)
            expected = { record: "#{value.fetch(:weakness_id)}-#{fingerprint}.json" }
            File.open(File.join(directory, 'prepare.lock'), File::RDONLY | File::NOFOLLOW) do |file|
              raise IOError, 'invalid preparation lock' unless file.stat.file? && file.stat.nlink == 1
              raise IOError, 'preparation publication lock unavailable' unless file.flock(File::LOCK_EX)
              next value.merge(status: :awaiting_preparation, reason: :preparation_claim_changed) unless json_load(file.read(257)) == expected

              persist_record(directory: directory, value: value, fingerprint: fingerprint)
            end
          end

          def validated_package_record(package:, inputs:)
            contract = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.registered_contract(
              manifest_path: File.join(package, 'manifest.json'), gem_root: @gem_root, source_root: inputs[:source_root]
            )
            verify_enrolled_controls!(contract: contract)
            gate = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.eligible_contract(contracts: [contract], root: @root)
            value = inputs.merge(package: File.basename(package), package_sha256: Digest::SHA256.file(contract[:manifest_path]).hexdigest)
            return value.merge(status: :ready, validation_receipt_id: gate.dig(:receipt, :receipt_id)) if gate[:success]

            value.merge(status: :awaiting_preparation, reason: gate.dig(:rejected, 0, :reason) || gate[:reason],
                        diagnostics: gate.dig(:rejected, 0, :diagnostics))
          end

          # A valid AST edit in an author's workspace may still be outside the
          # live proposer's grant. Require the very same scope and source bytes
          # for both private controls before the scheduler can spend a call.
          def verify_enrolled_controls!(contract:)
            policy = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.for_contract(
              contract: contract, configured: { enabled: true, autonomous_build: true }, root: @root
            )
            verification = policy.fetch(:local_verification)
            scopes = { context:  verification.dig(:enrollment, :job, :local_verification, :repair, :scope),
                       feedback: verification.dig(:successor, :repair, :scope) }
            control_kinds = %i[known_good wrong]
            scopes.each do |role, scope|
              pin = contract.fetch(:manifest).fetch(role).fetch(:controls_file)
              file = Legion::Extensions::MindGrowth::Contract::Author.package_file(root: contract[:package_path], path: pin.fetch(:path))
              controls = json_load(File.binread(file))
              sources = { scope[:path] => File.binread(File.join(contract[:gem_root], scope[:path])) }
              control_kinds.each do |kind|
                control = controls.fetch(kind)
                edit = { path: scope[:path], before: control.fetch(:original), after: control.fetch(:code) }
                result = Legion::Extensions::Codegen::Client.new.apply_proposal(sources: sources, edits: [edit])
                next if result[:success] && result[:sources] != sources && Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new.allowed?(
                  sources: sources, candidate: result[:sources], edits: [edit], scope: scope
                )

                raise ArgumentError, "#{role} #{kind} control is outside the enrolled repair scope"
              end
            end
          end

          def freeze_package(entry:, material:, weakness:, revision:, fingerprint:)
            manifest = json_load(json_dump(material.fetch(:manifest)))
            expected_trial = "growth-prepared-#{weakness[:id]}-#{fingerprint[0, 16]}"
            verify_template_manifest!(manifest: manifest, entry: entry, trial_id: expected_trial)

            feature = entry.fetch(:features).fetch('context')
            manifest[:weakness] = manifest.fetch(:weakness).merge(feature.slice(:owner, :method, :path), id: weakness[:id],
                                                                 base_revision: revision, evidence: { observation_sha256: digest(value: weakness) })
            manifest[:weakness][:failure_episode] = weakness.dig(:evidence, :review_diagnostics, :failure_episode) if weakness[:identity].size == 5
            parent = private_directory(name: PACKAGE_DIRECTORY)
            package = File.join(parent, manifest[:trial_id])
            FileUtils.mkdir_p(package, mode: 0o700)
            raise IOError, 'invalid prepared package directory' unless File.realpath(package) == package

            files = material.fetch(:files)
            raise ArgumentError, 'template manifest must be separate' if files.key?('manifest.json')

            files.each do |relative, bytes|
              raise ArgumentError, 'invalid template material path' unless relative.is_a?(String) && RELATIVE_PATH.match?(relative)
              raise ArgumentError, 'invalid template material bytes' unless bytes.is_a?(String)

              path = File.join(package, relative)
              FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
              raise IOError, 'template material escaped package' unless File.realpath(File.dirname(path)).start_with?("#{package}/") ||
                                                                        File.dirname(path) == package

              write_once(path: path, bytes: bytes)
            end
            write_once(path: File.join(package, 'manifest.json'), bytes: "#{json_dump(manifest)}\n")
            package
          end

          def verify_template_manifest!(manifest:, entry:, trial_id:)
            raise ArgumentError, 'template feature set mismatch' unless manifest[:feature_set] == entry[:feature_set]
            raise ArgumentError, 'template preparation identity mismatch' unless manifest.dig(:preparation, :template_id) == entry[:id]
            raise ArgumentError, 'template trial identity mismatch' unless manifest[:trial_id] == trial_id
            raise ArgumentError, 'proposer cannot author a contract' unless manifest[:proposer_policy] ==
                                                                            { may_author: false, may_alter: false, may_select: false }
          end

          def registered_contract(record:)
            entry = catalog.find { |candidate| candidate[:id] == record[:template_id] && candidate[:feature_set] == record[:feature_set] }
            return unless entry && template_digest(entry: entry) == record[:template_source_sha256]

            manifest = verified_manifest_path(record: record)
            return unless manifest

            contract = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.registered_contract(
              manifest_path: manifest, gem_root: @gem_root, source_root: record[:source_root]
            )
            return unless contract[:weakness_id] == record[:weakness_id] && contract[:feature_set] == record[:feature_set] &&
                          contract.dig(:manifest, :preparation, :template_id) == entry[:id]

            receipt = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.validation_receipt(contract: contract, root: @root)
            contract if receipt && receipt[:receipt_id] == record[:validation_receipt_id]
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError, KeyError, TypeError,
                 Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :read_prepared_contract)
            nil
          end

          def verified_manifest_path(record:)
            return unless record[:package].is_a?(String) && record[:package].match?(/\Agrowth-prepared-[0-9a-f]{16}-[0-9a-f]{16}\z/)

            package = File.join(@root, PACKAGE_DIRECTORY, record[:package])
            manifest = File.join(package, 'manifest.json')
            manifest if File.realpath(package) == package && File.realpath(manifest) == manifest &&
                        Digest::SHA256.file(manifest).hexdigest == record[:package_sha256]
          end

          def source_revision(root:)
            stdout, stderr, status = Open3.capture3('git', '-C', root, 'rev-parse', '--verify', 'HEAD')
            return stdout.strip if status.success? && stdout.strip.match?(/\A[0-9a-f]{40}\z/)

            log.warn "operation=prepare_growth_contract reason=source_revision_unavailable error=#{stderr.strip}"
            nil
          end

          def template_digest(entry:)
            path = entry.fetch(:builder).method(:materialize).source_location&.first
            raise ArgumentError, 'template must be installed Ruby code' unless path && File.file?(path)

            definition = entry.fetch(:builder).const_get(:DEFINITION, false)
            inputs = { source: Digest::SHA256.file(path).hexdigest, definition: definition }
            if entry.fetch(:builder).respond_to?(:recipe_for_parent)
              recipe_path = entry.fetch(:builder).method(:recipe_for_parent).source_location&.first
              raise ArgumentError, 'parent-bound recipe must be installed Ruby code' unless recipe_path && File.file?(recipe_path)

              inputs[:parent_recipe_source] = Digest::SHA256.file(recipe_path).hexdigest
            end
            digest(value: inputs)
          end

          def private_directory(name:)
            path = File.join(@root, name)
            FileUtils.mkdir_p(path, mode: 0o700)
            raise IOError, 'invalid preparation directory' unless File.realpath(path) == path && File.stat(path).mode.nobits?(0o077)

            path
          end

          def persist_record(directory:, value:, fingerprint: nil)
            fingerprint ||= digest(value: value)
            path = File.join(directory, "#{value.fetch(:weakness_id)}-#{fingerprint}.json")
            existing = read_record(path: path)
            return existing if existing

            record = value.merge(created_at: Time.now.to_i)
            record[:record_sha256] = digest(value: record)
            write_once(path: path, bytes: json_dump(record))
            record
          end

          def read_record(path:, max_bytes: nil, max_depth: nil, immutable: false, **)
            return unless File.file?(path) && File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW) do |file|
              next unless file.stat.file? && file.stat.nlink == 1
              next if immutable && file.stat.mode.anybits?(0o277)
              next if immutable && File.realpath(File.dirname(path)) != File.join(@root, RECORD_DIRECTORY)

              bytes = max_bytes ? file.read(max_bytes + 1) : file.read
              value = if max_bytes && max_depth
                        Legion::Extensions::MindGrowth::Helpers::AssessmentInput.decode(bytes: bytes, max_bytes: max_bytes, max_depth: max_depth)
                      else
                        json_load(bytes)
                      end
              value if value.is_a?(Hash) && value[:schema_version] == SCHEMA_VERSION &&
                       value[:record_sha256] == digest(value: value.except(:record_sha256))
            end
          end

          def write_once(path:, bytes:)
            File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o400) do |file|
              file.write(bytes)
              file.flush
              file.fsync
            end
          rescue Errno::EEXIST => e
            raise IOError, "immutable preparation conflict: #{path}" unless File.file?(path) && File.realpath(path) == path && File.binread(path) == bytes

            handle_exception(e, level: :warn, operation: :resume_contract_preparation)
            nil
          end

          def digest(value:)
            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: value)
          end
        end
      end
    end
  end
end
