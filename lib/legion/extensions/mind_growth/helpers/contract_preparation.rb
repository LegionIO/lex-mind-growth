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

          # Return at most one newly validated package per tick. Unsupported
          # higher-ranked observations are recorded once and yield to the next.
          def reconcile(candidates:, contracts:, route:, limits:, blocked_ids: [], **)
            directory = private_directory(name: RECORD_DIRECTORY)
            records = []
            known = contracts.map { |contract| contract.fetch(:weakness_id) } + blocked_ids
            File.open(File.join(directory, 'prepare.lock'), File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
              raise IOError, 'invalid preparation lock' unless lock.stat.file? && lock.stat.nlink == 1 && lock.flock(File::LOCK_EX)

              candidates.each do |weakness|
                next unless eligible_observation?(weakness: weakness) && !known.include?(weakness[:id])
                next if known_operation?(weakness: weakness, contracts: contracts)

                record = prepare(weakness: weakness, route: route, limits: limits, directory: directory)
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

          def prepare(weakness:, route:, limits:, directory:)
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

            sources = preparation_source_digests(entry: entry, root: source_root)
            inputs = observation.merge(template_id: entry.fetch(:id), feature_set: entry.fetch(:feature_set), base_revision: revision,
                                       template_source_sha256: template_digest(entry: entry), source_digests: sources)
            fingerprint = digest(value: inputs)
            path = File.join(directory, "#{weakness[:id]}-#{fingerprint}.json")
            existing = read_record(path: path)
            return existing if existing

            trial_id = "growth-prepared-#{weakness[:id]}-#{fingerprint[0, 16]}"
            feature = entry.fetch(:features).fetch('context')
            observed = { runner_class: feature[:owner], function: feature[:method], repository: entry[:repository],
                         revision: revision, source_sha256: sources.fetch(feature[:path]), evidence: weakness }
            material = entry.fetch(:builder).materialize(weakness: observed, source_root: source_root, route: route, limits: limits,
                                                         trial_id: trial_id)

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
            gate = ValidatedContractTrial.eligible_contract(contracts: [contract], root: @root)
            value = inputs.merge(package: File.basename(package), package_sha256: Digest::SHA256.file(contract[:manifest_path]).hexdigest)
            return value.merge(status: :ready, validation_receipt_id: gate.dig(:receipt, :receipt_id)) if gate[:success]

            value.merge(status: :awaiting_preparation, reason: gate.dig(:rejected, 0, :reason) || gate[:reason],
                        diagnostics: gate.dig(:rejected, 0, :diagnostics))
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
