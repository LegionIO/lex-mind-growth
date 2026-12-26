# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ProposalPersistence do
  subject(:persistence) { described_class.new(namespace: 'test_proposals') }

  before do
    stub_const('Legion::Cache', Class.new do
      def self.connected? = true
      def self.get(key) = (@store ||= {})[key]
      def self.set(key, value, **) = ((@store ||= {})[key] = value)
      def self.delete(key, **) = (@store ||= {}).delete(key)
      def self.flush = (@store = {})
    end)
    Legion::Cache.flush
  end

  describe 'cache retention' do
    let(:policy) { { ttl_seconds: 3600 } }

    around do |example|
      Legion::Settings.with_overlay(extensions: { mind_growth: { proposal_persistence: policy } }) { example.run }
    end

    it 'shares a TTL across a proposal write and its index, then picks up live changes for votes and removal' do
      writes = []
      allow(Legion::Cache).to receive(:set).and_wrap_original do |original, key, value, **opts|
        writes << [key, opts[:ttl]]
        policy[:ttl_seconds] = 7200
        original.call(key, value, **opts)
      end
      persistence.save_proposal({ id: 'item', name: 'test' })
      persistence.save_votes({ 'item' => [] })
      persistence.delete_proposal('item')

      expect(writes).to eq([['test_proposals:proposal:item', 3600], ['test_proposals:index', 3600],
                            ['test_proposals:votes', 7200], ['test_proposals:index', 7200]])
    end

    it 'rejects malformed retention before changing any cache entries' do
      policy[:ttl_seconds] = 0
      expect(Legion::Cache).not_to receive(:set)
      expect(Legion::Cache).not_to receive(:delete)
      expect { persistence.save_proposal({ id: 'item' }) }.to raise_error(ArgumentError, /ttl_seconds/)
      expect { persistence.save_votes({}) }.to raise_error(ArgumentError, /ttl_seconds/)
      expect { persistence.delete_proposal('item') }.to raise_error(ArgumentError, /ttl_seconds/)
    end
  end

  describe '#save_proposal / #load_proposal' do
    it 'does not index or acknowledge a failed cache write' do
      allow(Legion::Cache).to receive(:set).and_return(false)
      expect(persistence.save_proposal({ id: 'offline' })).to be(false)
      expect(Legion::Cache).to have_received(:set).once
      expect(persistence.save_votes({ 'offline' => [] })).to be(false)
    end

    it 'round-trips a proposal hash' do
      proposal_hash = { id: 'p-001', name: 'lex-test', module_name: 'Test',
                        category: :cognition, description: 'test', status: :approved,
                        scores: { novelty: 0.8 }, created_at: Time.now.utc.to_s }
      persistence.save_proposal(proposal_hash)
      loaded = persistence.load_proposal('p-001')
      expect(loaded[:name]).to eq('lex-test')
      # JSON round-trip preserves string values; from_h converts to symbols at rehydration
      expect(loaded[:status].to_sym).to eq(:approved)
    end

    it 'returns nil for an unknown id' do
      expect(persistence.load_proposal('no-such-id')).to be_nil
    end

    it 'adds the id to the index on save' do
      persistence.save_proposal({ id: 'p-001', name: 'one' })
      all = persistence.load_all_proposals
      # IDs are stored as strings; key may be string or symbol depending on JSON parse
      expect(all.transform_keys(&:to_s)).to have_key('p-001')
    end
  end

  describe '#delete_proposal' do
    it 'removes the proposal from cache' do
      persistence.save_proposal({ id: 'p-del', name: 'delete-me' })
      persistence.delete_proposal('p-del')
      expect(persistence.load_proposal('p-del')).to be_nil
    end

    it 'removes the id from the index' do
      persistence.save_proposal({ id: 'p-del', name: 'delete-me' })
      persistence.delete_proposal('p-del')
      all_str = persistence.load_all_proposals.transform_keys(&:to_s)
      expect(all_str).not_to have_key('p-del')
    end
  end

  describe '#delete_all_proposals' do
    it 'combines known and indexed IDs without deleting votes or the same ID in another namespace' do
      other = described_class.new(namespace: 'other_proposals')
      persistence.save_proposal({ id: 'indexed' })
      persistence.cache_set(':proposal:unlisted', Legion::JSON.dump({ id: 'unlisted' }))
      persistence.save_votes({ 'unlisted' => [] })
      other.save_proposal({ id: 'unlisted' })

      expect(persistence.delete_all_proposals(known_ids: %w[missing unlisted])).to be(true)
      expect(persistence.load_proposal('unlisted')).to be_nil
      expect(persistence.load_proposal('indexed')).to be_nil
      expect(persistence.load_votes).to eq(unlisted: [])
      expect(other.load_proposal('unlisted')).to eq(id: 'unlisted')
    end

    it 'removes readable proposals but withholds confirmation for an invalid index' do
      allow(persistence).to receive(:handle_exception)
      ['{', '{}', '["item",null]'].each do |index|
        persistence.cache_set(':proposal:item', Legion::JSON.dump({ id: 'item' }))
        persistence.cache_set(':index', index)
        expect(persistence.delete_all_proposals(known_ids: ['item'])).to be(false)
        expect(persistence.cache_get(':index')).to eq(index)
        expect(persistence.load_proposal('item')).to be_nil
      end
      expect(persistence).to have_received(:handle_exception).once
    end

    it 'keeps the index after an ineffective deletion and attempts the remaining IDs' do
      %w[first second].each { |id| persistence.save_proposal({ id: id }) }
      allow(persistence).to receive(:cache_delete).and_call_original
      allow(persistence).to receive(:cache_delete).with(':proposal:first').and_return(true)

      expect(persistence.delete_all_proposals).to be(false)
      expect(persistence.load_proposal('first')).to eq(id: 'first')
      expect(persistence.load_proposal('second')).to be_nil
      expect(persistence.cache_get(':index')).to eq('["first","second"]')
    end

    it 'requires a confirmed index deletion' do
      persistence.save_proposal({ id: 'one' })
      allow(persistence).to receive(:cache_delete).and_call_original
      allow(persistence).to receive(:cache_delete).with(':index').and_return(false)

      expect(persistence.delete_all_proposals).to be(false)
      expect(persistence.cache_get(':index')).to eq('["one"]')
    end
  end

  describe '#save_votes / #load_votes' do
    it 'round-trips governance votes' do
      votes = { 'p-001' => [{ vote: :approve, agent_id: 'a1', cast_at: Time.now.utc.to_s }] }
      persistence.save_votes(votes)
      loaded = persistence.load_votes
      # JSON round-trip: top-level keys become symbols, vote values are strings
      ballot = loaded[:'p-001'].first
      expect(ballot[:vote].to_sym).to eq(:approve)
    end

    it 'returns empty hash when no votes are stored' do
      expect(persistence.load_votes).to eq({})
    end
  end

  describe '#load_all_proposals' do
    it 'returns all persisted proposals' do
      persistence.save_proposal({ id: 'p-001', name: 'one', status: :approved })
      persistence.save_proposal({ id: 'p-002', name: 'two', status: :proposed })
      all = persistence.load_all_proposals
      expect(all.size).to eq(2)
    end

    it 'returns an empty hash when nothing is stored' do
      expect(persistence.load_all_proposals).to eq({})
    end

    it 'does not include deleted proposals' do
      persistence.save_proposal({ id: 'p-001', name: 'one' })
      persistence.save_proposal({ id: 'p-002', name: 'two' })
      persistence.delete_proposal('p-001')
      all = persistence.load_all_proposals
      expect(all.size).to eq(1)
      expect(all.transform_keys(&:to_s)).to have_key('p-002')
    end
  end

  describe 'when cache unavailable' do
    before { allow(Legion::Cache).to receive(:connected?).and_return(false) }

    it 'degrades gracefully on load_proposal' do
      expect(persistence.load_proposal('p-001')).to be_nil
    end

    it 'degrades gracefully on save_proposal' do
      expect(persistence.save_proposal({ id: 'x' })).to be false
    end

    it 'degrades gracefully on delete_proposal' do
      expect(persistence.delete_proposal('x')).to be false
    end

    it 'degrades gracefully on load_votes' do
      expect(persistence.load_votes).to eq({})
    end

    it 'degrades gracefully on save_votes' do
      expect(persistence.save_votes({ 'p' => [] })).to be false
    end

    it 'degrades gracefully on load_all_proposals' do
      expect(persistence.load_all_proposals).to eq({})
    end
  end

  describe 'cache failures' do
    it 'keeps the synchronous API and the keys of previously saved proposals' do
      allow(Legion::Cache).to receive(:set).and_call_original
      persistence.save_proposal({ id: 'p-001' })
      expect(Legion::Cache).to have_received(:set).with('test_proposals:proposal:p-001', anything, hash_including(async: false, ttl: 604_800))
      expect(Legion::Cache.get('test_proposals:index')).to eq('["p-001"]')
    end

    it 'handles the original cache exception once and returns the existing fallback' do
      failure = IOError.new('cache unavailable')
      allow(Legion::Cache).to receive(:get).and_raise(failure)
      expect(persistence).to receive(:handle_exception).with(equal(failure), level: :warn, operation: :load_proposal, proposal_id: 'p-001').once
      expect(persistence.load_proposal('p-001')).to be_nil
    end

    it 'reports malformed JSON once with its original parser exception and operation' do
      Legion::Cache.set('test_proposals:votes', '{')
      expect(persistence).to receive(:handle_exception).with(an_instance_of(Legion::JSON::ParseError), level: :warn, operation: :load_votes).once
      expect(persistence.load_votes).to eq({})
    end

    it 'never replaces a corrupt proposal index with an empty index' do
      Legion::Cache.set('test_proposals:index', '{')
      expect(persistence).to receive(:handle_exception).once.with(an_instance_of(Legion::JSON::ParseError), level: :warn,
                                                                 operation: :save_proposal, proposal_id: 'p-001')
      expect(persistence.save_proposal({ id: 'p-001' })).to be(false)
      expect(Legion::Cache.get('test_proposals:index')).to eq('{')
    end

    it 'propagates programmer errors without treating them as a cache miss' do
      allow(Legion::Cache).to receive(:get).and_raise(NoMethodError, 'missing cache method')
      expect { persistence.load_all_proposals }.to raise_error(NoMethodError, /missing cache method/)
    end
  end
end
