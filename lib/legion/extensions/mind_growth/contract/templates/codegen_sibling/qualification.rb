# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module CodegenSibling
            # A role: SiblingContext#defined_method_lines omits accessor declarations.
            # Parent grep matches only `def` lines; accessor-declared methods are invisible
            # to the sibling API contract the proposer receives.
            CONTEXT_SPEC = <<~'RUBY'
              # frozen_string_literal: true

              require 'legion/extensions/mind_growth/helpers/sibling_qualification'

              source = File.binread(ENV.fetch('GROWTH_CANDIDATE_A'))
              sibling = { path: 'lib/pool.rb', source: "module Pool\n  class << self\n    attr_reader :lease_limit\n    def flush = true\n  end\nend\n" }
              contract = Legion::Extensions::MindGrowth::Helpers::SiblingQualification.observe(
                role: 'context', source: source, inputs: [{ siblings: [sibling] }]
              ).fetch(:outputs).first

              RSpec.describe 'sibling API context declarations' do
                it('a01') { expect(contract).to include('attr_reader :lease_limit') }
                it('a02') { expect(contract).to include('def flush') }
                it('a03') { expect(contract).to include('Sibling file: lib/pool.rb') }
              end
            RUBY

            CONTEXT = {
              objective:              'Include accessor declarations in the native sibling API contract so the proposer sees every callable method.',
              original:               'declarations = source.to_s.lines.grep(/^ *def [A-Za-z_]/)',
              controls:               {
                known_good: 'declarations = source.to_s.lines.grep(/^ *(?:def [A-Za-z_]|(?:m|c)?attr_(?:reader|writer|accessor)\b)/)',
                wrong:      'declarations = source.to_s.lines.grep(/^ *attr_/)'
              },
              spec:                   CONTEXT_SPEC,
              prelude:                "# frozen_string_literal: true\n",
              checks:                 [
                { id: 'a01', parent_status: :failed, obligation: 'Report accessor-declared methods in the sibling API contract.' },
                { id: 'a02', parent_status: :retained,  obligation: 'Preserve explicitly defined method names in the contract.' },
                { id: 'a03', parent_status: :retained,  obligation: 'Include the sibling file path in the contract header.' }
              ],
              structural_symbol_keys: true,
              source_sha256:          '44d85da5bc2650bc214772629a8706e564d379e3fc6802b8597b778e751d6bea'
            }.freeze

            # B role: SiblingValidation#defined_method_names regex misses attr_reader/attr_writer.
            # The scan uses `attr_(?:read|write|accessor)s?` which matches attr_read(s)/attr_write(s)
            # but NOT attr_reader/attr_writer. Calls to accessor-declared sibling methods are
            # falsely rejected as undefined by cross_file_api_mismatches.
            FEEDBACK_SPEC = <<~'RUBY'
              # frozen_string_literal: true

              require 'legion/extensions/mind_growth/helpers/sibling_qualification'

              source = File.binread(ENV.fetch('GROWTH_CANDIDATE_B') { ENV.fetch('GROWTH_CANDIDATE_A') })
              sibling = { path: 'lib/pool.rb', source: "module Pool\n  class << self\n    attr_reader :lease_limit\n    def flush = true\n  end\nend\n" }
              inputs = %w[lease_limit flush invented_api].map do |name|
                { code: "module Client\n  def self.read = Pool.#{name}\nend\n", siblings: [sibling] }
              end
              observations = Legion::Extensions::MindGrowth::Helpers::SiblingQualification.observe(
                role: 'feedback', source: source, inputs: inputs
              ).fetch(:outputs)

              RSpec.describe 'sibling API validation of accessor-declared methods' do
                it('b01') { expect(observations[0]).to be_empty }
                it('b02') { expect(observations[1]).to be_empty }
                it('b03') { expect(observations[2]).to include('invented_api') }
              end
            RUBY

            FEEDBACK = {
              objective:              'Stop rejecting the existing sibling API used by the failing client. Keep rejecting undefined calls.',
              original:               'declarations = text.scan(/^ *m?attr_(?:read|write|accessor)s? +(.*)$/).flatten',
              controls:               {
                known_good: 'declarations = text.scan(/^ *m?attr_(?:reader|writer|accessor) +(.*)$/).flatten',
                wrong:      'declarations = text.scan(/^ *m?attr_(?:read|write|accessor) +(.*)$/).flatten'
              },
              spec:                   FEEDBACK_SPEC,
              prelude:                "# frozen_string_literal: true\n",
              checks:                 [
                { id: 'b01', parent_status: :failed, obligation: 'Accept the supported sibling call in the reported client.' },
                { id: 'b02', parent_status: :retained,  obligation: 'Accept calls to explicitly defined methods on the sibling.' },
                { id: 'b03', parent_status: :retained,  obligation: 'Reject calls to methods the sibling does not define.' }
              ],
              structural_symbol_keys: true,
              source_sha256:          '1cab2cda1e79d7bf8dfeb59902bb7ac75d757714a1b24fe35c753a85af6d9480'
            }.freeze
          end
        end
      end
    end
  end
end
