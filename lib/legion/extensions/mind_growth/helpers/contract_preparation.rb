# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'open3'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mind_growth/contract/template_catalog'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'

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

          SCHEMA_VERSION = 1
          PACKAGE_DIRECTORY = 'prepared-contracts'
          RECORD_DIRECTORY = 'contract-preparation'
          IDENTIFIER = /\A[0-9a-f]{16}\z/
          RELATIVE_PATH = %r{\A(?:[a-zA-Z0-9_-][a-zA-Z0-9_.-]*/)*[a-zA-Z0-9_-][a-zA-Z0-9_.-]*\z}

          def initialize(root:, gem_root: ValidatedContractTrial::GEM_ROOT, **)
            @root = File.realpath(root)
            @gem_root = File.realpath(gem_root)
          end

          def operation_targets(contracts:, **)
            targets = contracts.flat_map do |contract|
              repository = ApprovedSourceSet.repository(feature_set: contract.fetch(:feature_set))
              ApprovedSourceSet.features(feature_set: contract[:feature_set]).values.map do |feature|
                feature.slice(:owner, :method, :path).merge(repository: repository, revision: contract.dig(:weakness, :base_revision))
              end
            end
            catalog.each do |entry|
              source_root = ApprovedSourceSet.source_root(feature_set: entry[:feature_set], fallback: @gem_root)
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
          def diagnose(readers:, **)
            outcomes = readers[:review_outcomes]
            return unless outcomes.is_a?(Hash) && outcomes[:measured] == true

            records = catalog.filter_map do |entry|
              definition = entry.fetch(:builder).const_get(:DEFINITION, false)
              trigger = diagnostic_trigger(outcomes: outcomes, definition: definition)
              next unless trigger

              diagnose_template(entry: entry, definition: definition, trigger: trigger)
            end
            return if records.empty?

            measured = records.select { |record| record[:status].to_s == 'reproduced' }
            { measured: measured.any?, reason: measured.any? ? :observed : :diagnostic_not_reproduced,
              checks: measured.map { |record| record[:observation].merge(evidence_ids: [record[:record_sha256]]) },
              diagnostics: records.map { |record| record.slice(:weakness_id, :status, :record_sha256, :reason) } }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError, KeyError, TypeError, ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :diagnose_growth_dependencies)
            { measured: false, reason: :unavailable, checks: [] }
          end

          # Return at most one newly validated package per tick. Unsupported
          # higher-ranked observations are recorded once and yield to the next.
          def reconcile(candidates:, contracts:, route:, limits:, blocked_ids: [], retained_parents: [], **)
            directory = private_directory(name: RECORD_DIRECTORY)
            records = []
            known = contracts.map { |contract| contract.fetch(:weakness_id) } + blocked_ids
            File.open(File.join(directory, 'prepare.lock'), File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
              raise IOError, 'invalid preparation lock' unless lock.stat.file? && lock.stat.nlink == 1 && lock.flock(File::LOCK_EX)

              candidates.each do |weakness|
                next unless eligible_observation?(weakness: weakness) && !known.include?(weakness[:id])
                next if known_operation?(weakness: weakness, contracts: contracts)

                record = prepare(weakness: weakness, route: route, limits: limits, directory: directory, retained_parents: retained_parents)
                records << record
                break if record[:status].to_s == 'ready'
              end
            end
            { success: true, records: records, contracts: registered_contracts }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError, KeyError, TypeError, ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :prepare_growth_contract)
            { success: false, status: :awaiting_preparation, reason: :preparation_unavailable, records: records || [], contracts: [] }
          end

          # A registered directory is not necessarily runnable. Cache negative
          # preflight by the exact package, source and policy implementation so
          # an invalid high-ranked contract yields without repeating its probes.
          def assess_registered(contracts:, candidates:, configured:, blocked_ids: [], **)
            ids = candidates.map { |candidate| candidate.fetch(:id) }
            directory = private_directory(name: RECORD_DIRECTORY)
            contracts.each_with_object({}) do |contract, dispositions|
              id = contract.fetch(:weakness_id)
              next unless ids.include?(id) && !blocked_ids.include?(id)

              record = registered_preflight(contract: contract, configured: configured, directory: directory)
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
              next unless record && record[:status] == 'ready'

              registered_contract(record: record)
            end
            contracts.uniq { |contract| contract[:weakness_id] }
          end

          private

          def diagnostic_trigger(outcomes:, definition:)
            triggers = Array(definition[:diagnostic_triggers])
            Array(outcomes[:checks]).find do |row|
              next false unless row.is_a?(Hash) && row[:failures].is_a?(Integer) && row[:failures].positive?
              next false unless triggers.include?(row.slice(:runner_class, :function))

              ids = row[:evidence_ids]
              ids.is_a?(Array) && ids.any? && ids.all? { |id| id.is_a?(String) && id.match?(/\A[0-9a-f]{64}\z/) }
            end
          end

          def diagnose_template(entry:, definition:, trigger:)
            feature = entry.fetch(:features).fetch('context')
            source_root = ApprovedSourceSet.source_root(feature_set: entry[:feature_set], fallback: @gem_root)
            source = File.join(source_root, feature.fetch(:path))
            recipe = definition.fetch(:roles).fetch(:context)
            return unless File.file?(source) && File.realpath(source) == source

            bytes = File.binread(source)
            return unless Digest::SHA256.hexdigest(bytes) == recipe[:source_sha256]

            id = Legion::Extensions::MindGrowth::Contract::Author.weakness_id(
              owner: feature[:owner], method: feature[:method], repository: entry[:repository]
            )
            verifier_path = Legion::Extensions::MindGrowth::Contract::Validation.instance_method(:baseline).source_location.first
            inputs = { schema_version: SCHEMA_VERSION, weakness_id: id, template_id: entry[:id],
                       template_source_sha256: template_digest(entry: entry), source_sha256: recipe[:source_sha256],
                       verifier_sha256: Digest::SHA256.file(verifier_path).hexdigest }
            directory = private_directory(name: 'contract-diagnostics')
            fingerprint = digest(value: inputs)
            prior = read_record(path: File.join(directory, "#{id}-#{fingerprint}.json"))
            return prior if prior

            result = Legion::Extensions::MindGrowth::Contract::Validation.new.baseline(
              a_spec: recipe.fetch(:spec), parent_bytes: bytes, gem_root: @gem_root
            )
            evidence = result.fetch(:evidence).map { |row| row.slice(:rspec_id, :status, :exception_class) }
            confirmed = diagnostic_reproduced?(recipe: recipe, result: result, evidence: evidence)
            observation = { runner_class: feature[:owner], function: feature[:method], repository: entry[:repository],
                            failures: evidence.count { |row| row[:status] == :failed }, source_sha256: recipe[:source_sha256] }
            value = inputs.merge(status: confirmed ? :reproduced : :not_reproduced, trigger: trigger, evidence: evidence,
                                 observation: observation, exit_code: result[:exit_code], pending_count: result[:pending_count],
                                 errors_outside_examples: result[:errors_outside_examples],
                                 diagnostics: result.slice(:diagnostics, :evidence))
            persist_record(directory: directory, fingerprint: fingerprint, value: value)
          end

          def diagnostic_reproduced?(recipe:, result:, evidence:)
            return false unless result[:status] == :reproduced && result[:exit_code] == 1
            return false unless result[:pending_count].zero? && result[:errors_outside_examples].zero?

            checks = recipe.fetch(:checks)
            return false unless evidence.size == checks.size && checks.any? { |row| row[:parent_status] == :retained }

            actual = evidence.to_h { |row| [row[:rspec_id], row] }
            checks.each_with_index.all? do |check, index|
              row = actual["./spec/generated_spec.rb[1:#{index + 1}]"]
              case check[:parent_status]
              when :failed then row && row[:status] == :failed && row[:exception_class] == 'RSpec::Expectations::ExpectationNotMetError'
              when :retained then row && row[:status] == :passed
              end
            end
          end

          def registered_preflight(contract:, configured:, directory:)
            sources = ApprovedSourceSet.features(feature_set: contract[:feature_set]).values.to_h do |feature|
              path = File.join(contract[:gem_root], feature[:path])
              [feature[:path], File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil]
            end
            inputs = { schema_version: SCHEMA_VERSION, weakness_id: contract[:weakness_id],
                       package_sha256: Digest::SHA256.file(contract[:manifest_path]).hexdigest,
                       source_digests: sources,
                       enrollment_sha256: Digest::SHA256.file(File.join(__dir__, 'successor_enrollment.rb')).hexdigest,
                       validation_sha256: Digest::SHA256.file(File.join(__dir__, 'validated_contract_trial.rb')).hexdigest }
            fingerprint = digest(value: inputs)
            existing = read_record(path: File.join(directory, "#{contract[:weakness_id]}-#{fingerprint}.json"))
            return existing if existing

            SuccessorEnrollment.for_contract(contract: contract, configured: configured, root: @root)
            gate = ValidatedContractTrial.eligible_contract(contracts: [contract], root: @root)
            unless gate[:success]
              return persist_record(directory: directory, fingerprint: fingerprint,
                                    value: inputs.merge(status: :awaiting_preparation,
                                                        reason: gate.dig(:rejected, 0, :reason) || gate[:reason]))
            end

            persist_record(directory: directory, fingerprint: fingerprint, value: inputs.merge(status: :validated))
          rescue ArgumentError, KeyError, IOError, SystemCallError, ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :prepare_registered_contract)
            raise unless inputs && fingerprint

            persist_record(directory: directory, fingerprint: fingerprint,
                           value: inputs.merge(status: :awaiting_preparation, reason: :invalid_successor_contract, diagnostics: e.message))
          end

          def catalog
            Legion::Extensions::MindGrowth::Contract::TemplateCatalog.entries
          end

          def eligible_observation?(weakness:)
            weakness.is_a?(Hash) && weakness[:id].is_a?(String) && IDENTIFIER.match?(weakness[:id]) &&
              weakness[:confirmed] == true && weakness[:recovered] == false && weakness[:evidence].is_a?(Hash) &&
              !weakness[:evidence].empty? && weakness[:id] == Digest::SHA256.hexdigest(json_dump(weakness[:identity]))[0, 16]
          end

          def matching_template(weakness:)
            kind, owner, method, repository = weakness[:identity]
            return unless kind == 'operation'

            matches = catalog.select do |entry|
              context = entry.fetch(:features).fetch('context')
              context[:owner] == owner && context[:method] == method && [entry.fetch(:repository), ''].include?(repository)
            end
            matches.first if matches.one?
          end

          def known_operation?(weakness:, contracts:)
            kind, owner, method, repository = weakness[:identity]
            return false unless kind == 'operation'

            contracts.any? do |contract|
              target = contract.fetch(:weakness)
              target[:owner] == owner && target[:method] == method &&
                ['', ApprovedSourceSet.repository(feature_set: contract.fetch(:feature_set))].include?(repository)
            end
          end

          def preparation_parent(entry:, retained_parents:)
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

            source_root = ApprovedSourceSet.source_root(feature_set: entry[:feature_set], fallback: @gem_root)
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
            inputs = observation.merge(template_id: entry.fetch(:id), feature_set: entry.fetch(:feature_set), base_revision: revision,
                                       template_source_sha256: template_digest(entry: entry), source_digests: sources)
            inputs[:retained_parent] = parent[:descriptor] if parent[:descriptor]
            fingerprint = digest(value: inputs)
            path = File.join(directory, "#{weakness[:id]}-#{fingerprint}.json")
            existing = read_record(path: path)
            return existing if existing

            trial_id = "growth-prepared-#{weakness[:id]}-#{fingerprint[0, 16]}"
            feature = entry.fetch(:features).fetch('context')
            observed = { runner_class: feature[:owner], function: feature[:method], repository: entry[:repository],
                         revision: revision, source_sha256: sources.fetch(feature[:path]), evidence: weakness }
            material = entry.fetch(:builder).materialize(weakness: observed, source_root: source_root, route: route, limits: limits,
                                                         trial_id: trial_id, retained_parent: parent[:descriptor])

            unless material.is_a?(Hash) && material[:manifest].is_a?(Hash) && material[:files].is_a?(Hash)
              return persist_record(directory: directory, value: inputs.merge(status: :awaiting_preparation,
                                                                              reason: material.is_a?(Hash) ? material[:reason] : :invalid_template_material),
                                    fingerprint: fingerprint)
            end

            package = freeze_package(entry: entry, material: material, weakness: weakness, revision: revision, fingerprint: fingerprint)
            value = validated_package_record(package: package, inputs: inputs)
            persist_record(directory: directory, value: value, fingerprint: fingerprint)
          rescue Legion::JSON::ParseError, ArgumentError, KeyError, IOError, SystemCallError, ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :materialize_growth_contract)
            raise unless inputs && fingerprint

            persist_record(directory: directory, fingerprint: fingerprint,
                           value: inputs.merge(status: :awaiting_preparation, reason: :invalid_template_material, diagnostics: e.message))
          end

          def preparation_source_digests(entry:, root:)
            entry.fetch(:features).values.to_h do |feature|
              path = File.join(root, feature.fetch(:path))
              raise IOError, 'invalid preparation source' unless File.file?(path) && File.realpath(path) == path

              [feature[:path], Digest::SHA256.file(path).hexdigest]
            end
          end

          def validated_package_record(package:, inputs:)
            contract = ValidatedContractTrial.registered_contract(manifest_path: File.join(package, 'manifest.json'), gem_root: @gem_root)
            verify_enrolled_controls!(contract: contract)
            gate = ValidatedContractTrial.eligible_contract(contracts: [contract], root: @root)
            value = inputs.merge(package: File.basename(package), package_sha256: Digest::SHA256.file(contract[:manifest_path]).hexdigest)
            return value.merge(status: :ready, validation_receipt_id: gate.dig(:receipt, :receipt_id)) if gate[:success]

            value.merge(status: :awaiting_preparation, reason: gate.dig(:rejected, 0, :reason) || gate[:reason],
                        diagnostics: gate.dig(:rejected, 0, :diagnostics))
          end

          # A valid AST edit in an author's workspace may still be outside the
          # live proposer's grant. Require the very same scope and source bytes
          # for both private controls before the scheduler can spend a call.
          def verify_enrolled_controls!(contract:)
            policy = SuccessorEnrollment.for_contract(contract: contract, configured: { enabled: true, autonomous_build: true }, root: @root)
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
                next if result[:success] && result[:sources] != sources && CandidateRepairScope.new.allowed?(
                  sources: sources, candidate: result[:sources], edits: [edit], scope: scope
                )

                raise ArgumentError, "#{role} #{kind} control is outside the enrolled repair scope"
              end
            end
          end

          def freeze_package(entry:, material:, weakness:, revision:, fingerprint:)
            manifest = json_load(json_dump(material.fetch(:manifest)))
            raise ArgumentError, 'template feature set mismatch' unless manifest[:feature_set] == entry[:feature_set]
            raise ArgumentError, 'template preparation identity mismatch' unless manifest.dig(:preparation, :template_id) == entry[:id]

            expected_trial = "growth-prepared-#{weakness[:id]}-#{fingerprint[0, 16]}"
            raise ArgumentError, 'template trial identity mismatch' unless manifest[:trial_id] == expected_trial
            raise ArgumentError, 'proposer cannot author a contract' unless manifest[:proposer_policy] ==
                                                                            { may_author: false, may_alter: false, may_select: false }

            feature = entry.fetch(:features).fetch('context')
            manifest[:weakness] = manifest.fetch(:weakness).merge(feature.slice(:owner, :method, :path), id: weakness[:id],
                                                                 base_revision: revision, evidence: { observation_sha256: digest(value: weakness) })
            manifest[:trial_id] = "growth-prepared-#{weakness[:id]}-#{fingerprint[0, 16]}"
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

          def registered_contract(record:)
            entry = catalog.find { |candidate| candidate[:id] == record[:template_id] && candidate[:feature_set] == record[:feature_set] }
            return unless entry && template_digest(entry: entry) == record[:template_source_sha256]

            manifest = verified_manifest_path(record: record)
            return unless manifest

            contract = ValidatedContractTrial.registered_contract(manifest_path: manifest, gem_root: @gem_root)
            return unless contract[:weakness_id] == record[:weakness_id] && contract[:feature_set] == record[:feature_set] &&
                          contract.dig(:manifest, :preparation, :template_id) == entry[:id]

            receipt = ValidatedContractTrial.validation_receipt(contract: contract, root: @root)
            contract if receipt && receipt[:receipt_id] == record[:validation_receipt_id]
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError, KeyError, TypeError, ApprovedSourceSet::Rejected => e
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
            digest(value: { source: Digest::SHA256.file(path).hexdigest, definition: definition })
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

          def read_record(path:)
            return unless File.file?(path) && File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW) do |file|
              next unless file.stat.file? && file.stat.nlink == 1

              value = json_load(file.read)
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

            handle_exception(e, level: :debug, operation: :resume_contract_preparation)
            nil
          end

          def digest(value:)
            ApprovedSourceSet.canonical_digest(value: value)
          end
        end
      end
    end
  end
end
