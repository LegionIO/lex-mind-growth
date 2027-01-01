# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ProposalStore do
  subject(:store) { described_class.new }

  let(:proposal) do
    Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
      name:        'lex-focus',
      module_name: 'Focus',
      category:    :cognition,
      description: 'Focus management'
    )
  end

  let(:approved_proposal) do
    p = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
      name:        'lex-approved',
      module_name: 'Approved',
      category:    :memory,
      description: 'Memory management'
    )
    scores = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.75] }
    p.evaluate!(scores)
    p
  end

  describe 'cache rehydration' do
    it 'honors a false default while allowing an explicit per-store choice' do
      persistence_class = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence
      persistence = instance_double(persistence_class, load_all_proposals: { proposal.id => proposal.to_h })
      allow(persistence_class).to receive(:new).and_return(persistence)
      Legion::Settings.with_overlay(extensions: { mind_growth: { proposal_persistence: { rehydrate_proposals: false } } }) do
        expect(described_class.new.all).to be_empty
        expect(persistence).not_to have_received(:load_all_proposals)
        expect(described_class.new(rehydrate: true).all.map(&:id)).to eq([proposal.id])
      end
      expect(described_class.new.all.map(&:id)).to eq([proposal.id])
      expect(persistence).to have_received(:load_all_proposals).twice
    end

    it 'rejects ambiguous rehydration options' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { proposal_persistence: { rehydrate_proposals: 'false' } } }) do
        expect { described_class.new }.to raise_error(ArgumentError, /rehydrate_proposals/)
      end
    end
  end

  describe '#store and #get' do
    it 'stores and retrieves a proposal by id' do
      store.store(proposal)
      expect(store.get(proposal.id)).to eq(proposal)
    end

    it 'returns nil for unknown id' do
      expect(store.get('nonexistent')).to be_nil
    end
  end

  describe '#all' do
    it 'returns all proposals' do
      store.store(proposal)
      store.store(approved_proposal)
      expect(store.all.size).to eq(2)
    end

    it 'returns empty array for empty store' do
      expect(store.all).to eq([])
    end

    it 'returns a copy (not the internal array)' do
      store.store(proposal)
      all = store.all
      all.clear
      expect(store.all.size).to eq(1)
    end
  end

  describe '#by_status' do
    it 'returns proposals matching the status' do
      store.store(proposal)
      store.store(approved_proposal)
      proposed = store.by_status(:proposed)
      expect(proposed.map(&:id)).to include(proposal.id)
      expect(proposed.map(&:id)).not_to include(approved_proposal.id)
    end

    it 'returns empty array when no matches' do
      expect(store.by_status(:building)).to eq([])
    end

    it 'accepts string status and converts to symbol' do
      store.store(proposal)
      expect(store.by_status('proposed')).to include(proposal)
    end
  end

  describe '#by_category' do
    it 'returns proposals matching the category' do
      store.store(proposal)
      store.store(approved_proposal)
      cognition = store.by_category(:cognition)
      expect(cognition.map(&:id)).to include(proposal.id)
    end

    it 'accepts string category' do
      store.store(proposal)
      expect(store.by_category('cognition')).to include(proposal)
    end
  end

  describe '#approved' do
    it 'returns only approved proposals' do
      store.store(proposal)
      store.store(approved_proposal)
      expect(store.approved.map(&:id)).to eq([approved_proposal.id])
    end
  end

  describe '#build_queue' do
    it 'keeps unscored and fallback approvals available without ranking them above measured work' do
      proposal.review!(decision: :approved)
      fallback = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
        name: 'lex-other', module_name: 'Other', category: :memory, description: 'Other'
      )
      fallback.evaluate!(scores: approved_proposal.scores.transform_values { 0.85 }, score_source: :fallback)
      store.store(proposal)
      store.store(fallback)
      store.store(approved_proposal)
      expect(store.build_queue).to eq([approved_proposal, proposal, fallback])
    end

    it 'returns approved proposals sorted by average score descending' do
      p1 = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
        name: 'lex-low', module_name: 'Low', category: :memory, description: 'low'
      )
      p2 = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
        name: 'lex-high', module_name: 'High', category: :cognition, description: 'high'
      )
      low_scores  = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.65] }
      high_scores = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |d| [d, 0.85] }
      p1.evaluate!(low_scores)
      p2.evaluate!(high_scores)
      store.store(p1)
      store.store(p2)
      queue = store.build_queue
      expect(queue.first.id).to eq(p2.id)
    end
  end

  describe '#recent' do
    it 'returns proposals sorted by created_at descending' do
      store.store(proposal)
      store.store(approved_proposal)
      recent = store.recent(limit: 5)
      expect(recent.size).to eq(2)
    end

    it 'limits results' do
      5.times do |i|
        p = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
          name: "lex-#{i}", module_name: "P#{i}", category: :cognition, description: "desc #{i}"
        )
        store.store(p)
      end
      expect(store.recent(limit: 3).size).to eq(3)
    end
  end

  describe '#stats' do
    it 'returns total count' do
      store.store(proposal)
      expect(store.stats[:total]).to eq(1)
    end

    it 'returns by_status breakdown' do
      store.store(proposal)
      store.store(approved_proposal)
      stats = store.stats
      expect(stats[:by_status][:proposed]).to eq(1)
      expect(stats[:by_status][:approved]).to eq(1)
    end
  end

  describe '#clear' do
    it 'removes all proposals' do
      store.store(proposal)
      store.clear
      expect(store.stats[:total]).to eq(0)
    end
  end

  describe '#clear_persisted!' do
    let(:cache) { Concurrent::Map.new }
    let(:records) { Legion::Extensions::MindGrowth::Helpers::ProposalPersistence.new }

    before do
      allow(Legion::Cache).to receive(:connected?).and_return(true)
      allow(Legion::Cache).to receive(:get) { |key| cache[key] }
      allow(Legion::Cache).to receive(:set) { |key, value, **| cache[key] = value }
      allow(Legion::Cache).to receive(:delete) { |key, **| cache.delete(key) }
    end

    it 'uses local IDs after the cache evicts its index, without claiming a complete reset' do
      expect(store.store(proposal)).to be(true)
      records.cache_delete(':index')
      expect(described_class.new.clear_persisted!).to be(false)
      expect(records.load_proposal(proposal.id)).not_to be_nil

      expect(store.clear_persisted!).to be(false)
      expect(store.all).to be_empty
      expect(records.load_proposal(proposal.id)).to be_nil
    end

    it 'leaves persisted records alone when only local state is cleared' do
      store.store(proposal)
      store.clear
      expect(described_class.new.all.map(&:id)).to eq([proposal.id])
    end

    [false, true].each do |replacement|
      it "retains a concurrent write to a #{replacement ? 'previous' : 'new'} ID through another store" do
        store.store(proposal)
        other = described_class.new(rehydrate: false)
        saved = proposal.to_h.merge(description: 'Submitted during reset')
        saved[:id] = 'new-proposal' unless replacement
        version = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.from_h(saved)
        started = Queue.new
        release = Queue.new
        allow(Legion::Cache).to receive(:delete) do |key, **|
          if key.end_with?(proposal.id)
            started << true
            raise 'reset timed out' unless release.pop(timeout: 5)
          end
          cache.delete(key)
        end

        reset = Thread.new { store.clear_persisted! }
        begin
          expect(started.pop(timeout: 2)).to be(true)
          expect(store.all).to be_empty
          expect(other.store(version)).to be(false)
          expect(other.get(version.id)).to equal(version)
        ensure
          release << true
          reset.value
        end
        expect(described_class.new.all.map(&:description)).to eq([version.description])
        expect(records.load_proposal(version.id)[:description]).to eq(version.description)
      end
    end
  end

  describe 'configured proposal capacity' do
    let(:limits) { { capacity: 3 } }

    around do |example|
      Legion::Settings.with_overlay(extensions: { mind_growth: { proposals: limits } }) { example.run }
    end

    it 'keeps existing records on replacement, and enforces a reduced capacity on the next insert' do
      3.times do |index|
        store.store(Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
                      name: "lex-keep-#{index}", module_name: "K#{index}", category: :cognition, description: 'test'
                    ))
      end
      store.store(store.all.last)
      expect(store.stats[:total]).to eq(3)
      limits[:capacity] = 1
      store.store(proposal)
      expect(store.all).to eq([proposal])
    end

    it 'evicts the oldest proposal when at capacity' do
      small_store = described_class.new
      proposals = Array.new(4) do |i|
        Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
          name: "lex-evict-#{i}", module_name: "E#{i}", category: :cognition, description: "evict #{i}"
        )
      end
      proposals.each { |p| small_store.store(p) }
      expect(small_store.stats[:total]).to eq(3)
      expect(small_store.get(proposals[0].id)).to be_nil
      expect(small_store.get(proposals[3].id)).not_to be_nil
    end

    it 'keeps the most recent proposals' do
      limits[:capacity] = 2
      small_store = described_class.new
      3.times do |i|
        p = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
          name: "lex-keep-#{i}", module_name: "K#{i}", category: :cognition, description: "keep #{i}"
        )
        small_store.store(p)
      end
      names = small_store.all.map(&:name)
      expect(names).to include('lex-keep-1', 'lex-keep-2')
      expect(names).not_to include('lex-keep-0')
    end
  end

  describe 'thread safety' do
    it 'publishes reads and a second write while the first cache write is paused, then restores both records' do
      persistence_class = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence
      persistence = persistence_class.new
      allow(persistence_class).to receive(:new).and_return(persistence)
      allow(persistence).to receive(:cache_connected?).and_return(true)
      cache = {}
      started = Queue.new
      release = Queue.new
      first = proposal
      second = approved_proposal
      allow(persistence).to receive(:cache_get) { |key| cache[key] }
      allow(persistence).to receive(:cache_set) do |key, value, **|
        if key.end_with?(first.id)
          started << true
          raise 'cache write not released' unless release.pop(timeout: 5)
        end
        cache[key] = value
      end

      catalog = described_class.new(rehydrate: false)
      writer = Thread.new { catalog.store(first) }
      begin
        expect(started.pop(timeout: 2)).to be(true)
        reader = Thread.new do
          catalog.store(second)
          [catalog.get(first.id), catalog.approved, catalog.stats[:total]]
        end
        expect(reader.join(2)).to be(reader)
        expect(reader.value).to eq([first, [second], 2])
      ensure
        release << true
        writer.value
        reader&.value
      end
      expect(described_class.new.all.map(&:id)).to contain_exactly(first.id, second.id)
    end

    it 'handles concurrent stores without error' do
      threads = Array.new(10) do |i|
        Thread.new do
          p = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
            name: "lex-thread-#{i}", module_name: "T#{i}", category: :cognition, description: "thread #{i}"
          )
          store.store(p)
        end
      end
      threads.each(&:join)
      expect(store.stats[:total]).to eq(10)
    end
  end
end
