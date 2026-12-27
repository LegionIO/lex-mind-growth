# frozen_string_literal: true

# Independent B functional qualification: the stats contract that the A
# breakdown reads.  Pins the by_status tally to the proposals' own statuses.
require 'legion/json'
require 'legion/extensions/mind_growth'

RSpec.describe 'independent B functional qualification (proposal store stats)' do
  def fresh_store
    Legion::Extensions::MindGrowth::Helpers::ProposalStore.new(rehydrate: false)
  end

  def make_proposal(store:, status: :proposed, category: :cognition)
    proposal = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
      name: "b-#{SecureRandom.hex(4)}", module_name: 'BExample',
      category: category, description: 'qualification'
    )
    proposal.transition!(status) if status != :proposed
    store.store(proposal)
    proposal
  end

  it 'b01 reports the exact total and per-status tally' do
    store = fresh_store
    make_proposal(store: store, status: :evaluating)
    make_proposal(store: store, status: :approved)
    make_proposal(store: store)
    stats = store.stats
    expect(stats[:total]).to eq(3)
    expect(stats[:by_status]).to eq(evaluating: 1, approved: 1, proposed: 1)
  end

  it 'b02 keeps the tally derived from proposal status alone' do
    store = fresh_store
    make_proposal(store: store, status: :evaluating)
    make_proposal(store: store, status: :evaluating)
    stats = store.stats
    expect(stats[:by_status]).to eq(evaluating: 2)
    expect(stats[:by_status].key?(:pending)).to be(false)
    expect(stats[:unavailable_builds]).to eq(0)
  end

  it 'b03 counts unavailable builds only for build_failed with a stage' do
    store = fresh_store
    healthy = make_proposal(store: store, status: :approved)
    failed = make_proposal(store: store)
    failed.transition!(:build_failed, unavailable_stage: { stage: 'build' })
    store.update(failed)
    stats = store.stats
    expect(stats[:total]).to eq(2)
    expect(stats[:unavailable_builds]).to eq(1)
    expect(stats[:by_status]).to eq(approved: 1, build_failed: 1)
  end
end
