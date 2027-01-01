# frozen_string_literal: true

require 'legion/extensions/mind_growth/contract/templates/codegen_sibling'

# Unregistered author controls. These do not authorize a production episode.
module SiblingLiteralQualificationFixture
  SIBLING_SOURCE = <<~RUBY
    module Pool
      DOCUMENTATION = <<~NOTE
        def phantom = true
      NOTE
      def self.flush = true
    end
  RUBY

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

  CONTEXT_CONTROL = 'declarations = source.to_s.lines.grep(/^ *def [A-Za-z_]/).reject { |line| ' \
                    'source.to_s.lines.take(source.to_s.lines.find_index(line)).grep(/<<[-~]?[A-Z]\w*/).size > ' \
                    'source.to_s.lines.take(source.to_s.lines.find_index(line)).grep(/^[ \t]*[A-Z]\w*[ \t]*\r?$/).size }'

  FEEDBACK_CONTROL = 'names = text.scan(/<<[-~]?([A-Z]\w*)\r?\n.*?^[ \t]*\1[ \t]*\r?$|^ *def (?:self\.)?([a-z_]\w*[?!]?)/m).filter_map(&:last)'

  RECIPES = {
    context:  {
      original: 'declarations = source.to_s.lines.grep(/^ *def [A-Za-z_]/)',
      spec:     CONTEXT_SPEC, controls: { known_good: CONTEXT_CONTROL, wrong: 'declarations = []' }
    },
    feedback: {
      original: 'names = text.scan(/^ *def (?:self\.)?([a-z_]\w*[?!]?)/).flatten',
      spec:     FEEDBACK_SPEC, controls: { known_good: FEEDBACK_CONTROL, wrong: 'names = []' }
    }
  }.freeze
end
