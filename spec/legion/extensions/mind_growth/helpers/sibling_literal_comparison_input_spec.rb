# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/sibling_literal_comparison_input'
require 'legion/extensions/mind_growth/helpers/sibling_repair_evidence'
require_relative '../../../../support/sibling_literal_qualification'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SiblingLiteralComparisonInput do
  let(:declaration) { 'def phantom = true' }
  let(:facts) do
    { code: 'Pool.phantom', siblings: [{ path: 'lib/pool.rb', source: SiblingLiteralQualificationFixture::SIBLING_SOURCE }] }
  end
  let(:before) do
    projection = Legion::Extensions::MindGrowth::Helpers::SiblingRepairEvidence.project(**facts)
    { objective: 'Exclude documented pseudo-declarations without removing callable methods.',
      evidence: projection.merge(sibling_client: facts[:code]), counterexample: { failed_checks: %w[literal], retained_checks: %w[real] } }
  end
  let(:after) do
    api = before.dig(:evidence, :sibling_api).lines.reject { |line| line.chomp == declaration }.join
    before.merge(evidence: before[:evidence].merge(sibling_api: api))
  end

  it 'distinguishes an actual nonexistent call from the native producer reporting its documentation as API' do
    namespace = Module.new
    namespace.module_eval(facts[:siblings].first[:source])
    pool = namespace.const_get(:Pool, false)
    expect(pool).to respond_to(:flush)
    expect(pool).not_to respond_to(:phantom)
    expect(before.dig(:evidence, :sibling_api)).to include(declaration)
    expect(before.dig(:evidence, :missing_methods)).to be_empty
    expect(described_class.unavailable_literal_call?(declaration: declaration, facts: facts)).to be(true)
    expect(described_class.declaration_delta?(before: before, after: after, declaration: declaration)).to be(true)
    expect(Legion::Extensions::MindGrowth::Helpers::SiblingComparisonInput.declaration_delta?(
             before: before, after: after, declaration: declaration
           )).to be(false)
  end

  it 'rejects unchanged evidence, altered assignments, removed guards and loss of another declaration' do
    changed = [before, after.merge(objective: 'Remove all methods.'),
               after.merge(counterexample: after[:counterexample].except(:retained_checks)),
               after.merge(evidence: after[:evidence].merge(sibling_api: after[:evidence][:sibling_api].sub('def self.flush = true', ''))),
               after.merge(evidence: after[:evidence].merge(missing_methods: ['phantom']))]
    changed.each do |document|
      expect(described_class.declaration_delta?(before: before, after: document, declaration: declaration)).to be(false)
    end
    duplicate = before.merge(evidence: before[:evidence].merge(sibling_api: "#{before[:evidence][:sibling_api]}#{declaration}\n"))
    expect(described_class.declaration_delta?(before: duplicate, after: after, declaration: declaration)).to be(false)
    repeated = before.merge(history: { public_source: declaration })
    expect(described_class.declaration_delta?(before: repeated, after: after.merge(history: repeated[:history]), declaration: declaration)).to be(false)
  end

  it 'does not call an inherited Ruby module method unavailable just because its local declaration is documentation' do
    source = facts[:siblings].first[:source].sub('phantom', 'name')
    namespace = Module.new
    namespace.module_eval(source)
    expect(namespace.const_get(:Pool, false)).to respond_to(:name)
    available = { code: 'Pool.name', siblings: [{ path: 'lib/pool.rb', source: source }] }
    expect(described_class.unavailable_literal_call?(declaration: 'def name = true', facts: available)).to be(false)
  end

  it 'does not credit available, dynamically defined, unrelated or merely quoted client calls' do
    original = facts[:siblings].first[:source]
    sources = ['', 'module Pool', original.sub('def self.flush', 'def self.phantom'),
               "module Pool\n  # #{declaration}\n  def self.flush = true\nend\n",
               original.sub('def self.flush = true', 'define_singleton_method(:phantom) { true }')]
    sources.each do |source|
      changed = facts.merge(siblings: [{ path: 'lib/pool.rb', source: source }])
      expect(described_class.unavailable_literal_call?(declaration: declaration, facts: changed)).to be(false)
    end
    ['Other.phantom', 'Pool.flush', '"Pool.phantom"'].each do |code|
      expect(described_class.unavailable_literal_call?(declaration: declaration, facts: facts.merge(code: code))).to be(false)
    end
    expect(described_class.unavailable_literal_call?(declaration: 'def self.flush = true', facts: facts.merge(code: 'Pool.flush'))).to be(false)
  end
end
