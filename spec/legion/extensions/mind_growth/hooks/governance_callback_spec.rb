# frozen_string_literal: true

require 'tmpdir'

RSpec.describe 'Governance callback records decisions without construction' do
  let(:governance) { Legion::Extensions::MindGrowth::Runners::Governance }
  let(:proposer) { Legion::Extensions::MindGrowth::Runners::Proposer }

  let(:growth) { { autonomous_build: true, base_path: @build_root } }

  around do |example|
    Dir.mktmpdir('mind-growth-governance', Etc.systmpdir) do |directory|
      @build_root = File.realpath(directory)
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end
  end

  before do
    proposer.instance_variable_get(:@proposal_store).set(nil)
    governance.instance_variable_get(:@votes_store).set({})
  end

  describe '.governance_resolved' do
    it 'records approved quorum without starting an autonomous build' do
      proposal = proposer.propose_concept(name: 'lex-test-governance', category: :cognition,
                                          description: 'test governance callback', enrich: false)
      proposal_id = proposal[:proposal][:id]
      proposer.evaluate_proposal(proposal_id: proposal_id,
                                 scores:      { novelty: 0.7, fit: 0.7, cognitive_value: 0.7,
                                           implementability: 0.7, composability: 0.7 })
      governance.instance_variable_get(:@votes_store).set({})
      governance.vote_on_proposal(proposal_id: proposal_id, vote: :approve, agent_id: 'agent-1')
      governance.vote_on_proposal(proposal_id: proposal_id, vote: :approve, agent_id: 'agent-2')
      governance.vote_on_proposal(proposal_id: proposal_id, vote: :approve, agent_id: 'agent-3')

      expect(Legion::Extensions::MindGrowth::Runners::Orchestrator).not_to receive(:build_autonomous_proposals)
      resolved = governance.governance_resolved(proposal_id: proposal_id)
      expect(resolved).to include(action: :approved, status: :observed, tally: include(verdict: :approved))
    end

    it 'does not trigger build when quorum rejects' do
      proposal = proposer.propose_concept(name: 'lex-test-rejected', category: :cognition,
                                          description: 'test rejected', enrich: false)
      proposal_id = proposal[:proposal][:id]
      proposer.evaluate_proposal(proposal_id: proposal_id,
                                 scores:      { novelty: 0.7, fit: 0.7, cognitive_value: 0.7,
                                           implementability: 0.7, composability: 0.7 })
      governance.instance_variable_get(:@votes_store).set({})
      3.times { |i| governance.vote_on_proposal(proposal_id: proposal_id, vote: :reject, agent_id: "a#{i}") }
      resolved = governance.governance_resolved(proposal_id: proposal_id)
      expect(resolved[:action]).to eq(:rejected)
    end

    it 'returns pending when quorum not reached' do
      governance.instance_variable_get(:@votes_store).set({})
      governance.vote_on_proposal(proposal_id: 'fake-id', vote: :approve, agent_id: 'agent-1')
      resolved = governance.governance_resolved(proposal_id: 'fake-id')
      expect(resolved[:action]).to eq(:pending)
    end
  end

  describe 'quorum events' do
    before do
      listeners = Hash.new { |hash, name| hash[name] = [] }
      stub_const('Legion::Events', Module.new)
      allow(Legion::Events).to receive(:on) { |name, &callback| listeners[name] << callback }
      allow(Legion::Events).to receive(:emit) do |name, **payload|
        listeners[name].each { |callback| callback.call(payload) }
      end
      Legion::Extensions::MindGrowth::Hooks::GovernanceListener.register
    end

    def vote_on_new_proposal(category:, vote:)
      result = proposer.propose_concept(name: 'lex-quorum-event', category: category, enrich: false)
      id = result[:proposal][:id]
      proposer.evaluate_proposal(proposal_id: id)
      3.times { |index| governance.vote_on_proposal(proposal_id: id, vote: vote, agent_id: "agent-#{index}") }
      proposer.get_proposal_object(id)
    end

    it 'observes an approved quorum without starting a build' do
      expect(governance).to receive(:governance_resolved)
        .with(proposal_id: kind_of(String), base_path: nil)
        .and_call_original
      expect(Legion::Extensions::MindGrowth::Runners::Orchestrator).not_to receive(:build_autonomous_proposals)
      proposal = vote_on_new_proposal(category: :cognition, vote: :approve)

      expect(proposal.status).to eq(:approved)
      expect(Dir.children(@build_root)).to be_empty
    end

    it 'cannot substitute quorum for human approval of a high-risk proposal' do
      proposal = vote_on_new_proposal(category: :safety, vote: :approve)

      expect(proposal.status).to eq(:approved)
      expect(Dir.children(@build_root)).to be_empty
    end

    it 'records a rejection without starting a build' do
      proposal = vote_on_new_proposal(category: :cognition, vote: :reject)

      expect(proposal.status).to eq(:rejected)
      expect(Dir.children(@build_root)).to be_empty
    end
  end
end
