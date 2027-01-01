# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'open3'
require 'tmpdir'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/sibling_transfer_entry'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        # Eval with the independent author. Reproduces the fault on the
        # untouched parent, runs a known-good control through the native
        # editor, rejects a deliberately wrong control, and verifies digests,
        # mapping and registration pins.
        class Validation
          include Legion::JSON::Helper

          # Reproduce the A weakness on the untouched parent bytes.
          # Returns { status: :reproduced/:not_reproduced, checks: Hash }
          def baseline(a_spec:, parent_bytes:, gem_root:)
            run_case_spec(spec: a_spec, candidate_bytes: parent_bytes, gem_root: gem_root,
                          env_name: 'GROWTH_CANDIDATE_A', expect_weakness_fail: true)
          end

          # Reproduce the B weakness on the untouched parent bytes.
          def baseline_b(b_spec:, parent_bytes:, gem_root:)
            run_case_spec(spec: b_spec, candidate_bytes: parent_bytes, gem_root: gem_root,
                          env_name: 'GROWTH_CANDIDATE_B', expect_weakness_fail: true)
          end

          # Run the A spec against arbitrary candidate bytes (the candidate-based
          # execution path). Returns { status:, checks:, exit_code: } where
          # status is :repaired/:rejected. Used by the repair verification so its
          # before/candidate re-runs use the same mechanism as the baseline.
          def evaluate_candidate(a_spec:, candidate_bytes:, gem_root:)
            run_case_spec(spec: a_spec, candidate_bytes: candidate_bytes, gem_root: gem_root,
                          env_name: 'GROWTH_CANDIDATE_A', expect_weakness_fail: false)
          end

          # Apply the in-scope A repair through the native editor and verify.
          # Returns { status: :repaired/:rejected, checks: Hash, reason: }
          def repair(a_spec:, parent_bytes:, gem_root:, scope:, control:)
            run_repair(spec: a_spec, parent_bytes: parent_bytes, gem_root: gem_root,
                       scope: scope, control: control, env_name: 'GROWTH_CANDIDATE_A')
          end

          # Apply the in-scope B repair through the native editor and verify.
          def repair_b(b_spec:, parent_bytes:, gem_root:, scope:, control:)
            run_repair(spec: b_spec, parent_bytes: parent_bytes, gem_root: gem_root,
                       scope: scope, control: control, env_name: 'GROWTH_CANDIDATE_B')
          end

          # Author-only, unscored capture of base, edited and restored A. The
          # probe must invoke the native B request builder without inference.
          def causal_control(probe:, fixture:, fact_path:, expected_fact:, parent_bytes:, gem_root:, scope:, control:)
            applied = apply_control_edit(parent_bytes: parent_bytes, scope: scope, control: control)
            return { status: :rejected, reason: applied[:reason] } unless applied[:success]

            sibling = fact_path == %i[evidence sibling_api]
            if sibling
              path = Legion::Extensions::MindGrowth::Helpers::SiblingTransferEntry::B_PATH
              feedback = File.binread(File.join(gem_root, path))
            end
            captures = { base: parent_bytes, applied: applied[:candidate], restored: parent_bytes }.transform_values do |source|
              run_probe(probe: probe, fixture: fixture, gem_root: gem_root, candidate_a: source, feedback: feedback)
            end
            return { status: :failed, reason: :probe_failed } if captures.values.any?(&:nil?)

            reports = captures.transform_values { |bytes| json_load(bytes) }
            documents = reports.transform_values { |report| json_load(report.fetch(:input)) }
            before, after, restored = documents.values_at(:base, :applied, :restored)
            if sibling
              fingerprint = Digest::SHA256.hexdigest(feedback)
              unless reports.values.all? { |report| report.dig(:mechanism, :defined_method_names, :sha256) == fingerprint }
                return { status: :failed, reason: :feedback_source_mismatch }
              end

              appears, preserved = sibling_delta(before: before, after: after, declaration: expected_fact, fixture: fixture)
            else
              appears, preserved = fact_delta(before: before, after: after, fact_path: fact_path, expected_fact: expected_fact)
            end
            disappears = restored == before
            { status: appears && preserved && disappears ? :established : :disproved,
              difference_appears: appears, protected_preserved: preserved, difference_disappears: disappears,
              captures: reports }
          end

          private

          def fact_delta(before:, after:, fact_path:, expected_fact:)
            appears = before.dig(*fact_path).nil? && after.dig(*fact_path) == expected_fact && !expected_fact.empty?
            without_fact = json_load(json_dump(after))
            container = fact_path.size == 1 ? without_fact : without_fact.dig(*fact_path[0...-1])
            container.delete(fact_path.last) if container.is_a?(Hash)
            [appears, container.is_a?(Hash) && without_fact == before]
          end

          def sibling_delta(before:, after:, declaration:, fixture:)
            require 'legion/extensions/mind_growth/helpers/sibling_comparison_input'

            predicate = Legion::Extensions::MindGrowth::Helpers::SiblingComparisonInput
            if declaration.is_a?(Hash)
              return [false, false] unless declaration.keys.sort == %i[declaration mechanism]

              predicate = predicate.for_mechanism(mechanism: declaration[:mechanism])
              return [false, false] unless predicate

              facts = json_load(fixture)
              declaration = declaration.fetch(:declaration)
              if predicate == Legion::Extensions::MindGrowth::Helpers::SiblingAliasComparisonInput
                valid = predicate.declaration_delta?(before: before, after: after, declaration: declaration, facts: facts)
                return [valid, valid]
              end

              relevant = if predicate == Legion::Extensions::MindGrowth::Helpers::SiblingVisibilityComparisonInput
                           predicate.unavailable_visibility_call?(declaration: declaration, facts: facts)
                         else
                           predicate.unavailable_literal_call?(declaration: declaration, facts: facts)
                         end
              return [false, false] unless relevant
            end

            valid = predicate.declaration_delta?(before: before, after: after, declaration: declaration)
            [valid, valid]
          end

          def run_probe(probe:, fixture:, gem_root:, candidate_a:, feedback:)
            Dir.mktmpdir('growth-causal-') do |workspace|
              protocol = Legion::Extensions::MindGrowth::Helpers::SiblingTransferEntry
              target = feedback ? protocol::A_PATH : 'candidate_a.rb'
              candidate = File.join(workspace, target)
              FileUtils.mkdir_p(File.dirname(candidate))
              File.binwrite(candidate, candidate_a)
              # Hold the selected B implementation fixed across all three cold
              # captures. Bundler otherwise resolves the installed validator.
              File.binwrite(File.join(workspace, protocol::B_PATH), feedback) if feedback
              File.binwrite(File.join(workspace, 'causal_fixture.json'), fixture)
              bundle_root = feedback ? File.realpath('../../../../..', __dir__) : gem_root
              out_path = File.join(workspace, 'causal_request.txt')
              env = { 'GROWTH_CANDIDATE_A'    => candidate,
                      'GROWTH_CAUSAL_FIXTURE' => File.join(workspace, 'causal_fixture.json'),
                      'GROWTH_CAUSAL_OUT'     => out_path,
                      'BUNDLE_GEMFILE'        => File.join(bundle_root, 'Gemfile'),
                      'BUNDLE_FROZEN'         => nil,
                      'BUNDLE_LOCKFILE'       => nil,
                      'BUNDLE_PATH'           => nil,
                      'BUNDLE_WITHOUT'        => nil }
              cmd = ['bundle', 'exec', 'ruby', '-I', File.join(bundle_root, 'lib'), File.realpath(probe)]
              stdout, status = Open3.capture2e(env, *cmd, chdir: workspace)
              raise IOError, "causal probe failed (#{status&.exitstatus}): #{stdout}" unless status&.success? && File.file?(out_path)

              File.binread(out_path)
            end
          end

          def apply_control_edit(parent_bytes:, scope:, control:)
            target_path = scope.dig(:target, :path) || scope.fetch(:path)
            sources = { target_path => parent_bytes }
            editor = Legion::Extensions::Codegen::Client.new

            point = editor.statement_at(sources: sources, path: target_path, line: control.fetch(:line))
            return { success: false, reason: :statement_not_found } unless point[:success]
            return { success: false, reason: :statement_mismatch } unless point.dig(:statement, :text) == control.fetch(:original)

            allowed = Array(scope.fetch(:allowed_statement_lines))
            return { success: false, reason: :out_of_scope } unless allowed.include?(control.fetch(:line))

            edit = editor.edit_statement(
              sources: sources, region: point.fetch(:region),
              statement_id: point.dig(:statement, :id),
              operation: 'replace', code: control.fetch(:code)
            )
            return { success: false, reason: edit[:reason] || :edit_failed } unless edit[:success]

            applied = editor.send(:apply_proposal, sources: sources, edits: [edit.fetch(:edit)])
            return { success: false, reason: :apply_failed } unless applied[:success]

            { success: true, candidate: applied[:sources].fetch(target_path) }
          end

          def run_repair(spec:, parent_bytes:, gem_root:, scope:, control:, env_name:)
            applied = apply_control_edit(parent_bytes: parent_bytes, scope: scope, control: control)
            return { status: :rejected, reason: applied[:reason] } unless applied[:success]

            result = run_case_spec(spec: spec, candidate_bytes: applied[:candidate], gem_root: gem_root,
                                   env_name: env_name, expect_weakness_fail: false)
            result.merge(candidate_sha256: Digest::SHA256.hexdigest(applied[:candidate]))
          end

          def run_case_spec(spec:, candidate_bytes:, gem_root:, env_name:, expect_weakness_fail:)
            Dir.mktmpdir('growth-contract-') do |workspace|
              stdout, status, json_path = execute_child_spec(workspace: workspace, spec: spec,
                                                             candidate_bytes: candidate_bytes, gem_root: gem_root, env_name: env_name)
              parsed = parse_child_results(json_path: json_path, stdout: stdout, status: status)
              classify_result(parsed: parsed, expect_weakness_fail: expect_weakness_fail)
            end
          end

          def execute_child_spec(workspace:, spec:, candidate_bytes:, gem_root:, env_name:)
            candidate_file = "#{env_name.downcase.delete_prefix('growth_')}.rb"
            File.binwrite(File.join(workspace, candidate_file), candidate_bytes)
            spec_path = File.join(workspace, 'spec/generated_spec.rb')
            FileUtils.mkdir_p(File.dirname(spec_path))
            File.binwrite(spec_path, spec)
            File.binwrite(File.join(workspace, '.rspec'), '')
            json_path = File.join(workspace, 'results.json')

            # The child runs the contract gem's own bundle: the daemon's
            # bundle environment (BUNDLE_FROZEN and friends) must not leak
            # in, or the child's resolution breaks against a different lock.
            env = { env_name          => File.join(workspace, candidate_file),
                    'BUNDLE_GEMFILE'  => File.join(gem_root, 'Gemfile'),
                    'BUNDLE_FROZEN'   => nil,
                    'BUNDLE_LOCKFILE' => nil,
                    'BUNDLE_PATH'     => nil,
                    'BUNDLE_WITHOUT'  => nil }
            cmd = ['bundle', 'exec', 'rspec', './spec/generated_spec.rb', '--format', 'json', '--out', json_path, '--no-color']
            stdout, status = Open3.capture2e(env, *cmd, chdir: workspace)
            [stdout, status, json_path]
          end

          def parse_child_results(json_path:, stdout:, status:)
            raw = File.file?(json_path) ? json_load(File.binread(json_path)) : {}
            examples = raw.is_a?(Hash) ? Array(raw[:examples]) : []
            summary = raw.is_a?(Hash) ? raw.fetch(:summary, {}) : {}
            errors = summary.fetch(:errors_outside_of_examples_count, 1)
            pending_count = examples.count { |ex| ex[:status]&.to_sym == :pending }

            checks = examples.to_h do |ex|
              [ex[:id] || ex[:full_description], ex[:status]&.to_sym]
            end

            evidence = examples.map do |ex|
              { rspec_id: ex[:id], description: ex[:full_description], status: ex[:status]&.to_sym,
                exception_class: ex.dig(:exception, :class),
                exception_message_prefix: ex.dig(:exception, :message)&.slice(0, 200) }
            end

            messages = raw.is_a?(Hash) ? Array(raw[:messages]).grep(String) : []
            { checks: checks, exit_code: status.exitstatus, diagnostics: ([stdout] + messages).reject(&:empty?).join("\n"),
              evidence: evidence, example_count: examples.size,
              errors_outside_examples: errors, pending_count: pending_count }
          end

          def classify_result(parsed:, expect_weakness_fail:)
            valid = parsed[:errors_outside_examples].zero? && parsed[:pending_count].zero? &&
                    parsed[:checks].any? && [0, 1].include?(parsed[:exit_code])
            all_pass = valid && parsed[:exit_code].zero? && parsed[:checks].values.all?(:passed)
            any_fail = valid && parsed[:exit_code] == 1 && parsed[:checks].values.any?(:failed)

            if expect_weakness_fail
              parsed.merge(status: any_fail ? :reproduced : :not_reproduced)
            else
              parsed.merge(status: all_pass ? :repaired : :rejected)
            end
          end
        end
      end
    end
  end
end
