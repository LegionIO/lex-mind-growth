# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Governance do
  subject(:governance) { described_class }

  let(:proposer) { Legion::Extensions::MindGrowth::Runners::Proposer }

  before do
    proposer.instance_variable_get(:@proposal_store).set(nil)
    governance.instance_variable_get(:@votes_store).set(nil)
  end

  def create_proposal(name: 'lex-gov-test', category: :cognition, status: nil)
    result = proposer.propose_concept(name: name, category: category, description: 'test proposal', enrich: false)
    proposal = proposer.get_proposal_object(result[:proposal][:id])
    proposal.transition!(status) if status && status != :proposed
    proposal
  end

  # ─── submit_proposal ──────────────────────────────────────────────────────

  describe '.submit_proposal' do
    context 'with a valid proposed proposal' do
      it 'returns success: true' do
        proposal = create_proposal
        result = governance.submit_proposal(proposal_id: proposal.id)
        expect(result[:success]).to be true
      end

      it 'returns the proposal_id' do
        proposal = create_proposal
        result = governance.submit_proposal(proposal_id: proposal.id)
        expect(result[:proposal_id]).to eq(proposal.id)
      end

      it 'returns status: :evaluating' do
        proposal = create_proposal
        result = governance.submit_proposal(proposal_id: proposal.id)
        expect(result[:status]).to eq(:evaluating)
      end

      it 'transitions the proposal to :evaluating' do
        proposal = create_proposal
        governance.submit_proposal(proposal_id: proposal.id)
        expect(proposal.status).to eq(:evaluating)
      end
    end

    context 'with an already-evaluating proposal' do
      it 'returns success: true and keeps :evaluating status' do
        proposal = create_proposal
        governance.submit_proposal(proposal_id: proposal.id)
        result = governance.submit_proposal(proposal_id: proposal.id)
        expect(result[:success]).to be true
        expect(result[:status]).to eq(:evaluating)
      end
    end

    context 'with a proposal in an invalid status' do
      it 'returns success: false for :building status' do
        proposal = create_proposal(status: :building)
        result = governance.submit_proposal(proposal_id: proposal.id)
        expect(result[:success]).to be false
      end

      it 'returns :invalid_status error' do
        proposal = create_proposal(status: :building)
        result = governance.submit_proposal(proposal_id: proposal.id)
        expect(result[:error]).to eq(:invalid_status)
      end

      it 'includes current_status in the error response' do
        proposal = create_proposal(status: :building)
        result = governance.submit_proposal(proposal_id: proposal.id)
        expect(result[:current_status]).to eq(:building)
      end
    end

    context 'with a non-existent proposal_id' do
      it 'returns success: false' do
        result = governance.submit_proposal(proposal_id: 'no-such-id')
        expect(result[:success]).to be false
      end

      it 'returns :not_found error' do
        result = governance.submit_proposal(proposal_id: 'no-such-id')
        expect(result[:error]).to eq(:not_found)
      end
    end

    it 'ignores unknown keyword arguments' do
      proposal = create_proposal
      expect { governance.submit_proposal(proposal_id: proposal.id, extra: true) }.not_to raise_error
    end
  end

  # ─── vote_on_proposal ─────────────────────────────────────────────────────

  describe '.vote_on_proposal' do
    let(:proposal) { create_proposal }

    it 'counts one reviewer once, even on simultaneous delivery or a conflicting second vote' do
      id = proposal.id
      votes = Array.new(4) { Thread.new { governance.vote_on_proposal(proposal_id: id, agent_id: 'reviewer', vote: :approve) } }.map(&:value)
      expect(votes.count { |row| row[:duplicate] }).to eq(3)
      expect(governance.vote_on_proposal(proposal_id: id, agent_id: ' reviewer ', vote: :reject)).to include(success: false, error: :already_voted)
      expect(governance.tally_votes(proposal_id: id)).to include(approve_count: 1, total: 1, verdict: :pending)
      expect(governance.governance_stats[:total_votes]).to eq(1)
    end

    it 'does not emit quorum reached again when the same verdict is already established' do
      bus = stub_const('Legion::Events', Module.new)
      allow(bus).to receive(:emit)
      id = proposal.id
      %w[first second third third fourth].each { |agent| governance.vote_on_proposal(proposal_id: id, agent_id: agent, vote: :approve) }
      expect(bus).to have_received(:emit).once.with('governance.quorum_reached', proposal_id: id, verdict: :approved)
    end

    it 'does not count duplicated ballots from an older persisted snapshot as independent votes' do
      id = proposal.id
      persistence = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence
      existing = { id => [{ agent_id: 'reviewer', vote: 'approve' }, { agent_id: ' reviewer ', vote: 'approve' }, { vote: 'approve' }] }
      allow(persistence).to receive(:new).and_return(instance_double(persistence, load_votes: existing))
      expect(governance.tally_votes(proposal_id: id)).to include(total: 1, verdict: :pending)
    end

    it 'retains newer votes when an earlier cache write is blocked' do
      id = proposal.id
      saved = {}
      started = Queue.new
      release = Queue.new
      persistence_class = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence
      persistence = instance_double(persistence_class)
      allow(persistence_class).to receive(:new).and_return(persistence)
      allow(persistence).to receive(:load_votes) { saved }
      allow(persistence).to receive(:save_votes) do |snapshot|
        if snapshot[id].size == 1
          started << true
          raise 'write not released' unless release.pop(timeout: 5)
        end
        saved = Legion::JSON.load(Legion::JSON.dump(snapshot))
        true
      end

      writer = Thread.new { governance.vote_on_proposal(proposal_id: id, agent_id: 'first', vote: :approve) }
      begin
        expect(started.pop(timeout: 2)).to be(true)
        later = Thread.new { governance.vote_on_proposal(proposal_id: id, agent_id: 'second', vote: :reject) }
        expect(later.join(2)).to be(later)
        expect(governance.tally_votes(proposal_id: id)).to include(total: 2, reject_count: 1)
      ensure
        release << true
        writer.value
        later&.value
      end
      governance.instance_variable_get(:@votes_store).set(nil)
      expect(governance.tally_votes(proposal_id: id)).to include(approve_count: 1, reject_count: 1, total: 2, verdict: :pending)
    end

    it 'returns success: true for :approve vote' do
      result = governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve)
      expect(result[:success]).to be true
    end

    it 'returns success: true for :reject vote' do
      result = governance.vote_on_proposal(proposal_id: proposal.id, vote: :reject)
      expect(result[:success]).to be true
    end

    it 'returns the proposal_id' do
      result = governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve)
      expect(result[:proposal_id]).to eq(proposal.id)
    end

    it 'returns the vote symbol' do
      result = governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve)
      expect(result[:vote]).to eq(:approve)
    end

    it 'returns the agent_id' do
      result = governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: 'agent-1')
      expect(result[:agent_id]).to eq('agent-1')
    end

    it 'uses "default" as agent_id when not provided' do
      result = governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve)
      expect(result[:agent_id]).to eq('default')
    end

    it 'accepts string vote values and coerces to symbol' do
      result = governance.vote_on_proposal(proposal_id: proposal.id, vote: 'approve')
      expect(result[:success]).to be true
      expect(result[:vote]).to eq(:approve)
    end

    it 'returns success: false for invalid vote' do
      result = governance.vote_on_proposal(proposal_id: proposal.id, vote: :maybe)
      expect(result[:success]).to be false
    end

    it 'returns :invalid_vote error for unknown vote' do
      result = governance.vote_on_proposal(proposal_id: proposal.id, vote: :abstain)
      expect(result[:error]).to eq(:invalid_vote)
    end

    it 'accumulates multiple votes for the same proposal' do
      3.times { |i| governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "agent-#{i}") }
      tally = governance.tally_votes(proposal_id: proposal.id)
      expect(tally[:total]).to eq(3)
    end

    context 'thread safety' do
      it 'records all votes when cast concurrently' do
        threads = Array.new(10) do |i|
          Thread.new { governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "t#{i}") }
        end
        threads.each(&:join)
        tally = governance.tally_votes(proposal_id: proposal.id)
        expect(tally[:total]).to eq(10)
      end

      it 'correctly tallies mixed concurrent votes' do
        threads = []
        5.times { |i| threads << Thread.new { governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "a#{i}") } }
        5.times { |i| threads << Thread.new { governance.vote_on_proposal(proposal_id: proposal.id, vote: :reject,  agent_id: "r#{i}") } }
        threads.each(&:join)
        tally = governance.tally_votes(proposal_id: proposal.id)
        expect(tally[:approve_count]).to eq(5)
        expect(tally[:reject_count]).to eq(5)
      end
    end
  end

  # ─── tally_votes ──────────────────────────────────────────────────────────

  describe '.tally_votes' do
    let(:proposal) { create_proposal }

    it 'returns success: true' do
      result = governance.tally_votes(proposal_id: proposal.id)
      expect(result[:success]).to be true
    end

    it 'returns the proposal_id' do
      result = governance.tally_votes(proposal_id: proposal.id)
      expect(result[:proposal_id]).to eq(proposal.id)
    end

    it 'returns zero counts with no votes' do
      result = governance.tally_votes(proposal_id: proposal.id)
      expect(result[:approve_count]).to eq(0)
      expect(result[:reject_count]).to eq(0)
      expect(result[:total]).to eq(0)
    end

    it 'returns :pending verdict when total < QUORUM' do
      2.times { |i| governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "a#{i}") }
      result = governance.tally_votes(proposal_id: proposal.id)
      expect(result[:verdict]).to eq(:pending)
    end

    it 'returns :approved verdict when approve_count > reject_count and total >= QUORUM' do
      3.times { |i| governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "a#{i}") }
      result = governance.tally_votes(proposal_id: proposal.id)
      expect(result[:verdict]).to eq(:approved)
    end

    it 'preserves approval quorum after votes are reloaded from JSON persistence' do
      3.times { |index| governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "agent-#{index}") }
      serialized = Legion::JSON.dump(governance.instance_variable_get(:@votes_store).get)
      persistence_class = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence
      persistence = instance_double(persistence_class, load_votes: Legion::JSON.load(serialized))
      allow(persistence_class).to receive(:new).and_return(persistence)
      governance.instance_variable_get(:@votes_store).set(nil)

      expect(governance.tally_votes(proposal_id: proposal.id)).to include(approve_count: 3, reject_count: 0, verdict: :approved)
    end

    it 'returns :rejected verdict when reject_count >= approve_count and total >= QUORUM' do
      2.times { |i| governance.vote_on_proposal(proposal_id: proposal.id, vote: :reject,  agent_id: "r#{i}") }
      governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: 'a0')
      result = governance.tally_votes(proposal_id: proposal.id)
      expect(result[:verdict]).to eq(:rejected)
    end

    it 'returns :rejected on a tie when total >= QUORUM' do
      3.times do |i|
        governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "a#{i}")
        governance.vote_on_proposal(proposal_id: proposal.id, vote: :reject,  agent_id: "r#{i}")
      end
      result = governance.tally_votes(proposal_id: proposal.id)
      expect(result[:verdict]).to eq(:rejected)
    end

    it 'counts approve votes correctly' do
      2.times { |i| governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "a#{i}") }
      governance.vote_on_proposal(proposal_id: proposal.id, vote: :reject, agent_id: 'r0')
      result = governance.tally_votes(proposal_id: proposal.id)
      expect(result[:approve_count]).to eq(2)
      expect(result[:reject_count]).to eq(1)
    end

    it 'returns :pending for an unknown proposal_id with no votes' do
      result = governance.tally_votes(proposal_id: 'nonexistent')
      expect(result[:verdict]).to eq(:pending)
      expect(result[:total]).to eq(0)
    end

    it 'can require more votes without allowing the caller to lower the quorum' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { governance: { quorum: 4 } } }) do
        3.times { |index| governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "agent-#{index}") }
        expect(governance.tally_votes(proposal_id: proposal.id, quorum: 1)[:verdict]).to eq(:pending)
        governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: 'final')
        expect(governance.tally_votes(proposal_id: proposal.id)[:verdict]).to eq(:approved)
      end
    end

    it 'requires exactly three votes for a non-pending verdict by default' do
      quorum = 3
      (quorum - 1).times { |i| governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "a#{i}") }
      result = governance.tally_votes(proposal_id: proposal.id)
      expect(result[:verdict]).to eq(:pending)

      governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: 'final')
      result = governance.tally_votes(proposal_id: proposal.id)
      expect(result[:verdict]).to eq(:approved)
    end
  end

  # ─── approve_proposal ─────────────────────────────────────────────────────

  describe '.approve_proposal' do
    it 'reports a local approval without claiming a measured evaluation or a cache acknowledgement' do
      proposal = create_proposal
      allow(proposer).to receive(:persist_proposal).and_return(false)
      result = governance.approve_proposal(proposal_id: proposal.id)
      expect(result).to include(success: true, status: :approved, manual_decision: :approved,
                                cache_saved: false, score_source: nil, passing_evaluation: false)
      expect(proposal).not_to be_auto_approvable
    end

    it 'reports a confirmed cache write independently of a fallback evaluation' do
      proposal = create_proposal
      allow(proposer).to receive(:llm_connected?).and_return(false)
      proposer.evaluate_proposal(proposal_id: proposal.id)
      allow(proposer).to receive(:persist_proposal).with(proposal).and_return(true)
      expect(governance.approve_proposal(proposal_id: proposal.id)).to include(
        status: :approved, cache_saved: true, score_source: :fallback, passing_evaluation: false
      )
    end

    it 'returns success: true' do
      proposal = create_proposal
      result = governance.approve_proposal(proposal_id: proposal.id)
      expect(result[:success]).to be true
    end

    it 'returns status: :approved' do
      proposal = create_proposal
      result = governance.approve_proposal(proposal_id: proposal.id)
      expect(result[:status]).to eq(:approved)
    end

    it 'transitions the proposal to :approved' do
      proposal = create_proposal
      governance.approve_proposal(proposal_id: proposal.id)
      expect(proposal.status).to eq(:approved)
    end

    it 'returns the proposal_id' do
      proposal = create_proposal
      result = governance.approve_proposal(proposal_id: proposal.id)
      expect(result[:proposal_id]).to eq(proposal.id)
    end

    it 'returns success: false for non-existent proposal' do
      result = governance.approve_proposal(proposal_id: 'missing')
      expect(result[:success]).to be false
      expect(result[:error]).to eq(:not_found)
    end

    it 'accepts an optional reason keyword' do
      proposal = create_proposal
      expect { governance.approve_proposal(proposal_id: proposal.id, reason: 'looks good') }.not_to raise_error
    end
  end

  # ─── reject_proposal ──────────────────────────────────────────────────────

  describe '.reject_proposal' do
    it 'keeps a manual rejection through cache restore, later scores and quorum until explicit reversal' do
      proposal = create_proposal
      high = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |key| [key, 0.95] }
      proposer.evaluate_proposal(proposal_id: proposal.id, scores: high)
      result = governance.reject_proposal(proposal_id: proposal.id, reason: 'needs review')
      expect(result).to include(success: true, status: :rejected, manual_decision: :rejected, score_source: :supplied,
                                cache_saved: false, passing_evaluation: true, reason: 'needs review')
      expect(proposal).not_to be_auto_approvable
      cached = Legion::JSON.load(Legion::JSON.dump(proposal.to_h))
      expect(cached.values).not_to include('needs review')
      restored = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.from_h(cached)
      expect(restored.manual_decision).to eq(:rejected)
      restored.evaluate!(high)
      expect(restored.status).to eq(:rejected)

      allow(proposer).to receive(:llm_connected?).and_return(false)
      expect(proposer.evaluate_proposal(proposal_id: proposal.id)).to include(approved: false, auto_approved: false)
      expect(proposer.evaluate_proposal(proposal_id: proposal.id, scores: high)).to include(approved: false, auto_approved: false)
      allow(governance).to receive(:tally_votes).and_return(success: true, verdict: :approved)
      expect(Legion::Extensions::MindGrowth::Runners::Orchestrator).not_to receive(:build_autonomous_proposals)
      expect(governance.governance_resolved(proposal_id: proposal.id)).to include(action: :build_held, reason: :manually_rejected)
      expect(proposal.status).to eq(:rejected)
      expect(governance.approve_proposal(proposal_id: proposal.id)).to include(status: :approved, manual_decision: :approved)
      expect(proposal).to be_auto_approvable
    end

    it 'returns success: true' do
      proposal = create_proposal
      result = governance.reject_proposal(proposal_id: proposal.id)
      expect(result[:success]).to be true
    end

    it 'returns status: :rejected' do
      proposal = create_proposal
      result = governance.reject_proposal(proposal_id: proposal.id)
      expect(result[:status]).to eq(:rejected)
    end

    it 'transitions the proposal to :rejected' do
      proposal = create_proposal
      governance.reject_proposal(proposal_id: proposal.id)
      expect(proposal.status).to eq(:rejected)
    end

    it 'returns the proposal_id' do
      proposal = create_proposal
      result = governance.reject_proposal(proposal_id: proposal.id)
      expect(result[:proposal_id]).to eq(proposal.id)
    end

    it 'includes the reason in the response' do
      proposal = create_proposal
      result = governance.reject_proposal(proposal_id: proposal.id, reason: 'too risky')
      expect(result[:reason]).to eq('too risky')
    end

    it 'returns nil reason when none provided' do
      proposal = create_proposal
      result = governance.reject_proposal(proposal_id: proposal.id)
      expect(result[:reason]).to be_nil
    end

    it 'returns success: false for non-existent proposal' do
      result = governance.reject_proposal(proposal_id: 'missing')
      expect(result[:success]).to be false
      expect(result[:error]).to eq(:not_found)
    end
  end

  # ─── governance_stats ─────────────────────────────────────────────────────

  describe '.governance_stats' do
    it 'returns success: true' do
      result = governance.governance_stats
      expect(result[:success]).to be true
    end

    it 'includes total_votes key' do
      result = governance.governance_stats
      expect(result).to have_key(:total_votes)
    end

    it 'includes proposals_with_votes key' do
      result = governance.governance_stats
      expect(result).to have_key(:proposals_with_votes)
    end

    it 'includes vote_summary key' do
      result = governance.governance_stats
      expect(result).to have_key(:vote_summary)
    end

    it 'includes governance_breakdown key' do
      result = governance.governance_stats
      expect(result).to have_key(:governance_breakdown)
    end

    it 'reports zero total_votes when no votes cast' do
      result = governance.governance_stats
      expect(result[:total_votes]).to eq(0)
    end

    it 'reports zero proposals_with_votes when no votes cast' do
      result = governance.governance_stats
      expect(result[:proposals_with_votes]).to eq(0)
    end

    it 'governance_breakdown includes all GOVERNANCE_STATUSES' do
      result = governance.governance_stats
      Legion::Extensions::MindGrowth::Helpers::Constants::GOVERNANCE_STATUSES.each do |status|
        expect(result[:governance_breakdown]).to have_key(status)
      end
    end

    context 'after voting' do
      let(:proposal) { create_proposal }

      before do
        3.times { |i| governance.vote_on_proposal(proposal_id: proposal.id, vote: :approve, agent_id: "a#{i}") }
        governance.vote_on_proposal(proposal_id: proposal.id, vote: :reject, agent_id: 'r0')
      end

      it 'reflects total_votes correctly' do
        result = governance.governance_stats
        expect(result[:total_votes]).to eq(4)
      end

      it 'reflects proposals_with_votes correctly' do
        result = governance.governance_stats
        expect(result[:proposals_with_votes]).to eq(1)
      end

      it 'vote_summary for the proposal has correct approve/reject counts' do
        result = governance.governance_stats
        summary = result[:vote_summary][proposal.id]
        expect(summary[:approve]).to eq(3)
        expect(summary[:reject]).to eq(1)
        expect(summary[:total]).to eq(4)
      end
    end

    context 'with multiple proposals' do
      it 'counts votes across proposals correctly' do
        p1 = create_proposal(name: 'lex-g1')
        p2 = create_proposal(name: 'lex-g2')
        2.times { |i| governance.vote_on_proposal(proposal_id: p1.id, vote: :approve, agent_id: "a#{i}") }
        3.times { |i| governance.vote_on_proposal(proposal_id: p2.id, vote: :reject,  agent_id: "r#{i}") }
        result = governance.governance_stats
        expect(result[:total_votes]).to eq(5)
        expect(result[:proposals_with_votes]).to eq(2)
      end
    end
  end

  # ─── constant checks ──────────────────────────────────────────────────────

  describe 'constants' do
    it 'defaults to a quorum of three' do
      expect(governance.settings[:governance][:quorum]).to eq(3)
    end

    it 'refuses to record votes if a configuration tries to bypass the voting floor' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { governance: { quorum: 2 } } }) do
        expect { governance.vote_on_proposal(proposal_id: 'pending', vote: :approve) }.to raise_error(ArgumentError, /governance.quorum/)
      end
      expect(governance.tally_votes(proposal_id: 'pending')[:total]).to eq(0)
    end

    it 'GOVERNANCE_STATUSES includes :pending, :approved, :rejected, :expired' do
      statuses = Legion::Extensions::MindGrowth::Helpers::Constants::GOVERNANCE_STATUSES
      expect(statuses).to include(:pending, :approved, :rejected, :expired)
    end
  end
end
