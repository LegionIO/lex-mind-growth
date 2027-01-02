# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::DreamIdeation do
  subject(:dream) { described_class }

  let(:proposer) { Legion::Extensions::MindGrowth::Runners::Proposer }

  before do
    proposer.instance_variable_get(:@proposal_store).set(nil)
    stub_const('Legion::Extensions::Agentic::Self::Metacognition::Helpers::Constants::SUBSYSTEMS', [:attention])
  end

  # ─── generate_dream_proposals ─────────────────────────────────────────────

  describe '.generate_dream_proposals' do
    it 'returns success: true' do
      result = dream.generate_dream_proposals
      expect(result[:success]).to be true
    end

    it 'returns a proposals array' do
      result = dream.generate_dream_proposals
      expect(result[:proposals]).to be_an(Array)
    end

    it 'returns count matching proposals size' do
      result = dream.generate_dream_proposals
      expect(result[:count]).to eq(result[:proposals].size)
    end

    it 'returns gaps_analyzed count' do
      result = dream.generate_dream_proposals
      expect(result).to have_key(:gaps_analyzed)
    end

    it 'generates at most max_proposals proposals' do
      result = dream.generate_dream_proposals(max_proposals: 1)
      expect(result[:count]).to be <= 1
    end

    it 'defaults max_proposals to 2' do
      result = dream.generate_dream_proposals
      expect(result[:count]).to be <= 2
    end

    it 'attributes generated proposals to inventory analysis without a dream novelty bonus' do
      result = dream.generate_dream_proposals(max_proposals: 1)
      expect(result[:proposals].first).to include(origin: :inventory_analysis, scores: {})

      proposal_id = result[:proposals].first[:id]
      obj = proposer.get_proposal_object(proposal_id)
      expect(obj.origin).to eq(:inventory_analysis)
      expect(obj.scores).to be_empty
    end

    it 'accepts existing_extensions parameter' do
      exts = %w[attention perception]
      expect { dream.generate_dream_proposals(existing_extensions: exts) }.not_to raise_error
    end

    it 'returns count: 0 when gap analysis returns no recommendations' do
      allow(Legion::Extensions::MindGrowth::Runners::Proposer)
        .to receive(:analyze_gaps).and_return({ success: true, models: [], recommendations: [] })
      result = dream.generate_dream_proposals
      expect(result[:count]).to eq(0)
    end
  end

  # ─── dream_agenda_items ───────────────────────────────────────────────────

  describe '.dream_agenda_items' do
    it 'does not report a gap for categories that the reference models cannot measure' do
      complete = Legion::Extensions::MindGrowth::Helpers::CognitiveModels::MODELS.values.flat_map { |model| model[:required] }.uniq
      expect(dream.dream_agenda_items(existing_extensions: complete)).to include(success: true, items: [], count: 0)
      partial = dream.dream_agenda_items(existing_extensions: complete - [:broadcasting])
      expect(partial[:items]).to contain_exactly(include(
                                                   type:    :architectural_gap,
                                                   content: include(gap_name: :communication, missing: [:broadcasting],
                                                                    question: a_string_including('broadcasting'))
                                                 ))
    end

    it 'never proposes extensions based on an unavailable inventory' do
      hide_const('Legion::Extensions::Agentic::Self::Metacognition::Helpers::Constants::SUBSYSTEMS')
      expect(proposer).not_to receive(:propose_concept)
      expect(dream.generate_dream_proposals).to include(success: true, count: 0, proposals: [])
      expect(dream.dream_agenda_items).to include(items: [], count: 0, reason: :inventory_unavailable)
    end

    it 'identifies the architectural gaps passed to the dream runner' do
      messages = []
      allow(dream.log).to receive(:debug) { |&message| messages << message.call }
      result = dream.dream_agenda_items(existing_extensions: [])
      categories = result[:items].map { |item| item[:content][:gap_name] }
      expect(categories).not_to be_empty
      expect(messages).to include(a_string_including('operation=dream_agenda_items', 'reason=architectural_gap',
                                                     "categories=#{categories.join(',')}", 'duration_ms='))
    end

    it 'returns success: true' do
      result = dream.dream_agenda_items
      expect(result[:success]).to be true
    end

    it 'returns an items array' do
      result = dream.dream_agenda_items
      expect(result[:items]).to be_an(Array)
    end

    it 'returns count matching items size' do
      result = dream.dream_agenda_items
      expect(result[:count]).to eq(result[:items].size)
    end

    it 'each item has a :type key' do
      result = dream.dream_agenda_items
      expect(result[:items]).to all(have_key(:type))
    end

    it 'item type is :architectural_gap' do
      result = dream.dream_agenda_items
      result[:items].each { |item| expect(item[:type]).to eq(:architectural_gap) }
    end

    it 'each item has a :content key' do
      result = dream.dream_agenda_items
      expect(result[:items]).to all(have_key(:content))
    end

    it 'each item content has :gap_name' do
      result = dream.dream_agenda_items
      result[:items].each { |item| expect(item[:content]).to have_key(:gap_name) }
    end

    it 'each item content has :model' do
      result = dream.dream_agenda_items
      result[:items].each { |item| expect(item[:content]).to have_key(:model) }
    end

    it 'each item content has :coverage' do
      result = dream.dream_agenda_items
      result[:items].each { |item| expect(item[:content]).to have_key(:coverage) }
    end

    it 'each item has a :weight key' do
      result = dream.dream_agenda_items
      expect(result[:items]).to all(have_key(:weight))
    end

    it 'weight is between MIN and MAX bounds' do
      result = dream.dream_agenda_items
      result[:items].each do |item|
        expect(item[:weight]).to be_between(0.1, 1.0)
      end
    end

    it 'accepts existing_extensions parameter' do
      expect { dream.dream_agenda_items(existing_extensions: []) }.not_to raise_error
    end

    it 'returns success: false when gap analysis fails' do
      allow(Legion::Extensions::MindGrowth::Runners::Proposer)
        .to receive(:analyze_gaps).and_return({ success: false, error: :test_error })
      result = dream.dream_agenda_items
      expect(result[:success]).to be false
    end
  end

  # ─── enrich_from_dream_context ────────────────────────────────────────────

  describe '.enrich_from_dream_context' do
    def create_proposal(name: 'lex-dream-enrich')
      result = proposer.propose_concept(name: name, description: 'test', enrich: false)
      proposer.get_proposal_object(result[:proposal][:id])
    end

    it 'returns success: true for an existing proposal' do
      p = create_proposal
      result = dream.enrich_from_dream_context(proposal_id: p.id, dream_context: { theme: 'memory' })
      expect(result[:success]).to be true
    end

    it 'returns the proposal_id' do
      p = create_proposal
      result = dream.enrich_from_dream_context(proposal_id: p.id, dream_context: {})
      expect(result[:proposal_id]).to eq(p.id)
    end

    it 'returns enriched: true when context is provided' do
      p = create_proposal
      result = dream.enrich_from_dream_context(proposal_id: p.id, dream_context: { theme: 'focus' })
      expect(result[:enriched]).to be true
    end

    it 'returns enriched: false when dream_context is empty' do
      p = create_proposal
      result = dream.enrich_from_dream_context(proposal_id: p.id, dream_context: {})
      expect(result[:enriched]).to be false
    end

    it 'updates the proposal rationale with dream context' do
      p = create_proposal
      dream.enrich_from_dream_context(proposal_id: p.id, dream_context: { theme: 'binding' })
      expect(p.rationale).to include('binding')
    end

    it 'appends to existing rationale' do
      p = create_proposal
      p.instance_variable_set(:@rationale, 'original rationale')
      dream.enrich_from_dream_context(proposal_id: p.id, dream_context: { association: 'hub' })
      expect(p.rationale).to include('original rationale')
      expect(p.rationale).to include('hub')
    end

    it 'returns success: false for non-existent proposal_id' do
      result = dream.enrich_from_dream_context(proposal_id: 'no-such-id', dream_context: {})
      expect(result[:success]).to be false
    end

    it 'returns :not_found error for missing proposal' do
      result = dream.enrich_from_dream_context(proposal_id: 'missing', dream_context: {})
      expect(result[:error]).to eq(:not_found)
    end

    it 'ignores unknown keyword arguments' do
      p = create_proposal
      expect { dream.enrich_from_dream_context(proposal_id: p.id, dream_context: {}, extra: true) }.not_to raise_error
    end
  end

  describe 'dream settings' do
    it 'does not apply the configured dream novelty bonus to an inventory proposal' do
      result = dream.generate_dream_proposals(max_proposals: 1)
      expect(result[:proposals].size).to eq(1)
      obj = proposer.get_proposal_object(result[:proposals].first[:id])
      expect(obj.scores).to be_empty
    end

    it 'preserves zero limits and bonuses with an explicit per-call count' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { dream_ideation: { max_proposals: 0, novelty_bonus: 0 } } }) do
        expect(dream.generate_dream_proposals[:count]).to eq(0)
        proposal = dream.generate_dream_proposals(max_proposals: 1)[:proposals].first
        expect(proposal[:scores]).to eq({})
      end
    end

    it 'uses the configured count and novelty for all proposals' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { dream_ideation: { max_proposals: 3, novelty_bonus: 0.4 } } }) do
        result = dream.generate_dream_proposals
        expect(result[:count]).to eq(3)
        expect(result[:proposals]).to all(include(origin: :inventory_analysis, scores: {}))
      end
    end

    it 'applies a shared target distribution to agenda items and proposed categories' do
      growth = { proposals:      { target_distribution: { memory: 1, cognition: 0 } },
                 dream_ideation: { min_agenda_weight: 0.25, max_agenda_weight: 0.6 } }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) do
        expect(proposer.propose_concept(name: 'lex-extra', enrich: false)[:proposal][:category]).to eq(:memory)
        items = dream.dream_agenda_items(existing_extensions: %i[working_memory attention])[:items]
        categories = items.map { |item| item[:content][:gap_name] }
        expect(categories).not_to include(:cognition)
        expect(items).to include(include(type: :architectural_gap, weight: 0.25,
                                         content: include(gap_name: :memory, model: :target_distribution, coverage: 0.5, missing: [:episodic_buffer])))
        expect(items.find { |item| item[:content][:gap_name] == :safety }[:weight]).to eq(0.6)
      end
    end

    it 'refuses malformed agenda weights before creating a proposal' do
      expect(proposer).not_to receive(:propose_concept)
      [{ min_agenda_weight: 0.6, max_agenda_weight: 0.5 }, { max_proposals: -1 }, { novelty_bonus: Float::NAN }].each do |invalid|
        Legion::Settings.with_overlay(extensions: { mind_growth: { dream_ideation: invalid } }) do
          expect { dream.generate_dream_proposals }.to raise_error(ArgumentError, /dream_ideation/)
        end
      end
    end
  end
end
