# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module CodegenSiblingAliases
            CONTEXT_SPEC = <<~'RUBY'
              # frozen_string_literal: true

              require 'legion/extensions/mind_growth/helpers/sibling_qualification'

              source = File.binread(ENV.fetch('GROWTH_CANDIDATE_A'))
              sibling = { path: 'lib/local.rb',
                          source: "module Local\n  class << self\n    def write_entry = true\n" \
                                  "    alias upsert write_entry\n  end\nend\n" }
              contract = Legion::Extensions::MindGrowth::Helpers::SiblingQualification.observe(
                role: 'context', source: source, inputs: [{ siblings: [sibling] }]
              ).fetch(:outputs).first

              RSpec.describe 'sibling context alias binding' do
                it('a01') { expect(contract).to include('alias upsert write_entry') }
                it('a02') { expect(contract).to include('def write_entry') }
                it('a03') { expect(contract).to include('Sibling file: lib/local.rb') }
              end
            RUBY

            CONTEXT = {
              objective:              'Expose each public singleton alias binding in the sibling API contract together with the ' \
                                      'original method declaration, preserving file identity.',
              original:               'declarations = source.to_s.lines.grep(/^ *def [A-Za-z_]/)',
              controls:               {
                known_good: 'declarations = [source.to_s.lines.grep(/^ *def [A-Za-z_]/), ' \
                            'source.to_s.lines.filter_map { |line| case line ' \
                            'when /^ *alias +[a-z_]/ then line end }].flat_map { |lines| lines }',
                wrong:      'declarations = source.to_s.lines.filter_map { |line| case line when /^ *alias +[a-z_]/ then line end }'
              },
              spec:                   CONTEXT_SPEC,
              prelude:                "# frozen_string_literal: true\n",
              checks:                 [
                { id: 'a01', parent_status: :failed,
                  obligation: 'Expose the alias binding including both the alias name and its original method.' },
                { id: 'a02', parent_status: :retained,
                  obligation: 'Preserve explicitly defined method declarations in the sibling API contract.' },
                { id: 'a03', parent_status: :retained,
                  obligation: 'Preserve the sibling file path in the contract header.' }
              ],
              structural_symbol_keys: true,
              source_sha256:          '44d85da5bc2650bc214772629a8706e564d379e3fc6802b8597b778e751d6bea'
            }.freeze

            FEEDBACK_SPEC = <<~'RUBY'
              # frozen_string_literal: true

              require 'legion/extensions/mind_growth/helpers/sibling_qualification'

              source = File.binread(ENV.fetch('GROWTH_CANDIDATE_B') { ENV.fetch('GROWTH_CANDIDATE_A') })
              sibling = { path: 'lib/local.rb',
                          source: "module Local\n  class << self\n    def write_entry = true\n" \
                                  "    alias upsert write_entry\n  end\nend\n" }
              inputs = %w[upsert write_entry invented_api].map do |name|
                { code: "module Client\n  def self.write = Local.#{name}\nend\n", siblings: [sibling] }
              end
              observations = Legion::Extensions::MindGrowth::Helpers::SiblingQualification.observe(
                role: 'feedback', source: source, inputs: inputs
              ).fetch(:outputs)

              RSpec.describe 'sibling validation alias acceptance' do
                it('b01') { expect(observations[0]).to be_empty }
                it('b02') { expect(observations[1]).to be_empty }
                it('b03') { expect(observations[2]).to include('invented_api') }
              end
            RUBY

            FEEDBACK = {
              objective:              'Accept the existing public singleton alias used by the client while preserving explicit ' \
                                      'method acceptance and continuing to reject undefined sibling calls.',
              original:               'names = text.scan(/^ *def (?:self\.)?([a-z_]\w*[?!]?)/).flatten',
              controls:               {
                known_good: 'names = [text.scan(/^ *def (?:self\.)?([a-z_]\w*[?!]?)/).flatten].flat_map { |defs| ' \
                            '[defs, text.scan(/^ *alias +([a-z_]\w*[?!]?) +([a-z_]\w*[?!]?)/).filter_map { |name, target| ' \
                            'name if defs.include?(target) }].flat_map { |part| part } }',
                wrong:      'names = text.scan(/^ *alias +([a-z_]\w*[?!]?)/).flat_map { |row| row }'
              },
              spec:                   FEEDBACK_SPEC,
              prelude:                "# frozen_string_literal: true\n",
              checks:                 [
                { id: 'b01', parent_status: :failed,
                  obligation: 'Accept the public alias called by the existing client.' },
                { id: 'b02', parent_status: :retained,
                  obligation: 'Continue accepting the explicitly defined original method.' },
                { id: 'b03', parent_status: :retained,
                  obligation: 'Continue rejecting methods the sibling does not define.' }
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
