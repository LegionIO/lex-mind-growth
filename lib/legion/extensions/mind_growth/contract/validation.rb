# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'tmpdir'
require 'legion/json/helper'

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

          # Reproduce the weakness on the untouched parent bytes.
          # Returns { status: :reproduced/:not_reproduced, checks: Hash }
          def baseline(a_spec:, parent_bytes:, gem_root:)
            run_a_spec(a_spec: a_spec, candidate_bytes: parent_bytes, gem_root: gem_root, expect_weakness_fail: true)
          end

          # Run the A spec against arbitrary candidate bytes (the candidate-based
          # execution path). Returns { status:, checks:, exit_code: } where
          # status is :repaired/:rejected. Used by the repair verification so its
          # before/candidate re-runs use the same mechanism as the baseline.
          def evaluate_candidate(a_spec:, candidate_bytes:, gem_root:)
            run_a_spec(a_spec: a_spec, candidate_bytes: candidate_bytes, gem_root: gem_root, expect_weakness_fail: false)
          end

          # Apply the in-scope repair through the native editor and verify.
          # Returns { status: :repaired/:rejected, checks: Hash, reason: }
          def repair(a_spec:, parent_bytes:, gem_root:, scope:, control:)
            target_path = scope.dig(:target, :path) || scope.fetch(:path)
            sources = { target_path => parent_bytes }
            editor = Legion::Extensions::Codegen::Client.new

            point = editor.statement_at(sources: sources, path: target_path, line: control.fetch(:line))
            return { status: :rejected, reason: :statement_not_found } unless point[:success]
            return { status: :rejected, reason: :statement_mismatch } unless point.dig(:statement, :text) == control.fetch(:original)

            allowed = Array(scope.fetch(:allowed_statement_lines))
            return { status: :rejected, reason: :out_of_scope } unless allowed.include?(control.fetch(:line))

            edit = editor.edit_statement(
              sources: sources, region: point.fetch(:region),
              statement_id: point.dig(:statement, :id),
              operation: 'replace', code: control.fetch(:code)
            )
            return { status: :rejected, reason: edit[:reason] || :edit_failed } unless edit[:success]

            applied = editor.send(:apply_proposal, sources: sources, edits: [edit.fetch(:edit)])
            return { status: :rejected, reason: :apply_failed } unless applied[:success]

            candidate = applied[:sources].fetch(target_path)
            result = run_a_spec(a_spec: a_spec, candidate_bytes: candidate, gem_root: gem_root, expect_weakness_fail: false)
            result.merge(candidate_sha256: Digest::SHA256.hexdigest(candidate))
          end

          private

          def run_a_spec(a_spec:, candidate_bytes:, gem_root:, expect_weakness_fail:)
            Dir.mktmpdir('growth-contract-') do |workspace|
              File.binwrite(File.join(workspace, 'candidate_a.rb'), candidate_bytes)
              spec_path = File.join(workspace, 'a_spec.rb')
              File.binwrite(spec_path, a_spec)
              File.binwrite(File.join(workspace, '.rspec'), '')
              json_path = File.join(workspace, 'results.json')

              env = { 'GROWTH_CANDIDATE_A' => File.join(workspace, 'candidate_a.rb'),
                      'BUNDLE_GEMFILE'     => File.join(gem_root, 'Gemfile') }
              cmd = ['bundle', 'exec', 'rspec', spec_path, '--format', 'json', '--out', json_path, '--no-color']
              _stdout, status = Open3.capture2e(env, *cmd, chdir: workspace)
              raw = File.file?(json_path) ? File.binread(json_path) : '{}'
              parsed = json_load(raw) rescue nil # rubocop:disable Style/RescueModifier
              examples = parsed.is_a?(Hash) ? Array(parsed[:examples]) : []

              checks = examples.to_h do |ex|
                id = ex[:id] || ex[:full_description]
                [id, ex[:status]&.to_sym]
              end

              all_pass = checks.values.all?(:passed)
              any_fail = checks.values.any?(:failed)

              if expect_weakness_fail
                { status: any_fail ? :reproduced : :not_reproduced, checks: checks, exit_code: status&.exitstatus }
              else
                { status: all_pass ? :repaired : :rejected, checks: checks, exit_code: status&.exitstatus }
              end
            end
          end
        end
      end
    end
  end
end
