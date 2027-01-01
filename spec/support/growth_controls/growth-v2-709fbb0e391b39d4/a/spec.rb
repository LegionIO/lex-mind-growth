# frozen_string_literal: true

# Independent A functional qualification for governance_stats.
# Staged candidate bytes are the only observed implementation.
# This suite grants no admission, review or adoption authority.
require 'securerandom'
require 'legion/extensions/mind_growth'

CANDIDATE_A = File.expand_path(ENV.fetch('GROWTH_CANDIDATE_A', 'candidate_a.rb'), Dir.pwd)
candidate_a_bytes = File.binread(CANDIDATE_A)
raise 'A candidate missing target method' unless candidate_a_bytes.include?('def governance_stats(**)')

$VERBOSE = nil
eval(candidate_a_bytes, TOPLEVEL_BINDING, File.basename(CANDIDATE_A)) # rubocop:disable Security/Eval
$VERBOSE = false

GOVERNANCE_A = Legion::Extensions::MindGrowth::Runners::Governance
PROPOSER_A = Legion::Extensions::MindGrowth::Runners::Proposer
impl = GOVERNANCE_A.instance_method(:governance_stats)
raise 'Candidate bytes not loaded as the observed implementation' unless impl.source_location.first == File.basename(CANDIDATE_A)

RSpec.describe 'independent A functional qualification (governance_stats)' do
  before do
    PROPOSER_A.instance_variable_get(:@proposal_store).set(nil)
    GOVERNANCE_A.instance_variable_get(:@votes_store).set(nil)
  end

  def submit_one(category: :cognition)
    result = PROPOSER_A.propose_concept(name: "a-#{SecureRandom.hex(4)}", category: category,
                                        description: 'candidate qualification', enrich: false)
    proposal = PROPOSER_A.get_proposal_object(result[:proposal][:id])
    GOVERNANCE_A.submit_proposal(proposal_id: proposal.id)
    proposal
  end

  it 'a01 counts a submitted proposal in the pending governance bucket' do
    submit_one
    breakdown = GOVERNANCE_A.governance_stats[:governance_breakdown]
    expect(breakdown[:pending]).to eq(1)
  end

  it 'a02 keeps the pending bucket in step with approved transitions' do
    p1 = submit_one
    p2 = submit_one(category: :safety)
    p3 = submit_one(category: :memory)
    p1.transition!(:approved)
    PROPOSER_A.persist_proposal(p1)
    p2.transition!(:approved)
    PROPOSER_A.persist_proposal(p2)
    breakdown = GOVERNANCE_A.governance_stats[:governance_breakdown]
    expect(breakdown).to eq(pending: 1, approved: 2, rejected: 0, expired: 0)
  end

  it 'a03 mirrors the store tally for the non-pending buckets' do
    p1 = submit_one
    p2 = submit_one(category: :safety)
    p1.transition!(:rejected)
    PROPOSER_A.persist_proposal(p1)
    p2.transition!(:approved)
    PROPOSER_A.persist_proposal(p2)
    store = PROPOSER_A.proposal_stats[:stats][:by_status]
    breakdown = GOVERNANCE_A.governance_stats[:governance_breakdown]
    expect(breakdown.keys.sort).to eq(%i[approved expired pending rejected])
    expect(breakdown[:approved]).to eq(store[:approved] || 0)
    expect(breakdown[:rejected]).to eq(store[:rejected] || 0)
    expect(breakdown[:expired]).to eq(store[:expired] || 0)
  end

  it 'a04 leaves vote tallies untouched by the status buckets' do
    proposal = submit_one
    3.times { |i| GOVERNANCE_A.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "q#{i}") }
    GOVERNANCE_A.vote_on_proposal(proposal_id: proposal.id, vote: :reject, agent_id: 'r0')
    stats = GOVERNANCE_A.governance_stats
    expect(stats[:total_votes]).to eq(4)
    expect(stats[:proposals_with_votes]).to eq(1)
    expect(stats[:vote_summary][proposal.id]).to eq(approve: 3, reject: 1, total: 4)
  end

  it 'a05 reports an all-zero breakdown for an empty store' do
    stats = GOVERNANCE_A.governance_stats
    expect(stats[:success]).to be(true)
    expect(stats[:governance_breakdown]).to eq(pending: 0, approved: 0, rejected: 0, expired: 0)
    expect(stats[:total_votes]).to eq(0)
  end
end
