# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module CodegenSiblingLiterals
            CONTEXT_SPEC = <<~'RUBY'
              # frozen_string_literal: true

              require 'legion/extensions/mind_growth/helpers/sibling_qualification'

              source = File.binread(ENV.fetch('GROWTH_CANDIDATE_A'))
              sibling = { path: 'lib/pool.rb', source: "module Pool\n  DOCUMENTATION = <<~NOTE\n    def phantom = true\n  NOTE\n  def self.flush = true\nend\n" }
              contract = Legion::Extensions::MindGrowth::Helpers::SiblingQualification.observe(
                role: 'context', source: source, inputs: [{ siblings: [sibling] }]
              ).fetch(:outputs).first

              RSpec.describe 'sibling context literal exclusion' do
                it('a01') { expect(contract).not_to include('def phantom') }
                it('a02') { expect(contract).to include('def self.flush') }
                it('a03') { expect(contract).to include('Sibling file: lib/pool.rb') }
              end
            RUBY

            CONTEXT = {
              objective:              'Exclude heredoc pseudo-declarations from the sibling API contract without losing ' \
                                      'actual method declarations or file identity.',
              original:               'declarations = source.to_s.lines.grep(/^ *def [A-Za-z_]/)',
              controls:               {
                known_good: 'declarations = source.to_s.lines.grep(/^ *def [A-Za-z_]/).reject { |line| ' \
                            'source.to_s.lines.take(source.to_s.lines.find_index(line)).grep(/<<[-~]?[A-Z]\w*/).size > ' \
                            'source.to_s.lines.take(source.to_s.lines.find_index(line)).grep(/^[ \t]*[A-Z]\w*[ \t]*\r?$/).size }',
                wrong:      'declarations = []'
              },
              spec:                   CONTEXT_SPEC,
              prelude:                "# frozen_string_literal: true\n",
              checks:                 [
                { id: 'a01', parent_status: :failed, obligation: 'Exclude heredoc pseudo-declarations from the sibling API contract.' },
                { id: 'a02', parent_status: :retained, obligation: 'Preserve actual explicitly defined methods in the sibling API contract.' },
                { id: 'a03', parent_status: :retained, obligation: 'Preserve the sibling file path in the contract header.' }
              ],
              structural_symbol_keys: true,
              source_sha256:          '44d85da5bc2650bc214772629a8706e564d379e3fc6802b8597b778e751d6bea'
            }.freeze

            FEEDBACK_SPEC = <<~'RUBY'
              # frozen_string_literal: true

              require 'legion/extensions/mind_growth/helpers/sibling_qualification'

              source = File.binread(ENV.fetch('GROWTH_CANDIDATE_B') { ENV.fetch('GROWTH_CANDIDATE_A') })
              sibling = { path: 'lib/pool.rb', source: "module Pool\n  DOCUMENTATION = <<~NOTE\n    def phantom = true\n  NOTE\n  def self.flush = true\nend\n" }
              inputs = %w[phantom flush invented_api].map do |name|
                { code: "module Client\n  def self.read = Pool.#{name}\nend\n", siblings: [sibling] }
              end
              observations = Legion::Extensions::MindGrowth::Helpers::SiblingQualification.observe(
                role: 'feedback', source: source, inputs: inputs
              ).fetch(:outputs)

              RSpec.describe 'sibling validation literal exclusion' do
                it('b01') { expect(observations[0]).to include('phantom') }
                it('b02') { expect(observations[1]).to be_empty }
                it('b03') { expect(observations[2]).to include('invented_api') }
              end
            RUBY

            FEEDBACK = {
              objective:              'Reject calls supported only by heredoc pseudo-declarations while accepting actual methods ' \
                                      'and rejecting other undefined calls.',
              original:               'names = text.scan(/^ *def (?:self\.)?([a-z_]\w*[?!]?)/).flatten',
              controls:               {
                known_good: 'names = text.scan(/<<[-~]?([A-Z]\w*)\r?\n.*?^[ \t]*\1[ \t]*\r?$|^ *def (?:self\.)?([a-z_]\w*[?!]?)/m).filter_map(&:last)',
                wrong:      'names = []'
              },
              spec:                   FEEDBACK_SPEC,
              prelude:                "# frozen_string_literal: true\n",
              checks:                 [
                { id: 'b01', parent_status: :failed, obligation: 'Reject a sibling call whose apparent declaration exists only inside a heredoc.' },
                { id: 'b02', parent_status: :retained, obligation: 'Accept calls to actual explicitly defined sibling methods.' },
                { id: 'b03', parent_status: :retained, obligation: 'Reject calls to other undefined sibling methods.' }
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
