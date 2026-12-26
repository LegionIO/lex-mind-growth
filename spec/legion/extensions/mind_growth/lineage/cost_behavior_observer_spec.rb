# frozen_string_literal: true

require 'legion/extensions/mind_growth/lineage'

RSpec.describe Legion::Extensions::MindGrowth::Lineage::CostBehaviorObserver do
  subject(:observer) { described_class.new }

  let(:evaluation) do
    {
      binding:       {
        policy: { validation: { llm_review: true } },
        limits: { output_tokens: 2_048 }
      },
      counts:        { examples: 12, failures: 4, pending: 0 },
      evaluation_id: 'evaluation-g0'
    }
  end

  let(:verification) do
    {
      binding:         { limits: { output_tokens: 2_048 } },
      candidate:       { passed: true, verdict: 'approve' },
      qualification:   {
        baseline_counts:  { examples: 12, failures: 4 },
        candidate_counts: { examples: 12, failures: 0 }
      },
      approval:        { passed: true, verdict: 'approved' },
      qualified:       true,
      approved:        true,
      verification_id: 'verification-g1'
    }
  end

  it 'tallies real evaluation and verification record fields by generation' do
    summary = observer.summarize(generation_records: { 'G0' => [evaluation], 'G1' => [verification] })

    expect(summary['G0']).to include(records_total: 1, evaluation_records: 1, verification_records: 0)
    expect(summary['G0'][:model_invocations][:count]).to eq(0)
    expect(summary['G0'][:tokens]).to include(output_token_limit_max: 2_048, usage_total: nil)
    expect(summary['G0'][:behavior][:counts]).to eq(examples: 12, failures: 4, pending: 0)

    expect(summary['G1']).to include(records_total: 1, evaluation_records: 0, verification_records: 1)
    expect(summary['G1'][:model_invocations][:count]).to eq(1)
    expect(summary['G1'][:behavior][:approved_records]).to eq(1)
    expect(summary['G1'][:behavior][:review_verdicts]).to eq('approve' => 1, 'approved' => 1)
  end

  it 'reports behavior deltas in generation order' do
    deltas = observer.behavior_deltas(generation_records: { 'G0' => [evaluation], 'G1' => [verification] })

    expect(deltas).to eq([
                           {
                             from:            'G0',
                             to:              'G1',
                             counts_delta:    { examples: 0, failures: -4, pending: 0 },
                             approved_delta:  1,
                             qualified_delta: 1
                           }
                         ])
  end

  it 'leaves token usage unknown when records contain only output limits' do
    summary = observer.summarize(generation_records: { 'G0' => [evaluation] })

    expect(summary['G0'][:tokens][:usage_fields]).to eq({})
    expect(summary['G0'][:tokens][:usage_total]).to be_nil
  end
end
