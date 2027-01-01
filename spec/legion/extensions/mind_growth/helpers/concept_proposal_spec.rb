# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ConceptProposal do
  let(:valid_params) do
    {
      name:        'lex-attention',
      module_name: 'Attention',
      category:    :cognition,
      description: 'Attention gating for cognitive load management'
    }
  end

  subject(:proposal) { described_class.new(**valid_params) }

  describe '#initialize' do
    it 'assigns a UUID id' do
      expect(proposal.id).to match(/\A[0-9a-f-]{36}\z/)
    end

    it 'sets name' do
      expect(proposal.name).to eq('lex-attention')
    end

    it 'sets module_name' do
      expect(proposal.module_name).to eq('Attention')
    end

    it 'converts category to symbol' do
      expect(proposal.category).to eq(:cognition)
    end

    it 'sets description' do
      expect(proposal.description).to eq('Attention gating for cognitive load management')
    end

    it 'defaults metaphor to nil' do
      expect(proposal.metaphor).to be_nil
    end

    it 'defaults helpers to empty array' do
      expect(proposal.helpers).to eq([])
    end

    it 'defaults runner_methods to empty array' do
      expect(proposal.runner_methods).to eq([])
    end

    it 'defaults rationale to nil' do
      expect(proposal.rationale).to be_nil
    end

    it 'initializes scores to empty hash' do
      expect(proposal.scores).to eq({})
    end

    it 'sets initial status to :proposed' do
      expect(proposal.status).to eq(:proposed)
    end

    it 'defaults origin to :proposer' do
      expect(proposal.origin).to eq(:proposer)
    end

    it 'sets created_at to a Time' do
      expect(proposal.created_at).to be_a(Time)
    end

    it 'leaves evaluated_at nil' do
      expect(proposal.evaluated_at).to be_nil
    end

    it 'leaves built_at nil' do
      expect(proposal.built_at).to be_nil
    end

    it 'accepts optional metaphor' do
      p = described_class.new(**valid_params, metaphor: 'spotlight')
      expect(p.metaphor).to eq('spotlight')
    end

    it 'accepts optional rationale' do
      p = described_class.new(**valid_params, rationale: 'fills gap in model')
      expect(p.rationale).to eq('fills gap in model')
    end

    it 'accepts custom origin' do
      p = described_class.new(**valid_params, origin: :manual)
      expect(p.origin).to eq(:manual)
    end
  end

  describe '#evaluate!' do
    let(:passing_scores) do
      Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.75] }
    end

    let(:failing_scores) do
      Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.5] }
    end

    it 'sets scores' do
      proposal.evaluate!(passing_scores)
      expect(proposal.scores).to eq(passing_scores)
      expect(proposal.score_source).to eq(:supplied)
    end

    it 'preserves direct dimension keywords and rejects forged legacy provenance before changing a score' do
      proposal.evaluate!(**passing_scores)
      expect(proposal).to be_passing_evaluation
      expect { proposal.evaluate!(scores: failing_scores, score_source: :legacy_unknown) }.to raise_error(ArgumentError, /source/)
      expect(proposal.scores).to eq(passing_scores)
      expect(proposal.score_source).to eq(:supplied)
    end

    it 'sets evaluated_at' do
      proposal.evaluate!(passing_scores)
      expect(proposal.evaluated_at).to be_a(Time)
    end

    it 'allows stricter evaluation and automatic approval without stale thresholds' do
      stricter = { min_dimension_score: 0.8, auto_approve_threshold: 0.99 }
      high = passing_scores.transform_values { 0.95 }
      Legion::Settings.with_overlay(extensions: { mind_growth: { governance: stricter } }) do
        proposal.evaluate!(passing_scores)
        expect(proposal.status).to eq(:rejected)
        expect(proposal).not_to be_passing_evaluation
        proposal.evaluate!(high)
        expect(proposal.status).to eq(:approved)
        expect(proposal).not_to be_auto_approvable
      end
      expect(proposal).to be_auto_approvable
    end

    it 'rejects invalid or weaker thresholds before mutating the proposal' do
      [{ min_dimension_score: 0.59 }, { auto_approve_threshold: 0.89 }, { min_dimension_score: 0.95, auto_approve_threshold: 0.94 },
       { min_dimension_score: nil }, { auto_approve_threshold: Float::INFINITY }].each do |invalid|
        Legion::Settings.with_overlay(extensions: { mind_growth: { governance: invalid } }) do
          expect { proposal.evaluate!(passing_scores) }.to raise_error(ArgumentError, /governance\./)
        end
      end
      expect(proposal.status).to eq(:proposed)
      expect(proposal.scores).to be_empty
    end

    it 'approves when all scores meet the minimum' do
      proposal.evaluate!(passing_scores)
      expect(proposal.status).to eq(:approved)
    end

    it 'rejects when any score is below the minimum' do
      proposal.evaluate!(failing_scores)
      expect(proposal.status).to eq(:rejected)
    end
  end

  describe '#passing_evaluation?' do
    it 'returns false with empty scores' do
      expect(proposal.passing_evaluation?).to be false
    end

    it 'returns true when all dimensions meet threshold' do
      scores = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.65] }
      proposal.evaluate!(scores)
      expect(proposal.passing_evaluation?).to be true
    end

    it 'returns false when any dimension is below threshold' do
      scores = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.65] }
      scores[scores.keys.first] = 0.4
      proposal.evaluate!(scores)
      expect(proposal.passing_evaluation?).to be false
    end
  end

  describe '#auto_approvable?' do
    it 'returns false with empty scores' do
      expect(proposal.auto_approvable?).to be false
    end

    it 'returns true when all dimensions meet the automatic approval threshold' do
      scores = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.95] }
      proposal.evaluate!(scores)
      expect(proposal.auto_approvable?).to be true
    end

    it 'returns false when any dimension is below the automatic approval threshold' do
      scores = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.95] }
      scores[scores.keys.first] = 0.8
      proposal.evaluate!(scores)
      expect(proposal.auto_approvable?).to be false
    end
  end

  describe '.from_h' do
    let(:high) { Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |dimension| [dimension, 0.95] } }

    it 'keeps fallback separate from manual approval and rejects inflated fallback scores after a JSON round trip' do
      proposal.evaluate!(scores: high.transform_values { 0.7 }, score_source: :fallback)
      proposal.transition!(:approved)
      payload = Legion::JSON.load(Legion::JSON.dump(proposal.to_h))
      restored = described_class.from_h(payload.merge(scores: high))
      expect(restored.status).to eq(:approved)
      expect(restored.score_source).to eq(:fallback)
      expect(restored).not_to be_passing_evaluation
      expect(restored).not_to be_auto_approvable
    end

    it 'keeps historical scores unattributed and preserves the original automatic gate' do
      proposal.evaluate!(high)
      historical = proposal.to_h.except(:score_source)
      restored = described_class.from_h(historical)
      expect(restored.score_source).to eq(:legacy_unknown)
      expect(restored).not_to be_passing_evaluation
      expect(restored).to be_auto_approvable
      expect(described_class.from_h(restored.to_h)).to be_auto_approvable
      lower = described_class.from_h(historical.merge(scores: high.transform_values { 0.899 }))
      expect(lower.status).to eq(:approved)
      expect(lower).not_to be_auto_approvable
    end

    it 'keeps an unrecognized source out of automatic approval even on a second restore' do
      proposal.evaluate!(high)
      restored = described_class.from_h(proposal.to_h.merge(score_source: 'invalid'))
      expect(restored).not_to be_passing_evaluation
      expect(described_class.from_h(restored.to_h)).not_to be_auto_approvable
    end
  end

  describe '#transition!' do
    it 'updates status' do
      proposal.transition!(:building)
      expect(proposal.status).to eq(:building)
    end

    it 'sets built_at when transitioning to :passing' do
      proposal.transition!(:passing)
      expect(proposal.built_at).to be_a(Time)
    end

    it 'does not set built_at for other statuses' do
      proposal.transition!(:building)
      expect(proposal.built_at).to be_nil
    end

    it 'accepts string status and converts to symbol' do
      proposal.transition!('building')
      expect(proposal.status).to eq(:building)
    end

    it 'raises ArgumentError for invalid status' do
      expect { proposal.transition!(:banana) }.to raise_error(ArgumentError, /invalid status.*banana/)
    end

    it 'accepts all valid PROPOSAL_STATUSES' do
      Legion::Extensions::MindGrowth::Helpers::Constants::PROPOSAL_STATUSES.each do |status|
        p = described_class.new(**valid_params)
        expect { p.transition!(status) }.not_to raise_error
      end
    end
  end

  describe '#to_h' do
    it 'returns a hash with all FIELDS' do
      h = proposal.to_h
      described_class::FIELDS.each do |f|
        expect(h).to have_key(f)
      end
    end

    it 'includes the id' do
      expect(proposal.to_h[:id]).to eq(proposal.id)
    end

    it 'includes category as symbol' do
      expect(proposal.to_h[:category]).to eq(:cognition)
    end
  end
end
