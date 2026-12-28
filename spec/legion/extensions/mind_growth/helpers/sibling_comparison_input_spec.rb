# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/sibling_comparison_input'
require 'legion/extensions/mind_growth/helpers/sibling_repair_evidence'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SiblingComparisonInput do
  let(:declaration) { 'attr_reader :lease_count' }
  let(:facts) do
    source = "module Pool\n  class << self\n    #{declaration}\n    def flush = true\n  end\nend\n"
    { code: 'Pool.lease_count', siblings: [{ path: 'lib/pool.rb', source: source }] }
  end
  let(:projection) { Legion::Extensions::MindGrowth::Helpers::SiblingRepairEvidence.project(**facts) }
  let(:before) do
    { objective: 'Preserve the existing API and reject invented calls.',
      evidence: projection.merge(sibling_client: facts[:code]), counterexample: { failed_checks: %w[missing], retained_checks: %w[guard] } }
  end
  let(:after) do
    text = projection[:sibling_api].sub('def flush = true', "#{declaration}\ndef flush = true")
    before.merge(evidence: before[:evidence].merge(sibling_api: text))
  end

  it 'refuses to credit a declaration already delivered through another approved field' do
    earlier = before.merge(history: { public_source: "module Pool\n  #{declaration}\nend" })
    duplicate = after.merge(history: earlier[:history])
    expect(described_class.declaration_delta?(before: earlier, after: duplicate, declaration: declaration)).to be(false)
  end

  it 'rejects a changed assignment, removed guard, duplicate declaration and truncated contract' do
    api = after.dig(:evidence, :sibling_api)
    [after.merge(objective: 'Change the existing API.'),
     after.merge(counterexample: after[:counterexample].except(:retained_checks)),
     after.merge(evidence: after[:evidence].merge(sibling_api: "#{api}#{declaration}\n")),
     after.merge(evidence: after[:evidence].merge(sibling_api: api.sub('def flush = true', '')))].each do |changed|
      expect(described_class.declaration_delta?(before: before, after: changed, declaration: declaration)).to be(false)
    end
  end

  it 'requires both real calls, their returned values and an unchanged delivered client to grant invocation credit' do
    recorder = Legion::Extensions::MindGrowth::Helpers::SiblingRepairInvocation
    scope = { sibling_evidence: facts }
    discarded = recorder.capture(scope: scope) do
      evidence = Legion::Extensions::MindGrowth::Helpers::SiblingRepairEvidence.project(**facts)
      { success: true, input: Legion::JSON.dump({ evidence: evidence.merge(sibling_client: 'Pool.flush') }), mechanism: {} }
    end
    expect(discarded).to include(success: false, reason: :unverified_sibling_evidence)
    saved = Legion::JSON.dump(before)
    missing = recorder.capture(scope: scope) do
      { success: true, input: saved, mechanism: {} }
    end
    expect(missing).to include(success: false, reason: :unverified_sibling_evidence)
  end
end
