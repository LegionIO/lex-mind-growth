# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/runners/analyzer'

RSpec.describe Legion::Extensions::MindGrowth::Runners::Analyzer, '.recommend_revision' do
  # Self's native output for six independent checked checklists, each marked
  # unhelpful on a different topic. The technical win narrowly beats a fresh draft.
  let(:need) do
    { id: Digest::SHA256.hexdigest('need'), scope: Digest::SHA256.hexdigest('owner'), status: 'proposed',
      kind: 'need', domain: 'writing', focus: Digest::SHA256.hexdigest('new topic'),
      source: 'explicit', explicit: true, priority: 1.0, evidence_ids: [Digest::SHA256.hexdigest('request')], options: %w[checklist draft comparison] }
  end
  let(:receipts) { %w[benefit check].flat_map { |kind| Array.new(6) { |i| Digest::SHA256.hexdigest("#{kind}-#{i}") } } }
  let(:fresh) do
    { need_id: need[:id], approach: 'draft', priority: 1.0, score: 0.25, declined: false, awaiting_feedback: false,
      benefit: { estimate: 0.5, reports: 0, same_topic: 0, helpful: 0, declined: false },
      technical: { competence: 0.5, attempts: 0, successes: 0 }, outcome_ids: [] }
  end
  let(:current) do
    fresh.merge(approach: 'checklist', score: 0.257005, outcome_ids: receipts,
                benefit: { estimate: 0.35, reports: 6, same_topic: 0, helpful: 0, declined: false },
                technical: { competence: 0.7343, attempts: 6, successes: 6 })
  end
  let(:other) { fresh.merge(approach: 'comparison') }
  let(:decision) do
    need.slice(:scope, :domain, :focus, :evidence_ids).merge(status: :chosen, reason: :human_benefit, need_id: need[:id], approach: 'checklist',
                                                             outcome_ids: receipts, scores: [current, fresh, other])
  end

  def revision(offer: need, selected: decision)
    described_class.recommend_revision(need: offer, decision: selected)[:candidate]
  end

  it 'reconsiders only this need and preserves the independent receipt IDs on deterministic replay' do
    original = Legion::JSON.dump(decision)
    expected = { need_id: need[:id], previous_approach: 'checklist', approach: 'draft', reason: :revised_after_feedback, outcome_ids: receipts }
    unrelated = fresh.merge(need_id: Digest::SHA256.hexdigest('other need'), score: 0.99)
    expect(revision(selected: decision.merge(scores: [unrelated, *decision[:scores]]))).to eq(expected)
    expect(Legion::Extensions::MindGrowth::Client.new.recommend_revision(need: need, decision: decision)[:candidate]).to eq(expected)
    expect(Legion::JSON.dump(decision)).to eq(original)
  end

  it 'uses only an eligible untried method and never promotes a declined or pending option' do
    waiting = fresh.merge(awaiting_feedback: true)
    expect(revision(selected: decision.merge(scores: [current, waiting, other]))[:approach]).to eq('comparison')
    expect(revision(selected: decision.merge(scores: [current, waiting, other.merge(awaiting_feedback: true)]))).to be_nil
    expect(revision(selected: decision.merge(scores: [current, fresh.merge(declined: true), other]))).to be_nil
  end

  it 'does not overrule preferences, direct grades, helpful results or disabled related-topic transfer' do
    expect(revision(offer: need.merge(preferred_approach: 'checklist'))).to be_nil
    [{ same_topic: 1 }, { helpful: 1 }, { estimate: 0.5 }].each do |change|
      selected = current.merge(benefit: current[:benefit].merge(change))
      expect(revision(selected: decision.merge(scores: [selected, fresh, other]))).to be_nil
    end
  end

  it 'rejects duplicate receipts and never converts an ungraded check into human feedback' do
    omitted = receipts.drop(1)
    partial = current.merge(outcome_ids: omitted, benefit: current[:benefit].merge(reports: 5))
    expect(revision(selected: decision.merge(outcome_ids: omitted, scores: [partial, fresh, other]))).to be_nil
    duplicate = receipts.drop(1) + [receipts.last]
    expect(revision(selected: decision.merge(outcome_ids: duplicate, scores: [current.merge(outcome_ids: duplicate), fresh, other]))).to be_nil
    expect(revision(selected: decision.merge(outcome_ids: receipts.reverse))).to be_nil
  end

  it 'abstains without a warning when Synapse reports a shorter window than the receipts that Self retains' do
    narrowed = current.merge(benefit: current[:benefit].merge(reports: 3, estimate: 0.363636))
    expect(described_class.log).not_to receive(:warn)
    result = described_class.recommend_revision(need: need, decision: decision.merge(scores: [narrowed, fresh, other]))
    expect(result).to eq(success: true, candidate: nil, reason: :insufficient_evidence)
  end

  it 'rejects missing or mixed scope and non-current selections' do
    %i[scope id focus domain evidence_ids].each { |key| expect(revision(offer: need.except(key))).to be_nil }
    expect(revision(offer: need.merge(withdrawn: true))).to be_nil
    expect(revision(selected: decision.merge(status: :abstained))).to be_nil
    expect(revision(selected: decision.merge(scope: need[:focus]))).to be_nil
    expect(revision(selected: decision.merge(scores: [current, fresh.merge(scope: need[:focus]), other]))).to be_nil
    expect(revision(selected: decision.merge(scores: [current, other, fresh]))).to be_nil
  end

  it 'declines malformed or contradictory scores without creating work' do
    [nil, {}, 'text', current.merge(score: Float::NAN), current.merge(outcome_ids: []),
     current.merge(benefit: nil), current.merge(benefit: current[:benefit].merge(estimate: 1.1)),
     current.merge(technical: current[:technical].merge(successes: 5))].each do |row|
      expect(revision(selected: decision.merge(scores: [row, fresh, other]))).to be_nil
    end
  end

  it 'respects live opt-out, evidence and input bounds without retaining state' do
    Legion::Settings.with_overlay(extensions: { mind_growth: { enabled: false } }) { expect(revision).to be_nil }
    [{ min_unhelpful: 7 }, { max_scores: 2 }, { max_options: 2 }, { max_receipts: 10 }].each do |policy|
      Legion::Settings.with_overlay(extensions: { mind_growth: { approach_revision: policy } }) { expect(revision).to be_nil }
    end
    expect(revision).to include(approach: 'draft')
  end

  it 'raises for invalid operator policy' do
    Legion::Settings.with_overlay(extensions: { mind_growth: { approach_revision: { min_unhelpful: 0 } } }) do
      expect { revision }.to raise_error(ArgumentError, /approach_revision.min_unhelpful/)
    end
  end
end
