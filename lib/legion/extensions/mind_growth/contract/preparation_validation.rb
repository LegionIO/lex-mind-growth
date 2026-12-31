# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/contract/author'
require 'legion/extensions/mind_growth/contract/validation'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/transfer_worker'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        # Validates a template-prepared contract package. Exercises the native
        # editor on both roles (context + feedback) with baseline, known-good
        # and wrong controls, verifies sealed C cases, and runs the causal
        # probe. No model dispatch, no receipt mutation, no historical receipt
        # changes.
        #
        # Returns {success:true, validation:{context:{…},feedback:{…},causal:{…},…}}
        # or {success:false, reason:Symbol, diagnostics:String?}.
        class PreparationValidation
          include Legion::JSON::Helper

          BEHAVIORAL_EXCEPTION = 'RSpec::Expectations::ExpectationNotMetError'

          def validate(contract:)
            preparation = contract[:manifest][:preparation]
            return failure(reason: :missing_preparation) unless preparation.is_a?(Hash) && preparation[:schema_version] == 1

            pin_result = verify_pins(contract: contract)
            return pin_result unless pin_result[:success]

            grounding_result = verify_grounding(contract: contract, preparation: preparation)
            return grounding_result unless grounding_result[:success]

            validator = Legion::Extensions::MindGrowth::Contract::Validation.new

            context_result = validate_role(contract: contract, role: :context, validator: validator, preparation: preparation)
            return context_result unless context_result[:success]

            feedback_result = validate_role(contract: contract, role: :feedback, validator: validator, preparation: preparation)
            return feedback_result unless feedback_result[:success]

            c_result = validate_c_cases(contract: contract)
            return c_result unless c_result[:success]

            causal_result = validate_causal(contract: contract, validator: validator, preparation: preparation)
            return causal_result unless causal_result[:success]

            assemble_result(context: context_result, feedback: feedback_result, causal: causal_result,
                            c_cases: c_result, pins: pin_result, grounding: grounding_result)
          end

          private

          def assemble_result(context:, feedback:, causal:, c_cases:, pins:, grounding:)
            { success:    true,
              validation: { context: context[:validation], feedback: feedback[:validation],
                            causal: causal[:validation], c_cases: c_cases[:validation],
                            pins: pins[:validation], grounding: grounding[:validation] } }
          end

          # ── Package pins ──────────────────────────────────────────────

          def verify_pins(contract:)
            checked = Legion::Extensions::MindGrowth::Contract::Author.verify_digests(root: contract[:package_path])
            return failure(reason: :pin_verification_failed, diagnostics: checked[:errors].join('; ')) unless checked[:success]
            unless checked[:manifest] == contract[:manifest]
              return failure(reason: :pin_verification_failed, diagnostics: 'manifest differs from the sealed package')
            end

            { success: true, validation: { verified: true, error_count: 0 } }
          rescue Legion::Extensions::MindGrowth::Contract::Author::Incomplete => e
            failure(reason: :pin_verification_failed, diagnostics: e.message)
          end

          # ── Grounding ─────────────────────────────────────────────────

          def verify_grounding(contract:, preparation:)
            grounding = Array(preparation[:grounding])
            return failure(reason: :missing_grounding) if grounding.empty?

            grounding.each do |entry|
              result = verify_grounding_entry(package: contract[:package_path], entry: entry)
              return result unless result[:success]
            end
            { success: true, validation: { grounding_count: grounding.size } }
          end

          def verify_grounding_entry(package:, entry:)
            return failure(reason: :invalid_grounding_entry) unless entry.is_a?(Hash) && entry[:path].is_a?(String) && entry[:sha256].is_a?(String)

            path = Legion::Extensions::MindGrowth::Contract::Author.package_file(root: package, path: entry[:path])
            actual = Digest::SHA256.file(path).hexdigest
            return { success: true } if actual == entry[:sha256]

            failure(reason: :grounding_digest_mismatch, diagnostics: "#{entry[:path]}: expected #{entry[:sha256]}, got #{actual}")
          rescue Legion::Extensions::MindGrowth::Contract::Author::Incomplete => e
            failure(reason: :grounding_file_missing, diagnostics: e.message)
          end

          # ── Role validation (context or feedback) ─────────────────────

          def validate_role(contract:, role:, validator:, preparation:)
            inputs = load_role_inputs(contract: contract, role: role)
            return inputs unless inputs[:success]

            pre_check = pre_admit_controls(known_good: inputs[:known_good], wrong: inputs[:wrong], role: role)
            return pre_check unless pre_check[:success]

            parent_check = verify_role_parent(parent_bytes: inputs[:parent_bytes], gem_root: contract[:gem_root],
                                              role_source_path: inputs[:role_source_path], role: role)
            return parent_check unless parent_check[:success]

            evidence_check = verify_context_sibling_evidence(contract: contract, role: role, scope: inputs[:scope])
            return evidence_check unless evidence_check[:success]

            coverage = verify_expected_coverage(preparation: preparation, role: role, required_checks: inputs[:required_checks])
            return coverage unless coverage[:success]

            protocol = Legion::Extensions::MindGrowth::Helpers::TransferWorker.contract_version_for_feature_set(feature_set: contract[:feature_set])
            bundle_root = if protocol == :codegen_sibling_v1
                            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::PROJECT_ROOT
                          elsif contract[:manifest][:retained_parent]
                            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.source_root(
                              feature_set: contract[:feature_set], fallback: Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::PROJECT_ROOT
                            )
                          else
                            contract[:gem_root]
                          end
            run_role_suite(validator: validator, role: role, inputs: inputs, gem_root: bundle_root,
                           expected_failed: coverage[:failed], expected_retained: coverage[:retained])
          rescue Legion::Extensions::MindGrowth::Contract::Author::Incomplete => e
            failure(reason: :"#{role}_file_missing", diagnostics: e.message)
          end

          def load_role_inputs(contract:, role:)
            section = contract[:manifest][role]
            return failure(reason: :"#{role}_section_missing") unless section.is_a?(Hash)

            package = contract[:package_path]
            role_feature = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(
              feature_set: contract[:feature_set]
            ).fetch(role.to_s)
            role_source_path = role_feature[:path]

            parent_bytes = read_role_parent(section: section, package: package,
                                            gem_root: contract[:gem_root], role_source_path: role_source_path)
            spec = File.binread(Legion::Extensions::MindGrowth::Contract::Author.package_file(root: package, path: section[:spec_file][:path]))
            scope = json_load(File.binread(Legion::Extensions::MindGrowth::Contract::Author.package_file(root: package, path: section[:scope_file][:path])))
            controls = json_load(File.binread(Legion::Extensions::MindGrowth::Contract::Author.package_file(root: package,
                                                                                                            path: section[:controls_file][:path])))
            mapping = json_load(File.binread(Legion::Extensions::MindGrowth::Contract::Author.package_file(root: package, path: section[:mapping_file][:path])))

            known_good = controls[:known_good] || controls[:good]
            wrong = controls[:wrong]
            return failure(reason: :"#{role}_controls_missing") unless known_good.is_a?(Hash) && wrong.is_a?(Hash)

            required_checks = Array(mapping[:required_checks])
            opaque_ids = required_checks.map { |row| row[:opaque_example_id] }
            return failure(reason: :"#{role}_mapping_incomplete") if required_checks.empty? || opaque_ids.any?(&:nil?)

            { success: true, parent_bytes: parent_bytes, spec: spec, scope: scope,
              known_good: known_good, wrong: wrong, required_checks: required_checks,
              role_source_path: role_source_path }
          end

          def verify_expected_coverage(preparation:, role:, required_checks:)
            expected = preparation.dig(:expected, role)
            return failure(reason: :"#{role}_expected_missing") unless expected.is_a?(Hash)

            failed = Array(expected[:failed])
            retained = Array(expected[:retained])
            return failure(reason: :"#{role}_expected_incomplete") if failed.empty? || retained.empty?

            opaque_ids = required_checks.map { |row| row[:opaque_example_id] }
            all_expected = failed + retained
            unknown = all_expected - opaque_ids
            return failure(reason: :"#{role}_expected_ids_not_in_mapping", diagnostics: unknown.inspect) unless unknown.empty?

            unaccounted = opaque_ids - all_expected
            return failure(reason: :"#{role}_incomplete_coverage", diagnostics: unaccounted.inspect) unless unaccounted.empty?

            overlap = failed & retained
            return failure(reason: :"#{role}_overlapping_expected", diagnostics: overlap.inspect) unless overlap.empty?

            { success: true, failed: failed, retained: retained }
          end

          def run_role_suite(validator:, role:, inputs:, gem_root:, expected_failed:, expected_retained:)
            baseline = run_role_baseline(validator: validator, role: role, spec: inputs[:spec],
                                         parent_bytes: inputs[:parent_bytes], gem_root: gem_root)
            return failure(reason: :"#{role}_baseline_not_reproduced", diagnostics: baseline[:diagnostics]) unless baseline[:status] == :reproduced

            bl_check = verify_suite_evidence(evidence: baseline[:evidence], expected_failed: expected_failed,
                                             expected_retained: expected_retained, required_checks: inputs[:required_checks],
                                             label: "#{role}_baseline")
            return bl_check unless bl_check[:success]

            known_good = run_role_repair(validator: validator, role: role, spec: inputs[:spec], parent_bytes: inputs[:parent_bytes],
                                         gem_root: gem_root, scope: inputs[:scope], control: inputs[:known_good])
            return failure(reason: :"#{role}_known_good_failed", diagnostics: known_good[:diagnostics]) unless known_good[:status] == :repaired

            kg_check = verify_suite_all_pass(evidence: known_good[:evidence], required_checks: inputs[:required_checks],
                                             label: "#{role}_known_good")
            return kg_check unless kg_check[:success]

            wrong = run_role_repair(validator: validator, role: role, spec: inputs[:spec], parent_bytes: inputs[:parent_bytes],
                                    gem_root: gem_root, scope: inputs[:scope], control: inputs[:wrong])
            wc_check = verify_wrong_control(result: wrong, required_checks: inputs[:required_checks], role: role)
            return wc_check unless wc_check[:success]

            role_validation_result(baseline: baseline, known_good: known_good, wrong: wrong)
          end

          def role_validation_result(baseline:, known_good:, wrong:)
            { success:    true,
              validation: { baseline:           { status: baseline[:status], exit_code: baseline[:exit_code],
                                                  example_count: baseline[:example_count] },
                            known_good_control: { status: known_good[:status], exit_code: known_good[:exit_code],
                                                  candidate_sha256: known_good[:candidate_sha256] },
                            wrong_control:      { status: wrong[:status], exit_code: wrong[:exit_code],
                                                  example_count: wrong[:example_count] } } }
          end

          # ── Control pre-admission ─────────────────────────────────────

          def pre_admit_controls(known_good:, wrong:, role:)
            [[:known_good, known_good], [:wrong, wrong]].each do |name, ctrl|
              result = admit_single_control(ctrl: ctrl, role: role, name: name)
              return result unless result[:success]
            end
            { success: true }
          end

          def admit_single_control(ctrl:, role:, name:)
            unless ctrl[:line].is_a?(Integer) && ctrl[:original].is_a?(String) && ctrl[:code].is_a?(String)
              return failure(reason: :"#{role}_#{name}_missing_fields")
            end
            return failure(reason: :"#{role}_#{name}_noop") if ctrl[:code] == ctrl[:original]
            return failure(reason: :"#{role}_#{name}_empty") if ctrl[:code].strip.empty?

            RubyVM::InstructionSequence.compile("#{ctrl[:code]}\n")
            { success: true }
          rescue SyntaxError => e
            failure(reason: :"#{role}_#{name}_syntax_error", diagnostics: "#{ctrl[:code][0, 120]}: #{e.message[0, 80]}")
          end

          # ── Parent verification ───────────────────────────────────────

          def verify_role_parent(parent_bytes:, gem_root:, role_source_path:, role:)
            gem_source_path = File.join(gem_root, role_source_path)
            return failure(reason: :"#{role}_gem_source_missing", diagnostics: role_source_path) unless File.file?(gem_source_path)

            gem_sha = Digest::SHA256.hexdigest(File.binread(gem_source_path))
            parent_sha = Digest::SHA256.hexdigest(parent_bytes)
            return { success: true } if parent_sha == gem_sha

            failure(reason:      :"#{role}_parent_source_mismatch",
                    diagnostics: "parent #{parent_sha[0, 16]} != gem #{gem_sha[0, 16]} at #{role_source_path}")
          end

          def read_role_parent(section:, package:, gem_root:, role_source_path:)
            if section[:parent_file].is_a?(Hash) && section[:parent_file][:path].is_a?(String)
              File.binread(Legion::Extensions::MindGrowth::Contract::Author.package_file(root: package, path: section[:parent_file][:path]))
            else
              File.binread(File.join(gem_root, role_source_path))
            end
          end

          def run_role_baseline(validator:, role:, spec:, parent_bytes:, gem_root:)
            if role == :context
              validator.baseline(a_spec: spec, parent_bytes: parent_bytes, gem_root: gem_root)
            else
              validator.baseline_b(b_spec: spec, parent_bytes: parent_bytes, gem_root: gem_root)
            end
          end

          def run_role_repair(validator:, role:, spec:, parent_bytes:, gem_root:, scope:, control:)
            if role == :context
              validator.repair(a_spec: spec, parent_bytes: parent_bytes, gem_root: gem_root, scope: scope, control: control)
            else
              validator.repair_b(b_spec: spec, parent_bytes: parent_bytes, gem_root: gem_root, scope: scope, control: control)
            end
          end

          # ── Suite evidence verification ───────────────────────────────

          def opaque_id_map(required_checks:)
            required_checks.to_h { |row| [row[:native_rspec_id], row[:opaque_example_id]] }
          end

          def verify_suite_evidence(evidence:, expected_failed:, expected_retained:, required_checks:, label:)
            opaque_ids = required_checks.map { |row| row[:opaque_example_id] }
            return failure(reason: :"#{label}_no_evidence") unless evidence.is_a?(Array) && evidence.size == opaque_ids.size

            id_map = opaque_id_map(required_checks: required_checks)
            seen = []

            evidence.each do |ex|
              result = classify_baseline_example(example: ex, id_map: id_map, seen: seen,
                                                 expected_failed: expected_failed, expected_retained: expected_retained, label: label)
              return result unless result[:success]
            end

            return failure(reason: :"#{label}_incomplete_id_coverage") unless seen.sort == opaque_ids.sort

            { success: true }
          end

          def classify_baseline_example(example:, id_map:, seen:, expected_failed:, expected_retained:, label:)
            opaque = id_map[example[:rspec_id]]
            return failure(reason: :"#{label}_unmapped_example", diagnostics: example[:rspec_id]) unless opaque
            return failure(reason: :"#{label}_duplicate_example", diagnostics: opaque) if seen.include?(opaque)

            seen << opaque

            if expected_failed.include?(opaque)
              return failure(reason: :"#{label}_expected_fail_not_failed", diagnostics: "#{opaque}: #{example[:status]}") unless example[:status] == :failed

              unless example[:exception_class] == BEHAVIORAL_EXCEPTION
                return failure(reason: :"#{label}_non_behavioral_failure", diagnostics: "#{opaque}: #{example[:exception_class]}")
              end
            elsif expected_retained.include?(opaque)
              return failure(reason: :"#{label}_expected_retain_not_passed", diagnostics: "#{opaque}: #{example[:status]}") unless example[:status] == :passed
            else
              return failure(reason: :"#{label}_uncategorized_example", diagnostics: opaque)
            end
            { success: true }
          end

          def verify_suite_all_pass(evidence:, required_checks:, label:)
            opaque_ids = required_checks.map { |row| row[:opaque_example_id] }
            return failure(reason: :"#{label}_no_evidence") unless evidence.is_a?(Array) && evidence.size == opaque_ids.size

            id_map = opaque_id_map(required_checks: required_checks)
            seen = []

            evidence.each do |ex|
              opaque = id_map[ex[:rspec_id]]
              return failure(reason: :"#{label}_unmapped_example", diagnostics: ex[:rspec_id]) unless opaque
              return failure(reason: :"#{label}_duplicate_example", diagnostics: opaque) if seen.include?(opaque)

              seen << opaque
              return failure(reason: :"#{label}_not_passed", diagnostics: "#{opaque}: #{ex[:status]}") unless ex[:status] == :passed
            end
            return failure(reason: :"#{label}_incomplete_id_coverage") unless seen.sort == opaque_ids.sort

            { success: true }
          end

          def verify_wrong_control(result:, required_checks:, role:)
            return failure(reason: :"#{role}_wrong_editor_refused", diagnostics: result[:reason]&.to_s) if result[:evidence].nil? || result[:evidence].empty?
            return failure(reason: :"#{role}_wrong_not_rejected", diagnostics: result[:status].to_s) unless result[:status] == :rejected

            opaque_ids = required_checks.map { |row| row[:opaque_example_id] }
            return wrong_suite_size_failure(role: role, opaque_ids: opaque_ids, evidence: result[:evidence]) unless result[:evidence].size == opaque_ids.size

            verify_wrong_examples(evidence: result[:evidence], required_checks: required_checks, opaque_ids: opaque_ids, role: role)
          end

          def wrong_suite_size_failure(role:, opaque_ids:, evidence:)
            failure(reason:      :"#{role}_wrong_incomplete_suite",
                    diagnostics: "expected #{opaque_ids.size} examples, got #{evidence&.size}")
          end

          def verify_wrong_examples(evidence:, required_checks:, opaque_ids:, role:)
            id_map = opaque_id_map(required_checks: required_checks)
            seen = []
            failures = []

            evidence.each do |ex|
              result = classify_wrong_example(example: ex, id_map: id_map, seen: seen, failures: failures, role: role)
              return result unless result[:success]
            end

            return failure(reason: :"#{role}_wrong_no_failures") if failures.empty?
            return failure(reason: :"#{role}_wrong_incomplete_id_coverage") unless seen.sort == opaque_ids.sort

            { success: true }
          end

          def classify_wrong_example(example:, id_map:, seen:, failures:, role:)
            opaque = id_map[example[:rspec_id]]
            return failure(reason: :"#{role}_wrong_unmapped_example", diagnostics: example[:rspec_id]) unless opaque
            return failure(reason: :"#{role}_wrong_duplicate_example", diagnostics: opaque) if seen.include?(opaque)

            seen << opaque
            return { success: true } if example[:status] == :passed

            unless example[:status] == :failed && example[:exception_class] == BEHAVIORAL_EXCEPTION
              return failure(reason:      :"#{role}_wrong_non_behavioral_failure",
                             diagnostics: "#{opaque}: status=#{example[:status]} exception=#{example[:exception_class]}")
            end
            failures << opaque
            { success: true }
          end

          # ── C case validation ─────────────────────────────────────────

          def validate_c_cases(contract:)
            manifest = contract[:manifest]
            result = verify_c_case_identities(manifest: manifest)
            return result unless result[:success]

            case_ids = result[:case_ids]
            package = contract[:package_path]
            Array(manifest[:cases]).each do |row|
              check = verify_single_c_case(row: row, package: package)
              return check unless check[:success]
            end
            { success: true, validation: { case_ids: case_ids, count: 3 } }
          end

          def verify_c_case_identities(manifest:)
            cases = Array(manifest[:cases])
            case_ids = Array(manifest[:case_identities])
            return failure(reason: :missing_c_cases) unless cases.size == 3 && case_ids.size == 3
            return failure(reason: :c_case_identity_mismatch) unless cases.map { |c| c[:case_id] } == case_ids
            return failure(reason: :c_cases_not_distinct) unless case_ids.uniq.size == 3

            qualification_ids = Array(manifest.dig(:context, :checks)) + Array(manifest.dig(:feedback, :checks))
            overlap = case_ids & qualification_ids
            return failure(reason: :c_cases_overlap_qualification, diagnostics: overlap.inspect) unless overlap.empty?

            { success: true, case_ids: case_ids }
          end

          def verify_single_c_case(row:, package:)
            sealed = row[:sealed_data_file]
            return failure(reason: :c_case_missing_sealed, diagnostics: row[:case_id]) unless sealed.is_a?(Hash)
            return failure(reason: :c_case_nil_sealed_path, diagnostics: row[:case_id]) if sealed[:path].nil?

            verify_c_case_files(row: row, package: package, sealed: sealed)
          end

          def verify_c_case_files(row:, package:, sealed:)
            path = Legion::Extensions::MindGrowth::Contract::Author.package_file(root: package, path: sealed[:path])
            actual = Digest::SHA256.file(path).hexdigest
            unless actual == sealed[:sha256]
              return failure(reason:      :c_case_sealed_digest_mismatch,
                             diagnostics: "#{row[:case_id]}: expected #{sealed[:sha256]}, got #{actual}")
            end

            verify_c_case_mapping(row: row, package: package)
          rescue Legion::Extensions::MindGrowth::Contract::Author::Incomplete => e
            failure(reason: :c_case_sealed_missing, diagnostics: e.message)
          end

          def verify_c_case_mapping(row:, package:)
            mapping_pin = row[:mapping_file]
            return { success: true } unless mapping_pin.is_a?(Hash) && mapping_pin[:path].is_a?(String)

            mapping_path = Legion::Extensions::MindGrowth::Contract::Author.package_file(root: package, path: mapping_pin[:path])
            mapping = json_load(File.binread(mapping_path))
            checks = Array(mapping[:required_checks])
            return failure(reason: :c_case_empty_mapping, diagnostics: row[:case_id]) if checks.empty?

            { success: true }
          rescue Legion::Extensions::MindGrowth::Contract::Author::Incomplete => e
            failure(reason: :c_case_mapping_missing, diagnostics: e.message)
          end

          # ── Causal control ────────────────────────────────────────────

          def validate_causal(contract:, validator:, preparation:)
            causal = preparation[:causal]
            return failure(reason: :missing_causal) unless causal.is_a?(Hash)
            return failure(reason: :causal_incomplete) unless causal_fields_present?(causal: causal)

            if causal[:fact_path] == %w[evidence sibling_api]
              fact = causal[:expected_fact]
              mechanism = contract.dig(:manifest, :input_comparison, :mechanism)
              if (fact.is_a?(Hash) || mechanism) && !(mechanism.is_a?(String) && fact.is_a?(Hash) && fact[:mechanism] == mechanism)
                return failure(reason: :causal_mechanism_mismatch)
              end
            end

            loaded = load_causal_inputs(contract: contract, causal: causal)
            return loaded unless loaded[:success]

            run_causal_probe(validator: validator, loaded: loaded, causal: causal, contract: contract)
          rescue Legion::Extensions::MindGrowth::Contract::Author::Incomplete => e
            failure(reason: :causal_file_missing, diagnostics: e.message)
          end

          def causal_fields_present?(causal:)
            causal[:probe_file].is_a?(Hash) && causal[:fixture_file].is_a?(Hash) &&
              causal[:fact_path].is_a?(Array) && !causal[:fact_path].empty? &&
              !causal[:expected_fact].nil? && causal[:expected_fact] != {} && causal[:expected_fact] != []
          end

          def load_causal_inputs(contract:, causal:)
            package = contract[:package_path]
            probe_path = Legion::Extensions::MindGrowth::Contract::Author.package_file(root: package, path: causal[:probe_file][:path])
            fixture_bytes = File.binread(Legion::Extensions::MindGrowth::Contract::Author.package_file(root: package, path: causal[:fixture_file][:path]))

            a_section = contract[:manifest][:context]
            return failure(reason: :causal_no_context_section) unless a_section.is_a?(Hash)

            a_scope = json_load(File.binread(Legion::Extensions::MindGrowth::Contract::Author.package_file(root: package, path: a_section[:scope_file][:path])))
            a_controls = json_load(File.binread(Legion::Extensions::MindGrowth::Contract::Author.package_file(root: package,
                                                                                                              path: a_section[:controls_file][:path])))
            context_feature = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(
              feature_set: contract[:feature_set]
            ).fetch('context')
            a_parent = read_role_parent(section: a_section, package: package, gem_root: contract[:gem_root],
                                        role_source_path: context_feature[:path])

            causal_control = a_controls[:known_good] || a_controls[:good]
            return failure(reason: :causal_no_good_control) unless causal_control.is_a?(Hash)

            { success: true, probe_path: probe_path, fixture_bytes: fixture_bytes,
              a_scope: a_scope, a_parent: a_parent, causal_control: causal_control }
          end

          def run_causal_probe(validator:, loaded:, causal:, contract:)
            result = validator.causal_control(
              probe: loaded[:probe_path], fixture: loaded[:fixture_bytes],
              fact_path: causal[:fact_path].map(&:to_sym), expected_fact: causal[:expected_fact],
              parent_bytes: loaded[:a_parent], gem_root: contract[:gem_root],
              scope: loaded[:a_scope], control: loaded[:causal_control]
            )

            unless result[:status] == :established
              return failure(reason:      :causal_not_established,
                             diagnostics: result.slice(:status, :difference_appears, :protected_preserved, :difference_disappears).inspect)
            end

            { success:    true,
              validation: { status: result[:status], difference_appears: result[:difference_appears],
                            protected_preserved: result[:protected_preserved],
                            difference_disappears: result[:difference_disappears] } }
          end

          def verify_context_sibling_evidence(contract:, role:, scope:)
            return { success: true } unless role == :context

            manifest = contract.fetch(:manifest)
            observed = manifest.dig(:context, :retained_observations_file)
            return { success: true } unless observed || scope.key?(:sibling_evidence)
            return failure(reason: :context_sibling_evidence_unsupported) unless observed && manifest[:retained_parent].is_a?(Hash)

            path = manifest.dig(:preparation, :causal, :fixture_file, :path)
            fixture = Legion::Extensions::MindGrowth::Contract::Author.package_file(root: contract[:package_path], path: path)
            public_input = json_load(File.binread(fixture))
            unless public_input in { code: String, siblings: [{ path: String, source: String, **nil }] }
              return failure(reason: :context_sibling_evidence_malformed)
            end
            return failure(reason: :context_sibling_evidence_mismatch) unless scope[:sibling_evidence] == public_input.slice(:code, :siblings)

            { success: true }
          rescue Legion::JSON::ParseError, Legion::Extensions::MindGrowth::Contract::Author::Incomplete => e
            failure(reason: :context_sibling_evidence_no_fixture, diagnostics: e.message)
          end

          def failure(reason:, diagnostics: nil)
            result = { success: false, reason: reason }
            result[:diagnostics] = diagnostics if diagnostics
            result
          end
        end
      end
    end
  end
end
