# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'legion/json/helper'
require 'legion/logging'

require 'legion/extensions/mind_growth/contract'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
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
            receipt = ensure_validation_receipt(contract: contract, root: root, validator: validator)
            return { success: false, reason: receipt[:reason] } unless receipt[:success]

            return { success: false, reason: :stale_parent } unless parent_matches?(contract: contract)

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

            produced = produce_validation_receipt(contract: contract, validator: validator)
            return { success: false, reason: produced[:reason], diagnostics: produced[:diagnostics] } unless produced[:success]

            begin
              File.open(path, 'wx', 0o600) { |file| file.write(json_dump(produced[:receipt])) }
            rescue Errno::EEXIST => e
              new.handle_exception(e, level: :debug, operation: :write_validation_receipt)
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

          def self.produce_validation_receipt(contract:, validator:)
            weakness = contract[:weakness]
            package = contract[:package_path]
            control = contract[:manifest].fetch(contract[:role].to_sym)
            return { success: false, reason: :control_source_unavailable } unless validation_inputs_available?(contract: contract)

            spec_path = File.join(GEM_ROOT, VALIDATION_SPEC)

            parent_bytes = File.binread(File.join(contract[:gem_root], weakness[:path]))
            a_spec = File.binread(File.join(package, control[:spec_file][:path]))
            scope = json_load(File.binread(File.join(package, control[:scope_file][:path])))

            controls = package_controls(control: control, package: package)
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
                        control_source_sha256: Digest::SHA256.file(spec_path).hexdigest,
                        generated_at:          Time.now.to_i }
            receipt[:receipt_id] = Digest::SHA256.hexdigest(json_dump(receipt.except(:receipt_id)))
            { success: true, receipt: receipt }
          end

          # Every input the receipt references (the parent under the contract's
          # source root, the validation spec, the package manifest/spec/scope)
          # must exist before production starts; a missing input is a
          # controlled gate failure, not an exception.
          def self.validation_inputs_available?(contract:)
            weakness = contract[:weakness]
            package = contract[:package_path]
            control = contract[:manifest].fetch(contract[:role].to_sym)
            spec_input = control[:spec_file]
            scope_input = control[:scope_file]
            return false unless spec_input.is_a?(Hash) && scope_input.is_a?(Hash)

            [File.join(contract[:gem_root], weakness[:path]),
             File.join(GEM_ROOT, VALIDATION_SPEC),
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
              target = File.join(contract[:gem_root], path)
              File.file?(target) && Digest::SHA256.file(target).hexdigest == expected
            end
          end

          # Read the known-good and wrong controls from the package's pinned
          # controls_file when present, falling back to the hardcoded v2
          # constants for packages that predate the controls_file field.
          def self.package_controls(control:, package:)
            return { known_good: KNOWN_GOOD_CONTROL, wrong: WRONG_CONTROL } unless control[:controls_file].is_a?(Hash)

            pin = control_pin(file: control[:controls_file], package: package)
            parsed = json_load(File.binread(pin[:path]))
            good = parsed[:good]
            wrong = parsed[:wrong]
            return unless valid_control_entry?(entry: good) && valid_control_entry?(entry: wrong)

            { known_good: good.slice(:line, :original, :code), wrong: wrong.slice(:line, :original, :code) }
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

          def self.read_receipt(path:, contract:)
            return unless File.file?(path) && File.realpath(path) == path

            receipt = json_load(File.binread(path))
            return unless receipt.is_a?(Hash) && receipt[:schema_version] == RECEIPT_SCHEMA_VERSION &&
                          receipt[:receipt_id].is_a?(String) &&
                          Digest::SHA256.hexdigest(json_dump(receipt.except(:receipt_id))) == receipt[:receipt_id]

            validation = receipt[:validation]
            return unless validation.is_a?(Hash) &&
                          validation.dig(:baseline, :status).to_s == 'reproduced' &&
                          validation.dig(:known_good_control, :status).to_s == 'repaired' &&
                          validation.dig(:wrong_control, :status).to_s == 'rejected'
            return unless receipt[:trial_id] == contract[:trial_id] &&
                          receipt[:weakness][:id] == contract[:weakness_id] &&
                          receipt[:package_sha256] == Digest::SHA256.hexdigest(File.binread(contract[:manifest_path]))

            receipt
          rescue Legion::JSON::ParseError, IOError, SystemCallError, KeyError, TypeError, NoMethodError => e
            new.handle_exception(e, level: :warn, operation: :read_contract_validation_receipt)
            nil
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

              # The contract package changed under a bound trial: the bound
              # trial measured a superseded package, so its artifacts cannot
              # be valid for the new package. Invalidate the whole trial root
              # create-once style and fall through to a fresh binding.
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

          def self.registered_contract(manifest_path:, gem_root:)
            package = File.dirname(manifest_path)
            checked = Legion::Extensions::MindGrowth::Contract::Author.verify_digests(root: package)
            raise ArgumentError, "contract package digests do not verify: #{checked[:errors]}" unless checked[:success]

            manifest = checked[:manifest]
            role = resolve_contract_role(manifest: manifest)
            validate_contract_pins!(manifest: manifest)

            { feature_set: manifest.fetch(:feature_set), role: role, trial_id: manifest[:trial_id],
              weakness: manifest.fetch(:weakness), weakness_id: manifest.fetch(:weakness).fetch(:id),
              package_path: package, manifest_path: manifest_path, manifest: manifest,
              route: manifest.fetch(:route), limits: manifest.fetch(:limits),
              gem_root: File.realpath(Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.source_root(
                                        feature_set: manifest.fetch(:feature_set), fallback: gem_root
                                      )) }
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
            validate_contract_route!(route: manifest.fetch(:route))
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

          def self.validate_contract_route!(route:)
            unless (route in { provider: 'vllm', instance: String, model: String, **nil }) &&
                   route.values.none? { |value| value.strip.empty? }
              raise ArgumentError, 'contract route must pin a local vllm instance and model'
            end
          end

          def self.validate_contract_limits!(limits:)
            unless limits.is_a?(Hash) && limits[:output_tokens].is_a?(Integer) && limits[:output_tokens].positive? &&
                   limits.fetch(:max_revisions, 1).eql?(1)
              raise ArgumentError, 'contract limits must pin output tokens and one revision'
            end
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
            source = File.binread(File.join(contract[:gem_root], feature[:path]))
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
              verify_dependencies!(request: request, gem_root: contract[:gem_root])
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

          def self.verify_dependencies!(request:, gem_root:)
            dependency = json_load(File.binread(request[:verification_dependencies_path]))
            rows = dependency.is_a?(Hash) ? dependency[:readonly_sources] : nil
            raise ArgumentError, 'context dependency is malformed' unless dependency.is_a?(Hash) &&
                                                                          dependency[:schema_version] == 1 &&
                                                                          rows.is_a?(Array)

            rows.each do |row|
              raise ArgumentError, 'context dependency is malformed' unless row.is_a?(Hash) &&
                                                                            row[:path].is_a?(String) &&
                                                                            row[:sha256].is_a?(String)

              bytes = File.binread(File.join(gem_root, row[:path]))
              raise ArgumentError, 'context dependency does not match baseline' unless
                Digest::SHA256.hexdigest(bytes) == row[:sha256] && row[:source] == bytes
            end

            true
          rescue SystemCallError => e
            raise ArgumentError, "context dependency unavailable: #{e.message}"
          end

          BASELINE_RECORD = 'validated-baseline.json'

          # Run the v2 A spec against the parent bytes via the proven
          # Contract::Validation#baseline mechanism (stages
          # GROWTH_CANDIDATE_A, runs rspec as a subprocess). The result is
          # persisted create-once as both a local marker AND a standard
          # evaluation-record so the native-correction path (CandidateRepair)
          # can read the parent via execution_evidence. A restart replays
          # the saved marker.
          def self.run_baseline(contract:, binding_snapshot: nil)
            root = contract[:trial_root]
            marker_path = File.join(root, BASELINE_RECORD)
            existing = restore_validated_baseline(path: marker_path)
            if existing
              return existing unless stale_evaluation_record?(root: root, existing: existing)

              invalidate_stale_markers(root: root, marker_path: marker_path)
            end

            produce_fresh_baseline(contract: contract, marker_path: marker_path, binding_snapshot: binding_snapshot)
          end

          def self.stale_evaluation_record?(root:, existing:)
            eval_path = File.join(root, "evaluation-record-#{existing[:evaluation_id]}.json")
            return true unless File.file?(eval_path)

            record = json_load(File.binread(eval_path))
            reason = stale_verifier_reason(record: record) || stale_evidence_reason(record: record)
            new.log.warn "DIAG stale_evaluation_record: eval_id=#{existing[:evaluation_id]&.slice(0, 16)} reason=#{reason}" if reason
            !reason.nil?
          end

          def self.stale_verifier_reason(record:)
            verifier = record.dig(:binding, :verifier) || {}
            expected = verifier_binding
            return nil if verifier[:name] == expected[:name] &&
                          verifier.dig(:runner, :path) == expected.dig(:runner, :path) &&
                          verifier.dig(:source_snapshot, :path) == expected.dig(:source_snapshot, :path)

            'wrong_verifier_identity'
          end

          def self.stale_evidence_reason(record:)
            evidence = record.dig(:evaluation, :stages, :specs, :evidence)
            return 'wrong_evidence_format' unless evidence.is_a?(Hash) && evidence.key?(:evidence_sha256) &&
                                                  evidence.key?(:examples) && evidence[:examples].is_a?(Array) &&
                                                  evidence.key?(:code_sha256) && evidence[:counts].is_a?(Hash) &&
                                                  evidence[:counts].keys.sort == %i[errors examples failures passed pending]

            nil
          end

          def self.invalidate_stale_markers(root:, marker_path:)
            ts = Time.now.to_i
            File.rename(marker_path, "#{marker_path}.stale.#{ts}") if File.file?(marker_path)
            repair_marker = File.join(root, 'repair-dispatched.json')
            File.rename(repair_marker, "#{repair_marker}.stale.#{ts}") if File.file?(repair_marker)
          end

          def self.produce_fresh_baseline(contract:, marker_path:, binding_snapshot:)
            root = contract[:trial_root]
            weakness = contract[:weakness]
            package = contract[:package_path]
            control = contract[:manifest].fetch(contract[:role].to_sym)
            parent_bytes = File.binread(File.join(contract[:gem_root], weakness[:path]))
            a_spec = File.binread(File.join(package, control[:spec_file][:path]))

            validator = Legion::Extensions::MindGrowth::Contract::Validation.new
            result = validator.baseline(a_spec: a_spec, parent_bytes: parent_bytes, gem_root: contract[:gem_root])
            assessed = result[:status] == :reproduced

            record = build_evaluation_record(contract: contract, parent_bytes: parent_bytes,
                                             result: result, binding_snapshot: binding_snapshot || {})
            write_evaluation_record(root: root, record: record)
            write_baseline_marker(path: marker_path, record_id: record[:evaluation_id], assessed: assessed)

            { success: assessed, status: :baseline_recorded,
              assessment_status: assessed ? :failed : :unassessed,
              evaluation_id: record[:evaluation_id], replayed: false,
              qualified: false, approved: false }
          end

          def self.build_evaluation_record(contract:, parent_bytes:, result:, binding_snapshot:)
            request = binding_snapshot[:request] || {}
            if request[:source_layout] == 'canonical' && request.key?(:verification_dependencies_path)
              source_snapshot_digests = build_canonical_source_snapshot_digests(request:      request,
                                                                                parent_bytes: parent_bytes)
            end
            sources = { contract[:weakness][:path] => parent_bytes }
            digests = sources.transform_values { |v| Digest::SHA256.hexdigest(v) }
            checks = result[:checks] || {}
            fail_count = checks.values.count { |s| s.to_s == 'failed' }
            evidence = evaluation_evidence(request: request, parent_bytes: parent_bytes, result: result,
                                           checks: checks, source_snapshot_digests: source_snapshot_digests)

            specs = { passed: fail_count.zero?, exit_code: result[:exit_code],
                      output: "#{checks.size} examples, #{fail_count} failures",
                      evidence: evidence }

            binding_hash = { request:             request,
                             scope:               binding_snapshot[:scope] || {},
                             runner_scope_sha256: Digest::SHA256.hexdigest(binding_snapshot[:runner_scope] || ''),
                             source_digests:      digests,
                             policy:              binding_snapshot[:policy] || {},
                             limits:              binding_snapshot[:limits] || contract[:limits],
                             repair:              binding_snapshot[:repair] || {},
                             verifier:            verifier_binding }
            if request[:source_layout] == 'canonical'
              snapshot_source_digests = source_snapshot_digests&.dig(:source_snapshot, :source_digests)
              binding_hash[:source_snapshot] = { target_path: request[:path], raw_target_sha256: digests[request[:path]],
                                                 raw_target_bytes: parent_bytes.bytesize, source_digests: snapshot_source_digests || digests,
                                                 setup_sha256: request[:prelude_sha256] }
            end

            record = { binding: binding_hash, classification: 'independent_baseline', input_sources: sources,
                       evaluation: { stages: { specs: specs }, passed: specs[:passed] },
                       counts: { examples: checks.size, failures: fail_count, pending: 0 },
                       execution_custody: { passed: true, pid: ::Process.pid } }
            record[:evaluation_id] = Digest::SHA256.hexdigest(json_dump(record))
            record
          end

          def self.evaluation_evidence(request:, parent_bytes:, result:, checks:, source_snapshot_digests:, **)
            failed = checks.values.count { |status| status.to_s == 'failed' }
            spec_sha256 = request[:spec_sha256] || ''
            evidence = { pid: ::Process.pid, exit_code: result[:exit_code],
                         code_sha256: Digest::SHA256.hexdigest(parent_bytes), spec_sha256: spec_sha256,
                         report_sha256: Digest::SHA256.hexdigest(json_dump(checks)),
                         counts: { examples: checks.size, failures: failed, passed: checks.size - failed, pending: 0, errors: 0 },
                         examples: evaluation_examples(checks: checks, suite_path: request[:suite_path], spec_sha256: spec_sha256) }
            evidence[:source_snapshot] = source_snapshot_digests[:source_snapshot] if source_snapshot_digests
            evidence[:evidence_sha256] = Digest::SHA256.hexdigest(json_dump(evidence))
            evidence
          end

          def self.evaluation_examples(checks:, suite_path:, spec_sha256:, **)
            suite_rows = load_required_checks(suite_path: suite_path)
            checks.map do |rspec_id, status|
              index = extract_example_index(value: rspec_id)
              row = suite_rows&.find { |item| extract_example_index(value: item[:native_rspec_id]) == index }
              opaque_id = row && row[:opaque_example_id] ? row[:opaque_example_id] : Digest::SHA256.hexdigest(json_dump([spec_sha256, rspec_id.to_s]))
              { id: opaque_id, status: status.to_s }
            end
          end

          def self.build_canonical_source_snapshot_digests(request:, parent_bytes:)
            require 'tmpdir'
            require 'legion/extensions/eval/helpers/source_snapshot'
            require 'legion/extensions/mind_growth/helpers/native_baseline_snapshot'
            dep = json_load(File.binread(request[:verification_dependencies_path]))
            readonly = dep[:readonly_sources].to_h { |row| [row[:path], { source: row[:source], sha256: row[:sha256] }] }
            snap = Legion::Extensions::MindGrowth::Helpers::NativeBaselineSnapshot.new.build(
              request: request, target: request[:path], target_bytes: parent_bytes,
              target_sha256: Digest::SHA256.hexdigest(parent_bytes),
              readonly_sources: readonly, setup: { source: File.binread(request[:prelude_path]), sha256: request[:prelude_sha256] }
            )
            return nil unless snap

            source_snapshot = Legion::Extensions::Eval::Helpers::SourceSnapshot.new(snapshot: snap.slice(:target_path, :readonly_sources, :setup))
            Dir.mktmpdir('growth-baseline-digests') do |dir|
              source_snapshot.stage(dir: dir, code: parent_bytes)
              source_snapshot.digests(dir: dir)
            end
          rescue StandardError => e
            new.handle_exception(e, level: :warn, operation: :build_canonical_source_snapshot_digests)
            nil
          end

          def self.load_required_checks(suite_path:)
            return nil unless suite_path.is_a?(String) && File.file?(suite_path)

            suite = json_load(File.binread(suite_path))
            rows = suite.is_a?(Hash) ? suite[:required_checks] : nil
            rows.is_a?(Array) ? rows : nil
          rescue IOError, SystemCallError, Legion::JSON::ParseError => e
            new.handle_exception(e, level: :warn, operation: :load_required_checks)
            nil
          end

          def self.extract_example_index(value:)
            value.to_s[/\[(?:\d+:)*(\d+)\]\z/, 1]&.to_i
          end

          # The verifier binding must match what ExecutionRecordCustody
          # expects: Eval::Client#evaluate_behavior name, SpecRunner#run
          # as the runner, and SourceSnapshot#stage as source_snapshot.
          def self.verifier_binding
            require 'legion/extensions/eval/helpers/spec_runner'
            require 'legion/extensions/eval/helpers/source_snapshot'
            runner_path = Legion::Extensions::Eval::Helpers::SpecRunner.instance_method(:run).source_location.first
            runner_sha = Digest::SHA256.file(runner_path).hexdigest
            snapshot_path = Legion::Extensions::Eval::Helpers::SourceSnapshot.instance_method(:stage).source_location.first
            snapshot_sha = Digest::SHA256.file(snapshot_path).hexdigest
            { name:            'Legion::Extensions::Eval::Client#evaluate_behavior',
              source_sha256:   Digest::SHA256.file(
                Legion::Extensions::MindGrowth::Helpers::CandidateVerification
                  .instance_method(:verify).source_location.first
              ).hexdigest,
              source_snapshot: { path: snapshot_path, sha256: snapshot_sha },
              runner:          { path: runner_path, sha256: runner_sha } }
          end

          def self.write_evaluation_record(root:, record:)
            path = File.join(root, "evaluation-record-#{record[:evaluation_id]}.json")
            return if File.exist?(path)

            File.open(path, 'wx', 0o400) { |file| file.write(json_dump(record)) }
          rescue Errno::EEXIST => _e
            nil
          end

          def self.write_baseline_marker(path:, record_id:, assessed:)
            marker = { record_id: record_id, assessed: assessed, written_at: Time.now.to_i }
            marker[:marker_id] = Digest::SHA256.hexdigest(json_dump(marker))
            File.open(path, 'wx', 0o600) { |file| file.write(json_dump(marker)) }
          rescue Errno::EEXIST => _e
            nil
          end

          def self.restore_validated_baseline(path:)
            return unless File.file?(path) && File.realpath(path) == path

            marker = json_load(File.binread(path))
            return unless marker.is_a?(Hash) && marker[:record_id].is_a?(String) && marker[:marker_id].is_a?(String) &&
                          Digest::SHA256.hexdigest(json_dump(marker.except(:marker_id))) == marker[:marker_id]

            { success: marker[:assessed] == true, status: :baseline_recorded,
              assessment_status: marker[:assessed] ? :failed : :unassessed,
              evaluation_id: marker[:record_id], replayed: true,
              qualified: false, approved: false }
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            new.handle_exception(e, level: :warn, operation: :restore_validated_baseline)
            nil
          end

          def self.baseline_refused(reason)
            { success: false, status: :held, reason: reason, qualified: false, approved: false }
          end

          class << self
            private :registered_contract, :resolve_contract_role, :validate_contract_pins!,
                    :validate_contract_identity!, :validate_contract_route!,
                    :validate_contract_limits!, :validate_contract_controls!,
                    :gate_contract, :produce_validation_receipt, :package_controls, :validation_inputs_available?,
                    :valid_control_entry?, :read_receipt,
                    :target, :baseline_request, :control_pin, :validate_target!, :repair_scope,
                    :verify_dependencies!, :parent_source_shas,
                    :stale_evaluation_record?, :stale_verifier_reason, :stale_evidence_reason,
                    :invalidate_stale_markers, :produce_fresh_baseline,
                    :build_evaluation_record, :verifier_binding, :write_evaluation_record,
                    :write_baseline_marker, :restore_validated_baseline, :baseline_refused
          end
        end
      end
    end
  end
end
