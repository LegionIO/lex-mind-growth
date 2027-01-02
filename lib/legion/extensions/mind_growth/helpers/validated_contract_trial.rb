# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/settings/helper'

require 'legion/extensions/mind_growth/contract'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Registry-driven execution of validated contracts. When the enrolled
        # trial is terminally held, the reactor selects a registered weakness
        # from the contract registry, gates it on an independent validation
        # receipt and on the parent still matching the contract's base
        # revision, binds a fresh trial workspace, and derives the execution
        # job in-process. Reader candidates, the reader scheduler and the
        # settings are never touched; a model call is spent only after every
        # gate has passed on the existing worker path.
        class ValidatedContractTrial
          include Legion::JSON::Helper
          extend Legion::JSON::Helper
          include Legion::Logging::Helper
          extend Legion::Settings::Helper

          CONTROLS = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::CONTROLS
          GEM_ROOT = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::ROOT
          RECEIPT_SCHEMA_VERSION = 1
          TRIAL_BINDING_SCHEMA_VERSION = 1
          VALIDATION_SPEC = 'spec/legion/extensions/mind_growth/contract/validation_spec.rb'

          # Control probes for the growth-v2-709fbb0e391b39d4 package, copied
          # verbatim from the independent author's validation spec
          # (VALIDATION_SPEC, commit d0d7aa2). The A spec in the package
          # grades every candidate; the probes only drive the native editor.
          # The spec file's sha is pinned in every receipt produced from them.
          KNOWN_GOOD_CONTROL = { line: 169, original: 'by_status = proposal_stats[:stats][:by_status]',
                                 code: 'by_status = proposal_stats[:stats][:by_status].then { |t| t.merge(pending: t.fetch(:evaluating, 0)) }' }.freeze
          WRONG_CONTROL = { line: 169, original: 'by_status = proposal_stats[:stats][:by_status]',
                            code: 'by_status = { pending: 0, approved: 0, rejected: 0, expired: 0 }' }.freeze

          # Every contract package registered in the growth controls root, in
          # a stable deterministic order (feature set, then weakness id). A
          # package that does not verify against its own digest pins is not
          # registered.
          def self.registered_contracts(controls: CONTROLS, gem_root: GEM_ROOT)
            controls_root = File.realpath(controls)
            contracts = Dir.glob(File.join(controls_root, 'growth-*/manifest.json')).filter_map do |manifest_path|
              registered_contract(manifest_path: manifest_path, gem_root: gem_root)
            rescue Legion::JSON::ParseError, IOError, SystemCallError, KeyError, TypeError, ArgumentError,
                   Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
              new.handle_exception(e, level: :warn, operation: :read_contract_registry)
              nil
            end
            contracts.sort_by { |c| [c[:feature_set], c[:weakness_id]] }
          end

          # The highest-ranked registered contract that passes both gates:
          # an independent validation receipt (produced once,
          # deterministically, without a model call) and a parent that still
          # matches the contract's pinned base revision.
          def self.eligible_contract(contracts:, root:, validator: nil)
            validator ||= Legion::Extensions::MindGrowth::Contract::Validation.new
            rejected = []
            contracts.each do |contract|
              gate = gate_contract(contract: contract, root: root, validator: validator)
              return gate.merge(contract: contract) if gate[:success]

              rejected << { trial_id: contract[:trial_id], weakness_id: contract[:weakness_id], reason: gate[:reason],
                            diagnostics: gate[:diagnostics] }
            end

            { success: false, reason: :no_eligible_contract, rejected: rejected }
          end

          def self.gate_contract(contract:, root:, validator:)
            return { success: false, reason: :stale_parent } unless parent_matches?(contract: contract)

            receipt = ensure_validation_receipt(contract: contract, root: root, validator: validator)
            return { success: false, reason: receipt[:reason] } unless receipt[:success]

            { success: true, receipt: receipt[:receipt], receipt_existing: receipt[:existing] }
          end

          # The validation receipt is create-once under the run root. A
          # missing receipt is produced now: the fault is reproduced on the
          # untouched parent, a known-good control is repaired through the
          # native statement editor, and a deliberately wrong control is
          # rejected. No model call is part of production.
          def self.ensure_validation_receipt(contract:, root:, validator:)
            path = receipt_path(root: root, weakness_id: contract[:weakness_id])
            existing = read_receipt(path: path, contract: contract)
            return { success: true, receipt: existing, existing: true } if existing
            return { success: false, reason: :validation_receipt_conflict } if attempted_trial?(root: root, contract: contract)

            produced = produce_validation_receipt(contract: contract, validator: validator)
            return { success: false, reason: produced[:reason], diagnostics: produced[:diagnostics] } unless produced[:success]

            begin
              File.open(path, 'wx', 0o600) { |file| file.write(json_dump(produced[:receipt])) }
            rescue Errno::EEXIST => e
              new.handle_exception(e, level: :warn, operation: :write_validation_receipt)
              raced = read_receipt(path: path, contract: contract)
              return { success: true, receipt: raced, existing: true } if raced

              # The existing receipt is stale against the current contract
              # (the package changed under a frozen-fixture trial): invalidate
              # it create-once style and write the fresh receipt.
              File.rename(path, "#{path}.stale.#{Time.now.to_i}")
              File.open(path, 'wx', 0o600) { |file| file.write(json_dump(produced[:receipt])) }
            end

            { success: true, receipt: produced[:receipt], existing: false }
          end

          def self.attempted_trial?(root:, contract:)
            directory = File.join(File.dirname(File.realpath(root)), "validated-#{contract[:weakness_id]}")
            File.directory?(directory) && Dir.each_child(directory).any? { |name| name.start_with?('repair-', 'verification-') }
          end

          def self.produce_validation_receipt(contract:, validator:)
            return produce_preparation_receipt(contract: contract) if contract[:manifest].key?(:preparation)

            weakness = contract[:weakness]
            package = contract[:package_path]
            control = contract[:manifest].fetch(contract[:role].to_sym)
            return { success: false, reason: :control_source_unavailable } unless validation_inputs_available?(contract: contract)

            parent_bytes = parent_source_bytes(contract: contract, path: weakness[:path])
            return { success: false, reason: :pinned_parent_unavailable } unless parent_bytes

            a_spec = File.binread(File.join(package, control[:spec_file][:path]))
            scope = json_load(File.binread(File.join(package, control[:scope_file][:path])))

            controls = package_controls(contract: contract)
            return { success: false, reason: :invalid_package_controls } unless controls

            baseline = validator.baseline(a_spec: a_spec, parent_bytes: parent_bytes, gem_root: contract[:gem_root])
            return { success: false, reason: :fault_not_reproduced, diagnostics: baseline[:diagnostics] } unless baseline[:status] == :reproduced

            known_good = validator.repair(a_spec: a_spec, parent_bytes: parent_bytes, gem_root: contract[:gem_root],
                                          scope: scope, control: controls[:known_good])
            return { success: false, reason: :known_good_control_failed, diagnostics: known_good[:diagnostics] } unless known_good[:status] == :repaired

            wrong = validator.repair(a_spec: a_spec, parent_bytes: parent_bytes, gem_root: contract[:gem_root],
                                     scope: scope, control: controls[:wrong])
            return { success: false, reason: :wrong_control_not_rejected, diagnostics: wrong[:diagnostics] } unless wrong[:status] == :rejected

            receipt = { schema_version:        RECEIPT_SCHEMA_VERSION,
                        trial_id:              contract[:trial_id],
                        feature_set:           contract[:feature_set],
                        weakness:              weakness.slice(:id, :label, :owner, :method, :path, :base_revision),
                        package_sha256:        Digest::SHA256.hexdigest(File.binread(File.join(package, 'manifest.json'))),
                        validation:            { baseline:           { status: baseline[:status], exit_code: baseline[:exit_code] },
                                                 known_good_control: { status:           known_good[:status],
                                                                       candidate_sha256: known_good[:candidate_sha256] },
                                                 wrong_control:      { status: wrong[:status] } },
                        parent:                { base_revision: weakness[:base_revision],
                                                 source_shas:   parent_source_shas(contract: contract) },
                        control_source_sha256: controls.fetch(:source_sha256),
                        generated_at:          Time.now.to_i }
            receipt[:receipt_id] = Digest::SHA256.hexdigest(json_dump(receipt.except(:receipt_id)))
            { success: true, receipt: receipt }
          end

          def self.produce_preparation_receipt(contract:)
            require 'legion/extensions/mind_growth/contract/preparation_validation'
            result = Legion::Extensions::MindGrowth::Contract::PreparationValidation.new.validate(contract: contract)
            return result unless result[:success]

            receipt = { schema_version: RECEIPT_SCHEMA_VERSION, preparation_schema: 1,
                        trial_id: contract[:trial_id], feature_set: contract[:feature_set],
                        weakness: contract[:weakness].slice(:id, :label, :owner, :method, :path, :base_revision),
                        package_sha256: Digest::SHA256.file(contract[:manifest_path]).hexdigest,
                        validation: result.fetch(:validation),
                        parent: { base_revision: contract.dig(:weakness, :base_revision), source_shas: parent_source_shas(contract: contract) },
                        generated_at: Time.now.to_i }
            receipt[:receipt_id] = Digest::SHA256.hexdigest(json_dump(receipt))
            { success: true, receipt: receipt }
          end

          # Package controls are validated against their own pin when read.
          def self.validation_inputs_available?(contract:)
            weakness = contract[:weakness]
            package = contract[:package_path]
            control = contract[:manifest].fetch(contract[:role].to_sym)
            spec_input = control[:spec_file]
            scope_input = control[:scope_file]
            return false unless spec_input.is_a?(Hash) && scope_input.is_a?(Hash)

            [File.join(contract[:gem_root], weakness[:path]),
             File.join(package, 'manifest.json'),
             File.join(package, spec_input[:path]),
             File.join(package, scope_input[:path])].all? { |path| File.file?(path) }
          end

          # The parent is the gem source root. A contract is only executable
          # while every pinned input file still carries its contract bytes;
          # otherwise the contract is stale and no call may be spent.
          def self.parent_source_shas(contract:)
            rows = contract.dig(:manifest, :input_comparison, :source_files)
            return {} unless rows.is_a?(Array) && !rows.empty?

            rows.to_h { |row| [row[:path], row[:sha256]] }
          end

          def self.parent_matches?(contract:)
            shas = parent_source_shas(contract: contract)
            return false if shas.empty?

            shas.all? do |path, expected|
              source = parent_source_bytes(contract: contract, path: path)
              source && Digest::SHA256.hexdigest(source) == expected
            end
          end

          # Read the known-good and wrong controls from the package's pinned
          # controls_file. Only the original governance contract predates it.
          def self.package_controls(contract:)
            control = contract[:manifest].fetch(contract[:role].to_sym)
            unless control.key?(:controls_file)
              return unless contract[:feature_set] == 'mind_growth_context_v2'

              return { known_good: KNOWN_GOOD_CONTROL, wrong: WRONG_CONTROL,
                       source_sha256: Digest::SHA256.file(File.join(GEM_ROOT, VALIDATION_SPEC)).hexdigest }
            end

            package = contract.fetch(:package_path)
            pin = control_pin(file: control[:controls_file], package: package)
            bytes = File.binread(pin[:path])
            return unless Digest::SHA256.hexdigest(bytes) == pin[:sha256]

            parsed = json_load(bytes)
            return unless parsed.is_a?(Hash)

            good = parsed[:good]
            wrong = parsed[:wrong]
            return unless valid_control_entry?(entry: good) && valid_control_entry?(entry: wrong)

            { known_good: good.slice(:line, :original, :code), wrong: wrong.slice(:line, :original, :code), source_sha256: pin[:sha256] }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError => e
            new.handle_exception(e, level: :warn, operation: :read_package_controls)
            nil
          end

          def self.valid_control_entry?(entry:)
            entry.is_a?(Hash) && entry[:line].is_a?(Integer) && entry[:line].positive? &&
              entry[:original].is_a?(String) && !entry[:original].empty? &&
              entry[:code].is_a?(String)
          end

          def self.receipt_path(root:, weakness_id:)
            File.join(root, "growth-contract-validation-#{weakness_id}.json")
          end

          def self.validation_receipt(contract:, root:)
            read_receipt(path: receipt_path(root: root, weakness_id: contract.fetch(:weakness_id)), contract: contract)
          end

          def self.read_receipt(path:, contract:)
            return unless contract.is_a?(Hash) && contract[:manifest].is_a?(Hash)
            return unless File.file?(path) && File.realpath(path) == path

            receipt = json_load(File.binread(path))
            return unless receipt_binding?(receipt: receipt, contract: contract)

            return receipt if contract[:manifest].key?(:preparation) && prepared_receipt_valid?(receipt: receipt)
            return if contract[:manifest].key?(:preparation)
            return unless receipt[:validation] in { baseline: { status: 'reproduced' }, known_good_control: { status: 'repaired' },
                                                   wrong_control: { status: 'rejected' } }

            controls = package_controls(contract: contract)
            receipt if controls && receipt[:control_source_sha256] == controls[:source_sha256]
          rescue Legion::JSON::ParseError, IOError, SystemCallError, KeyError, TypeError => e
            new.handle_exception(e, level: :warn, operation: :read_contract_validation_receipt)
            nil
          end

          def self.receipt_binding?(receipt:, contract:)
            receipt.is_a?(Hash) && receipt[:schema_version] == RECEIPT_SCHEMA_VERSION && receipt[:receipt_id].is_a?(String) &&
              Digest::SHA256.hexdigest(json_dump(receipt.except(:receipt_id))) == receipt[:receipt_id] &&
              receipt[:trial_id] == contract[:trial_id] && receipt[:weakness].is_a?(Hash) &&
              receipt[:weakness][:id] == contract[:weakness_id] &&
              receipt[:package_sha256] == Digest::SHA256.file(contract[:manifest_path]).hexdigest
          end

          def self.prepared_receipt_valid?(receipt:)
            return false unless receipt[:preparation_schema] == 1 && receipt.dig(:validation, :causal, :status) == 'established'

            %i[context feedback].all? do |role|
              receipt.dig(:validation, role) in { baseline: { status: 'reproduced' }, known_good_control: { status: 'repaired' },
                                                wrong_control: { status: 'rejected' } }
            end
          end

          # Bind the contract to a separate trial workspace next to the held
          # trial's run root. The binding is create-once: a restart reuses
          # the same workspace, and a mismatched binding is never rebound.
          def self.bind_trial(contract:, run_root:)
            trial_root = File.join(File.dirname(File.realpath(run_root)), "validated-#{contract[:weakness_id]}")
            FileUtils.mkdir_p(trial_root, mode: 0o700)
            path = File.join(trial_root, 'trial-binding.json')

            if File.file?(path)
              binding = json_load(File.binread(path))
              structural = binding.is_a?(Hash) && binding[:schema_version] == TRIAL_BINDING_SCHEMA_VERSION &&
                           binding[:binding_id].is_a?(String) &&
                           Digest::SHA256.hexdigest(json_dump(binding.except(:binding_id))) == binding[:binding_id] &&
                           binding[:weakness_id] == contract[:weakness_id]
              return { success: false, reason: :trial_binding_mismatch, path: trial_root } unless structural

              if binding[:package_sha256] == Digest::SHA256.hexdigest(File.binread(contract[:manifest_path]))
                return { success: true, path: trial_root, binding: binding, existing: true }
              end

              # Only an unused binding can be superseded. Moving an active
              # workspace would also move its reservation and attempt history.
              if Dir.each_child(trial_root).any? { |name| name != 'trial-binding.json' }
                return { success: false, reason: :trial_binding_mismatch, path: trial_root }
              end

              File.rename(trial_root, "#{trial_root}.stale.#{Time.now.to_i}")
              FileUtils.mkdir_p(trial_root, mode: 0o700)
            end

            binding = { schema_version: TRIAL_BINDING_SCHEMA_VERSION,
                        trial_id:       contract[:trial_id],
                        weakness_id:    contract[:weakness_id],
                        feature_set:    contract[:feature_set],
                        package_sha256: Digest::SHA256.hexdigest(File.binread(contract[:manifest_path])),
                        base_revision:  contract.dig(:weakness, :base_revision),
                        created_at:     Time.now.to_i }
            binding[:binding_id] = Digest::SHA256.hexdigest(json_dump(binding.except(:binding_id)))
            File.open(path, 'wx', 0o600) { |file| file.write(json_dump(binding)) }
            { success: true, path: trial_root, binding: binding, existing: false }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, KeyError, TypeError => e
            new.handle_exception(e, level: :warn, operation: :bind_validated_trial)
            { success: false, reason: :trial_binding_unavailable }
          end

          # Build the execution job for the contract in-process, mirroring
          # the enrolled job layout. Settings are never read for identity
          # material: the route, limits, controls and trial id come from the
          # contract manifest; only the enrolled sampling defaults are
          # inherited.
          def self.derive_job(contract:, sampling: nil, input_action: 'dispatch')
            raise ArgumentError, 'unknown input action' unless %w[dispatch preview].include?(input_action)

            features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: contract[:feature_set])
            role = contract[:role]
            target = target(contract: contract, role: role, feature: features.fetch(role))
            repair = { enabled: true, scope: target[:repair], provider: contract.dig(:route, :provider),
                       instance: contract.dig(:route, :instance), model: contract.dig(:route, :model),
                       seed: nil, temperature: sampling.is_a?(Hash) ? sampling[:temperature] : nil,
                       top_p: sampling.is_a?(Hash) ? sampling[:top_p] : nil }
            repair[:temperature] = 0.0 if repair[:temperature].nil?
            repair[:top_p] = 1.0 if repair[:top_p].nil?

            { canary: target[:canary], local_verification: { request: target[:request], repair: repair,
                                                             enabled: true, input_action: input_action } }
          end

          def self.registered_contract(manifest_path:, gem_root:, source_root: nil, **)
            package = File.dirname(manifest_path)
            checked = Legion::Extensions::MindGrowth::Contract::Author.verify_digests(root: package)
            raise ArgumentError, "contract package digests do not verify: #{checked[:errors]}" unless checked[:success]

            manifest = checked[:manifest]
            role = resolve_contract_role(manifest: manifest)
            validate_contract_pins!(manifest: manifest)
            source_root = if source_root
                            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.source_root(
                              feature_set: manifest.fetch(:feature_set), fallback: gem_root, project_root: source_root
                            )
                          else
                            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.source_root(
                              feature_set: manifest.fetch(:feature_set), fallback: gem_root
                            )
                          end
            if manifest.key?(:retained_parent)
              require 'legion/extensions/mind_growth/helpers/retained_repair_use'
              source_root = Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.source_root(
                descriptor: manifest[:retained_parent], feature_set: manifest[:feature_set], current: false
              )
              raise ArgumentError, 'retained contract source is unavailable' unless source_root
            end

            { feature_set: manifest.fetch(:feature_set), role: role, trial_id: manifest[:trial_id],
              weakness: manifest.fetch(:weakness), weakness_id: manifest.fetch(:weakness).fetch(:id),
              package_path: package, manifest_path: manifest_path, manifest: manifest,
              route: manifest.fetch(:route), limits: manifest.fetch(:limits),
              gem_root: File.realpath(source_root) }
          end

          def self.resolve_contract_role(manifest:)
            weakness = manifest.fetch(:weakness)
            feature_set = manifest.fetch(:feature_set)
            features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: feature_set)
            role = features.find do |_, entry|
              entry[:owner] == weakness[:owner] && entry[:method] == weakness[:method] && entry[:path] == weakness[:path]
            end&.first
            raise ArgumentError, 'contract weakness is not a registered feature' unless role

            role
          end

          def self.validate_contract_pins!(manifest:)
            validate_contract_identity!(manifest: manifest)
            validate_contract_route!(route: manifest.fetch(:route), policy: manifest[:route_policy])
            validate_contract_limits!(limits: manifest.fetch(:limits))
            validate_contract_controls!(manifest: manifest)
          end

          def self.validate_contract_identity!(manifest:)
            weakness = manifest.fetch(:weakness)
            unless manifest[:schema_version] == Legion::Extensions::MindGrowth::Contract::Author::SCHEMA_VERSION &&
                   manifest[:trial_id].is_a?(String) &&
                   manifest[:trial_id].match?(Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::IDENTIFIER) &&
                   %i[id label owner method path base_revision].all? { |key| weakness[key].is_a?(String) } &&
                   weakness[:base_revision].match?(/\A[a-f0-9]{40}\z/)
              raise ArgumentError, 'contract manifest is missing pinned fields'
            end
          end

          def self.validate_contract_route!(route:, policy:)
            return if Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.pinned_route?(route: route, policy: policy)

            raise ArgumentError, 'contract route must pin a provider, instance and model under its frozen policy'
          end

          def self.validate_contract_limits!(limits:)
            return if limits.is_a?(Hash) && limits.fetch(:max_revisions, 1).eql?(1)

            raise ArgumentError, 'contract limits must pin one revision'
          end

          def self.validate_contract_controls!(manifest:)
            control = manifest.fetch(resolve_contract_role(manifest: manifest).to_sym)
            raise ArgumentError, 'contract is missing frozen A controls' unless control.is_a?(Hash) &&
                                                                                control[:spec_file].is_a?(Hash) &&
                                                                                control[:scope_file].is_a?(Hash)
          end

          def self.target(contract:, role:, feature:)
            weakness = contract[:weakness]
            unless feature[:owner] == weakness[:owner] && feature[:method] == weakness[:method] &&
                   feature[:path] == weakness[:path]
              raise ArgumentError, 'contract weakness does not match its registered feature'
            end

            control = contract[:manifest].fetch(role.to_sym)
            request = baseline_request(role: role, control: control, path: feature[:path],
                                       trial_id: contract[:trial_id], gem_root: contract[:gem_root],
                                       package: contract[:package_path])
            canary = json_load(File.binread(request[:scope_path]))
            source = parent_source_bytes(contract: contract, path: feature[:path])
            raise ArgumentError, 'pinned parent source is unavailable' unless source

            validate_target!(role: role, request: request, canary: canary, source: source,
                             repository: Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.repository(feature_set: contract[:feature_set]))

            scope = repair_scope(feature: feature, canary: canary, source: source)
            points = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new.descriptors(
              sources: { feature[:path] => source }, scope: scope
            )
            raise ArgumentError, "invalid #{role} statement bounds" unless points

            region = points.first.fetch(:region)
            span = region.slice(:first_line, :last_line)
            permission = control.fetch(:structural_symbol_keys, true)
            raise ArgumentError, 'invalid structural symbol grant' unless [true, false].include?(permission)

            scope[:local_context] = { span: span, structural_symbol_keys: permission }
            if role == 'context'
              request[:task_context] = scope.slice(:path, :source_sha256).merge(
                selector: scope[:statements].first, span: span,
                excerpt_sha256: Digest::SHA256.hexdigest(region[:before])
              )
              verify_dependencies!(request: request, contract: contract)
            end

            { canary: canary, request: request, repair: scope }
          end

          def self.baseline_request(role:, control:, path:, trial_id:, gem_root:, package:)
            request = { mode: 'baseline', source_layout: 'canonical', source_root: gem_root, path: path,
                        trial_id: trial_id, run_id: role }
            inputs = { scope: :scope_file, spec: :spec_file, prelude: :prelude_file, suite: :mapping_file }
            inputs[:verification_dependencies] = :verification_dependencies_file if role == 'context'
            inputs.each do |name, key|
              pin = control_pin(file: control.fetch(key), package: package)
              request[:"#{name}_path"] = pin[:path]
              request[:"#{name}_sha256"] = pin[:sha256]
            end
            request
          end

          def self.control_pin(file:, package:)
            raise ArgumentError, 'invalid contract control' unless file.is_a?(Hash) && file[:path].is_a?(String) &&
                                                                   file[:sha256].is_a?(String)

            package_root = File.realpath(package)
            path = File.realpath(File.expand_path(file[:path], package_root))
            unless path.start_with?("#{package_root}/") && File.file?(path) &&
                   Digest::SHA256.file(path).hexdigest == file[:sha256]
              raise ArgumentError, "invalid contract control #{file[:path]}"
            end

            file.merge(path: path)
          end

          def self.parent_source_bytes(contract:, path:)
            source_files = Array(contract.dig(:manifest, :input_comparison, :source_files))
            expected = source_files.find { |row| row.is_a?(Hash) && row[:path] == path }
            return File.binread(File.join(contract[:gem_root], path)) unless expected

            artifact = Array(contract.dig(:manifest, :historical_parent_files)).find do |row|
              row.is_a?(Hash) && row[:source_path] == path
            end
            return File.binread(File.join(contract[:gem_root], path)) unless artifact
            return unless artifact.is_a?(Hash) && artifact[:sha256] == expected[:sha256]

            artifact_path = Legion::Extensions::MindGrowth::Contract::Author.package_file(
              root: contract.fetch(:package_path), path: artifact[:path]
            )
            bytes = File.binread(artifact_path)
            bytes if Digest::SHA256.hexdigest(bytes) == expected[:sha256]
          rescue Legion::Extensions::MindGrowth::Contract::Author::Incomplete, IOError, SystemCallError => e
            new.handle_exception(e, level: :warn, operation: :read_historical_parent_source, path: path)
            nil
          end

          def self.validate_target!(role:, request:, canary:, source:, repository:, **)
            sha = Digest::SHA256.hexdigest(source)
            unless (canary in { source: 'operator', repository: ^repository,
                                base_revision: /\A[a-f0-9]{40}\z/, objective: String }) &&
                   !canary[:objective].strip.empty? && canary[:files] == [{ path: request[:path], sha256: sha }] &&
                   !canary.key?(:asset)
              raise ArgumentError, "#{role} scope does not pin the active repository target"
            end
            if role == 'feedback' && canary[:comparison] != 'static_public_interface'
              raise ArgumentError, 'the feedback scope must retain the caller parameter projection'
            end

            mapping = json_load(File.binread(request[:suite_path]))
            unless mapping.values_at(:source_sha256, :spec_sha256, :prelude_sha256) ==
                   [sha, request[:spec_sha256], request[:prelude_sha256]]
              raise ArgumentError, "#{role} mapping does not match the frozen inputs"
            end
          end

          def self.repair_scope(feature:, canary:, source:)
            line = canary.dig(:target, :line)
            raise ArgumentError, 'contract scope must pin the target statement line' unless line.is_a?(Integer) && line.positive?

            allowed = Array(canary[:allowed_statement_lines])
            raise ArgumentError, 'contract scope line is outside the allowed statements' unless allowed.empty? || allowed.include?(line)

            lines = source.lines
            statements = [{ method: feature[:method], line: line,
                            sha256: Digest::SHA256.hexdigest(lines.fetch(line - 1).strip) }]
            { path: feature[:path], source_sha256: Digest::SHA256.hexdigest(source),
              statements: statements, task: canary[:objective] }
          end

          def self.verify_dependencies!(request:, contract:)
            dependency = json_load(File.binread(request[:verification_dependencies_path]))
            rows = dependency.is_a?(Hash) ? dependency[:readonly_sources] : nil
            raise ArgumentError, 'context dependency is malformed' unless dependency.is_a?(Hash) &&
                                                                          dependency[:schema_version] == 1 &&
                                                                          rows.is_a?(Array)

            rows.each do |row|
              raise ArgumentError, 'context dependency is malformed' unless row.is_a?(Hash) &&
                                                                            row[:path].is_a?(String) &&
                                                                            row[:sha256].is_a?(String)

              bytes = parent_source_bytes(contract: contract, path: row[:path])
              raise ArgumentError, 'context dependency does not match baseline' unless
                bytes && Digest::SHA256.hexdigest(bytes) == row[:sha256] && row[:source] == bytes
            end

            true
          rescue SystemCallError => e
            raise ArgumentError, "context dependency unavailable: #{e.message}"
          end

          BASELINE_RECORD = 'validated-baseline.json'

          # Cold episode workers recover identity from the pinned native package,
          # not from a second caller-authored contract or an inherited B result.
          def self.run_enrolled_baseline(request:, **)
            enrollment = settings.dig(:local_verification, :enrollment)
            resolved = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.resolve_package(
              trial_id: enrollment.fetch(:trial_id), enrollment: enrollment
            )
            contract = resolved.fetch(:manifest).slice(:trial_id, :weakness).merge(trial_root: settings[:base_path])
            run_baseline(contract: contract, request: request)
          end

          # Gate controls prove the package is eligible, not what Eval measured.
          # The native verifier owns both the measurement and the immutable
          # archive. A marker only pins its ID; replay must never run the child.
          def self.run_baseline(contract:, request:, **)
            root = contract.fetch(:trial_root)
            return baseline_refused(reason: :invalid_validated_baseline) unless baseline_request_matches?(contract: contract, request: request)

            episode_id = baseline_episode_id(root: root, request: request)
            path = baseline_marker_path(root: root, episode_id: episode_id)
            if File.exist?(path) || File.symlink?(path)
              recorded_id = baseline_record_id(root: root, request: request)
              return baseline_refused(reason: :invalid_validated_baseline) unless recorded_id
            elsif baseline_attempted?(root: root, request: request, episode_id: episode_id)
              return baseline_refused(reason: :missing_validated_baseline)
            end

            result = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verify(
              request: request, canary: nil, read_only: !recorded_id.nil?
            )
            return result unless result[:success]
            return baseline_refused(reason: :fault_not_reproduced) unless result[:status] == :baseline_recorded && result[:assessment_status] == :failed

            if recorded_id
              return baseline_refused(reason: :stale_validated_baseline) unless result[:replayed] && result[:evaluation_id] == recorded_id

              return result
            end

            marker = { record_id: result.fetch(:evaluation_id), assessed: true, written_at: Time.now.to_i }
            marker[:episode_id] = episode_id if episode_id
            marker[:marker_id] = Digest::SHA256.hexdigest(json_dump(marker))
            File.open(path, 'wx', 0o400) { |file| file.write(json_dump(marker)) }
            result.merge(replayed: false)
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError, KeyError, TypeError => e
            new.handle_exception(e, level: :warn, operation: :run_validated_baseline)
            baseline_refused(reason: :invalid_validated_baseline)
          end

          def self.baseline_request_matches?(contract:, request:)
            request.is_a?(Hash) && request[:mode] == 'baseline' && request[:source_layout] == 'canonical' &&
              request[:trial_id] == contract[:trial_id] && request[:path] == contract.dig(:weakness, :path) &&
              settings[:base_path] == contract[:trial_root]
          end

          def self.baseline_record_id(root:, request: nil)
            episode_id = baseline_episode_id(root: root, request: request)
            path = baseline_marker_path(root: root, episode_id: episode_id)
            return unless File.file?(path) && File.realpath(path) == path

            marker = json_load(File.binread(path))
            return unless marker.is_a?(Hash) && marker[:assessed] == true && marker[:record_id].is_a?(String) &&
                          marker[:record_id].match?(/\A[a-f0-9]{64}\z/) &&
                          Digest::SHA256.hexdigest(json_dump(marker.except(:marker_id))) == marker[:marker_id]
            return unless marker[:episode_id] == episode_id

            marker[:record_id]
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError, KeyError, TypeError => e
            new.handle_exception(e, level: :warn, operation: :read_validated_baseline)
            nil
          end

          # Initial and historical jobs retain their existing dispatch path.
          # A continuation must earn its own identity before a caller can even
          # look for consumption; the predecessor's dispatch is never its proof.
          def self.repair_dispatch_path(root:, request:)
            episode_id = baseline_episode_id(root: root, request: request)
            File.join(root, episode_id ? "repair-dispatched-#{episode_id}.json" : 'repair-dispatched.json')
          end

          def self.baseline_marker_path(root:, episode_id:)
            File.join(root, episode_id ? "validated-baseline-#{episode_id}.json" : BASELINE_RECORD)
          end

          def self.baseline_attempted?(root:, request:, episode_id:)
            return Dir.each_child(root).any? { |name| name.start_with?('repair-', 'verification-', 'successor-', "#{BASELINE_RECORD}.") } unless episode_id

            dispatch = File.join(root, "repair-dispatched-#{episode_id}.json")
            return true if File.exist?(dispatch) || File.symlink?(dispatch)

            Dir.glob(File.join(root, 'evaluation-*.json')).any? do |path|
              read_episode_evidence(path: path)&.dig(:binding, :request) == request
            end
          end

          # The native reader authenticates the rejection and its original
          # measured parent. Neither a supplied run_id nor a mutable episode
          # marker can introduce new work without that complete chain.
          def self.baseline_episode_id(root:, request:)
            return unless request.is_a?(Hash) && request.key?(:rejected_history)

            enrollment = settings.dig(:local_verification, :enrollment)
            raise ArgumentError, 'invalid continuation enrollment' unless enrollment.is_a?(Hash) && settings[:base_path] == root &&
                                                                          settings.dig(:local_verification, :request) == request

            resolved = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.resolve_package(
              trial_id: request.fetch(:trial_id), enrollment: enrollment
            )
            manifest = resolved.fetch(:manifest)
            allowance = manifest.dig(:limits, :max_recovery_attempts)
            unless manifest[:trial_id] == request[:trial_id] && allowance.is_a?(Integer) && allowance.positive? &&
                   settings.dig(:canary_limits, :max_recovery_attempts) == allowance
              raise ArgumentError, 'continuation recovery is not enrolled'
            end

            reference = continuation_reference(root: root, request: request)
            original_id = baseline_record_id(root: root)
            raise ArgumentError, 'missing original continuation baseline' unless original_id

            reader = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
            original = reader.execution_evidence(kind: 'evaluation', id: original_id)
            rejected = reader.execution_evidence(**reference.slice(:kind, :id))
            record = read_episode_evidence(path: File.join(root, "verification-record-#{reference[:id]}.json"))
            unless continuation_predecessor?(request: request, original: original, rejected: rejected, record: record, reference: reference)
              raise ArgumentError, 'invalid continuation predecessor'
            end

            identity = { reference: reference, original: original.slice(:id, :record_sha256),
                         package_sha256: Digest::SHA256.file(File.join(resolved.fetch(:package_root), 'manifest.json')).hexdigest }
            Digest::SHA256.hexdigest(json_dump(identity))
          end

          def self.continuation_reference(root:, request:)
            marker_path = File.join(root, Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::EPISODE_MARKER)
            marker = read_episode_evidence(path: marker_path)
            reference = request[:rejected_history]
            unless reference.is_a?(Hash) && reference.keys.sort == %i[id kind record_sha256] && reference[:kind] == 'verification' &&
                   reference.values_at(:id, :record_sha256).all? { |value| value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/) } &&
                   marker == { reference: reference, request: request } && request[:run_id] == "a-#{reference[:id]}"
              raise ArgumentError, 'invalid continuation episode'
            end

            reference
          end
          private_class_method :continuation_reference

          def self.continuation_predecessor?(request:, original:, rejected:, record:, reference:)
            return false unless original.is_a?(Hash) && rejected.is_a?(Hash) && record.is_a?(Hash)
            return false unless original[:classification] == 'independent_baseline' && original[:request].is_a?(Hash) &&
                                !original[:request].key?(:rejected_history) &&
                                request == original[:request].merge(run_id: "a-#{reference[:id]}", rejected_history: reference)
            return false unless rejected[:record_sha256] == reference[:record_sha256] && rejected[:request] == original[:request] &&
                                record[:verification_id] == reference[:id] &&
                                Digest::SHA256.hexdigest(json_dump(record.except(:verification_id))) == reference[:id] &&
                                Digest::SHA256.hexdigest(json_dump(record)) == reference[:record_sha256] &&
                                record.dig(:binding, :admission, :parent) == { kind: 'evaluation', id: original[:id] }

            Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.rejected_record?(record: record)
          end

          def self.read_episode_evidence(path:)
            return unless File.file?(path) && File.realpath(path) == path

            limit = settings.fetch(:canary_limits).fetch(:input_bytes) * 8
            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              next unless file.stat.file? && file.stat.nlink == 1

              bytes = file.read(limit + 1)
              raise ArgumentError, 'oversized continuation evidence' if bytes.bytesize > limit

              value = json_load(bytes)
              value if value.is_a?(Hash)
            end
          end

          def self.baseline_refused(reason:)
            { success: false, status: :held, reason: reason, qualified: false, approved: false }
          end

          class << self
            private :resolve_contract_role, :validate_contract_pins!,
                    :validate_contract_identity!, :validate_contract_route!,
                    :validate_contract_limits!, :validate_contract_controls!,
                    :gate_contract, :produce_validation_receipt, :produce_preparation_receipt, :prepared_receipt_valid?,
                    :package_controls, :validation_inputs_available?, :attempted_trial?,
                    :valid_control_entry?, :read_receipt, :receipt_binding?,
                    :target, :baseline_request, :control_pin, :validate_target!, :repair_scope,
                    :verify_dependencies!, :parent_source_shas, :parent_source_bytes, :baseline_request_matches?, :baseline_refused
            private :baseline_marker_path, :baseline_attempted?, :baseline_episode_id, :continuation_predecessor?, :read_episode_evidence
          end
        end
      end
    end
  end
end
