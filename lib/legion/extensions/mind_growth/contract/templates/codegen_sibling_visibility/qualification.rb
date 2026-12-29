# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module CodegenSiblingVisibility
            CONTEXT_SPEC = <<~'RUBY'
              # frozen_string_literal: true

              require 'legion/extensions/mind_growth/helpers/sibling_qualification'

              source = File.binread(ENV.fetch('GROWTH_CANDIDATE_A'))
              sibling = { path: 'lib/pool.rb',
                          source: "module Pool\n  extend self\n  def flush = true\n  private\n  def reserve = true\n" \
                                  "  def self.status = true\n  public\n  def publish = true\nend\n" }
              contract = Legion::Extensions::MindGrowth::Helpers::SiblingQualification.observe(
                role: 'context', source: source, inputs: [{ siblings: [sibling] }]
              ).fetch(:outputs).first

              RSpec.describe 'sibling context private visibility' do
                it('a01') { expect(contract).not_to include('def reserve') }
                it('a02') { expect(contract).to include('def flush') }
                it('a03') { expect(contract).to include('Sibling file: lib/pool.rb') }
                it('a04') { expect(contract).to include('def self.status') }
                it('a05') { expect(contract).to include('def publish') }
              end
            RUBY

            CONTEXT = {
              objective:              'Exclude inaccessible private and protected declarations in extend-self sibling modules while ' \
                                      'preserving public methods, explicit singleton methods and file identity.',
              original:               'declarations = source.to_s.lines.grep(/^ *def [A-Za-z_]/)',
              controls:               {
                known_good: 'declarations = [false].flat_map { |hidden| source.to_s.lines.filter_map { |line| ' \
                            'case line when /^ *(?:private|protected)[ \t]*\r?$/ then (hidden = true) && false ' \
                            'when /^ *public[ \t]*\r?$/ then hidden = false when /^ *def self\./ then line ' \
                            'when /^ *def [A-Za-z_]/ then line unless hidden end } }',
                wrong:      'declarations = []'
              },
              spec:                   CONTEXT_SPEC,
              prelude:                "# frozen_string_literal: true\n",
              checks:                 [
                { id: 'a01', parent_status: :failed,
                  obligation: 'Exclude private instance declarations from the extend-self sibling API contract.' },
                { id: 'a02', parent_status: :retained,
                  obligation: 'Preserve public methods declared before a visibility directive.' },
                { id: 'a03', parent_status: :retained,
                  obligation: 'Preserve the sibling file path in the contract header.' },
                { id: 'a04', parent_status: :retained,
                  obligation: 'Preserve explicit singleton methods declared after a private directive.' },
                { id: 'a05', parent_status: :retained,
                  obligation: 'Preserve instance methods after public resets private visibility.' }
              ],
              structural_symbol_keys: true,
              source_sha256:          '44d85da5bc2650bc214772629a8706e564d379e3fc6802b8597b778e751d6bea'
            }.freeze

            FEEDBACK_SPEC = <<~'RUBY'
              # frozen_string_literal: true

              require 'legion/extensions/mind_growth/helpers/sibling_qualification'

              source = File.binread(ENV.fetch('GROWTH_CANDIDATE_B') { ENV.fetch('GROWTH_CANDIDATE_A') })
              sibling = { path: 'lib/pool.rb',
                          source: "module Pool\n  extend self\n  def flush = true\n  private\n  def reserve = true\n" \
                                  "  def self.status = true\n  public\n  def publish = true\nend\n" }
              inputs = %w[reserve flush invented_api status publish].map do |name|
                { code: "module Client\n  def self.read = Pool.#{name}\nend\n", siblings: [sibling] }
              end
              observations = Legion::Extensions::MindGrowth::Helpers::SiblingQualification.observe(
                role: 'feedback', source: source, inputs: inputs
              ).fetch(:outputs)

              RSpec.describe 'sibling validation private visibility' do
                it('b01') { expect(observations[0]).to include('reserve') }
                it('b02') { expect(observations[1]).to be_empty }
                it('b03') { expect(observations[2]).to include('invented_api') }
                it('b04') { expect(observations[3]).to be_empty }
                it('b05') { expect(observations[4]).to be_empty }
              end
            RUBY

            FEEDBACK = {
              objective:              'Reject calls to private and protected extend-self instance methods while accepting public methods ' \
                                      'and explicit singleton methods, and continuing to reject undefined calls.',
              original:               'names = text.scan(/^ *def (?:self\.)?([a-z_]\w*[?!]?)/).flatten',
              controls:               {
                known_good: 'names = [false].flat_map { |hidden| ' \
                            'text.scan(/^ *(private|protected|public)[ \t]*\r?$|^ *def (?:(self)\.)?([a-z_]\w*[?!]?)/).filter_map { ' \
                            "|visibility, receiver, name| case visibility when 'private', 'protected' then (hidden = true) && false " \
                            "when 'public' then hidden = false else receiver ? name : (name unless hidden) end } }",
                wrong:      'names = []'
              },
              spec:                   FEEDBACK_SPEC,
              prelude:                "# frozen_string_literal: true\n",
              checks:                 [
                { id: 'b01', parent_status: :failed,
                  obligation: 'Reject explicit receiver calls to private extend-self instance methods.' },
                { id: 'b02', parent_status: :retained,
                  obligation: 'Accept public methods declared before a visibility directive.' },
                { id: 'b03', parent_status: :retained,
                  obligation: 'Continue rejecting methods the sibling does not define.' },
                { id: 'b04', parent_status: :retained,
                  obligation: 'Accept explicit singleton methods after a private directive.' },
                { id: 'b05', parent_status: :retained,
                  obligation: 'Accept instance methods after public resets private visibility.' }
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
