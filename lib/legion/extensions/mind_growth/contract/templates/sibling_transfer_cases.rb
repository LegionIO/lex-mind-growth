# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/contract/templates/sibling_cases/clients'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          # Three disjoint C cases for the codegen_sibling_v1 transfer panel.
          # Each exercises a real false-rejection pattern where SiblingContext
          # (A) omits accessor declarations and the broken client misroutes a
          # call that SiblingValidation (B) can verify.
          module SiblingTransferCases
            include Clients
            include Legion::JSON::Helper
            extend self

            FILE_KEYS = %i[source_file scope_file mapping_file spec_file control_file prelude_file sealed_data_file].freeze

            def cases
              [dispatch, routing, redaction].freeze
            end

            def case_manifest(rows:)
              {
                schema_version: 1,
                cases:          rows.map { |row| manifest_row(row: row) }
              }
            end

            private

            def manifest_row(row:)
              {
                case_id:           row.fetch(:case_id),
                module:            row.fetch(:owner),
                source_path:       row.fetch(:source_path),
                required_checks:   row.fetch(:required_checks),
                regression_checks: row.fetch(:regression_checks),
                required_vectors:  row.fetch(:required_vectors),
                files:             FILE_KEYS.to_h do |key|
                  pin = row.fetch(key)
                  [key, pin.slice(:path, :sha256).merge(path: pin.fetch(:path).delete_prefix('transfer/'))]
                end
              }
            end

            def build_case(case_id:, owner:, client:, siblings:, objective:, failures:, protected_groups:)
              source = (siblings.map { |s| s[:source] } + [client]).join("\n")

              check_ids = []
              regression_ids = []
              checks = build_checks(case_id: case_id, failures: failures, protected_groups: protected_groups,
                                    check_ids: check_ids, regression_ids: regression_ids)
              total_vectors = checks.sum { |c| c[:vectors].size }

              sealed_bytes = json_dump({ checks: checks })
              sealed_sha = sha(sealed_bytes)

              spec_code = build_spec(case_id: case_id, owner: owner, check_ids: check_ids,
                                     regression_ids: regression_ids, total_vectors: total_vectors,
                                     sealed_sha: sealed_sha)
              spec_sha = sha(spec_code)

              mapping_checks = check_ids.each_with_index.map do |cid, idx|
                native_id = "./spec/generated_spec.rb[1:#{idx + 1}]"
                { check_id: cid, native_rspec_id: native_id,
                  opaque_example_id: sha(json_dump([spec_sha, native_id])) }
              end

              source_sha = sha(source)
              scope = { case_id: case_id, source: 'operator', objective: objective,
                        source_path: 'source.rb', source_sha256: source_sha,
                        files: [{ path: 'source.rb', sha256: source_sha }],
                        module: owner, method: 'call',
                        public_siblings: siblings.map { |s| s.slice(:path, :source) } }

              {
                case_id:  case_id,
                metadata: { owner: owner, module: owner, method: 'call', source_path: 'source.rb',
                            required_checks: check_ids, regression_checks: regression_ids,
                            required_vectors: total_vectors },
                files:    {
                  source_file:      { path: 'source.rb', bytes: source },
                  scope_file:       { path: 'scope.json', bytes: json_dump(scope) },
                  mapping_file:     { path: 'mapping.json', bytes: json_dump({ required_checks: mapping_checks }) },
                  spec_file:        { path: 'spec.rb', bytes: spec_code },
                  control_file:     { path: 'control.json', bytes: json_dump({ required_examples: check_ids.size }) },
                  prelude_file:     { path: 'setup.preload.rb', bytes: "# frozen_string_literal: true\n" },
                  sealed_data_file: { path: 'sealed.json', bytes: sealed_bytes }
                }
              }
            end

            public :build_case

            def build_checks(case_id:, failures:, protected_groups:, check_ids:, regression_ids:)
              checks = []
              fail_id = "#{case_id}.a"
              check_ids << fail_id
              checks << { id: fail_id, vectors: failures.map { |v| v.slice(:input, :expected) } }

              protected_groups.each_with_index do |group, idx|
                prot_id = "#{case_id}.#{(98 + idx).chr}"
                check_ids << prot_id
                regression_ids << prot_id
                checks << { id: prot_id, vectors: group.map { |v| v.slice(:input, :expected) } }
              end
              checks
            end

            def build_spec(case_id:, owner:, check_ids:, regression_ids:, total_vectors:, sealed_sha:)
              checks_literal = check_ids.map { |id| "'#{id}'" }.join(', ')
              regression_literal = regression_ids.map { |id| "'#{id}'" }.join(', ')
              expectations = check_ids.each_with_index.map do |cid, idx|
                "  it('#{cid}') { expect(@result.fetch(:checks).fetch(#{idx})).to eq(id: '#{cid}', passed: true) }"
              end.join("\n")
              <<~RUBY
                # frozen_string_literal: true

                require 'digest/sha2'
                require 'legion/extensions/mind_growth/helpers/transfer_verifier'

                RSpec.describe '#{case_id} sealed transfer' do
                  before(:context) do
                    source = File.binread('generated.rb')
                    @result = Legion::Extensions::MindGrowth::Helpers::TransferVerifier.verify_staged(
                      case_id: '#{case_id}', module_name: '#{owner}',
                      required_checks: [#{checks_literal}],
                      regression_checks: [#{regression_literal}],
                      required_vectors: #{total_vectors},
                      source: source, source_sha256: Digest::SHA256.hexdigest(source),
                      sealed_data: { path: 'tmp/transfer-data.json', sha256: '#{sealed_sha}' }
                    )
                  end

                #{expectations}
                end
              RUBY
            end

            def sha(bytes) = Digest::SHA256.hexdigest(bytes)
          end
        end
      end
    end
  end
end
