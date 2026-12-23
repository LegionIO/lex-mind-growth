# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::CompetitiveEvolver do
  subject(:evolver) { described_class }

  # Reset internal state between tests
  after do
    described_class.instance_variable_get(:@competitions).clear
  end

  # ─── helpers ──────────────────────────────────────────────────────────────

  def build_extension(name:, invocation_count: 100, error_rate: 0.01, avg_latency_ms: 50,
                      impact_score: 0.7, health_score: 0.8, category: :cognition)
    { name: name, invocation_count: invocation_count, error_rate: error_rate,
      avg_latency_ms: avg_latency_ms, impact_score: impact_score,
      health_score: health_score, category: category }
  end

  def create_and_return_id(gap: 'working_memory', proposal_ids: %w[p1 p2])
    result = evolver.create_competition(gap: gap, proposal_ids: proposal_ids)
    result[:competition_id]
  end

  # ─── constants ───────────────────────────────────────────────────────────

  describe 'constants' do
    it 'defines COMPETITION_STATUSES' do
      expect(described_class::COMPETITION_STATUSES).to contain_exactly(
        :pending, :active, :evaluating, :decided, :cancelled
      )
    end

    it 'defines MIN_TRIAL_ITERATIONS as 10' do
      expect(described_class::MIN_TRIAL_ITERATIONS).to eq(10)
    end
  end

  # ─── create_competition ─────────────────────────────────────────────────

  describe '.create_competition' do
    it 'returns success: true with a competition_id' do
      result = evolver.create_competition(gap: 'attention', proposal_ids: %w[p1 p2])
      expect(result[:success]).to be true
      expect(result[:competition_id]).to be_a(String)
    end

    it 'returns the gap and competitor count' do
      result = evolver.create_competition(gap: 'attention', proposal_ids: %w[p1 p2 p3])
      expect(result[:gap]).to eq('attention')
      expect(result[:competitors]).to eq(3)
    end

    it 'requires at least 2 competitors' do
      result = evolver.create_competition(gap: 'attention', proposal_ids: ['p1'])
      expect(result[:success]).to be false
      expect(result[:reason]).to eq(:insufficient_competitors)
    end

    it 'requires distinct competitors' do
      result = evolver.create_competition(gap: 'attention', proposal_ids: %w[p1 p1])
      expect(result).to include(success: false, reason: :insufficient_competitors)
    end

    it 'returns failure for empty proposal_ids' do
      result = evolver.create_competition(gap: 'attention', proposal_ids: [])
      expect(result[:success]).to be false
    end

    it 'creates competition in :pending status' do
      cid = create_and_return_id
      status = evolver.competition_status(competition_id: cid)
      expect(status[:status]).to eq(:pending)
    end
  end

  # ─── run_trial ──────────────────────────────────────────────────────────

  describe '.run_trial' do
    let(:competition_id) { create_and_return_id }

    it 'returns success: true with trial data' do
      ext = build_extension(name: 'ext-a')
      result = evolver.run_trial(competition_id: competition_id, extension: ext)
      expect(result[:success]).to be true
      expect(result[:trial][:extension_name]).to eq('ext-a')
    end

    it 'records the fitness score from FitnessEvaluator' do
      ext = build_extension(name: 'ext-a', invocation_count: 1000, impact_score: 0.9, health_score: 1.0)
      result = evolver.run_trial(competition_id: competition_id, extension: ext)
      expect(result[:trial][:fitness]).to be > 0
    end

    it 'transitions competition to :active on first trial' do
      ext = build_extension(name: 'ext-a')
      evolver.run_trial(competition_id: competition_id, extension: ext)
      status = evolver.competition_status(competition_id: competition_id)
      expect(status[:status]).to eq(:active)
    end

    it 'returns failure for nonexistent competition' do
      ext = build_extension(name: 'ext-a')
      result = evolver.run_trial(competition_id: 'bogus', extension: ext)
      expect(result[:success]).to be false
      expect(result[:reason]).to eq(:not_found)
    end

    it 'returns failure for decided competition' do
      cid = create_and_return_id
      ext_a = build_extension(name: 'ext-a', invocation_count: 1000, impact_score: 0.9)
      ext_b = build_extension(name: 'ext-b', invocation_count: 10, impact_score: 0.1)
      evolver.run_trial(competition_id: cid, extension: ext_a)
      evolver.run_trial(competition_id: cid, extension: ext_b)
      evolver.declare_winner(competition_id: cid)

      result = evolver.run_trial(competition_id: cid, extension: ext_a)
      expect(result[:success]).to be false
      expect(result[:reason]).to eq(:already_decided)
    end

    it 'uses extension_name if name is not present' do
      ext = { extension_name: 'ext-fallback', invocation_count: 50, error_rate: 0.0,
              avg_latency_ms: 10, impact_score: 0.5, health_score: 0.7 }
      result = evolver.run_trial(competition_id: competition_id, extension: ext)
      expect(result[:trial][:extension_name]).to eq('ext-fallback')
    end

    it 'records custom iteration count' do
      ext = build_extension(name: 'ext-a')
      result = evolver.run_trial(competition_id: competition_id, extension: ext, iterations: 50)
      expect(result[:trial][:iterations]).to eq(50)
    end

    it 'does not consider an invented iteration count to be evidence of an invocation' do
      result = evolver.run_trial(competition_id: competition_id, extension: { name: 'unobserved' }, iterations: 10)
      expect(result).to include(success: false, reason: :unmeasured)
      expect(evolver.competition_status(competition_id: competition_id)).to include(trial_count: 0)
    end

    it 'retains the old iteration and history arguments and applies defaults from settings' do
      policy = { trial_iterations: 24, history_limit: 1 }
      Legion::Settings.with_overlay(extensions: { mind_growth: { competition: policy } }) do
        create_and_return_id
        result = evolver.run_trial(competition_id: competition_id, extension: build_extension(name: 'sample'))
        expect(result[:trial]).to include(iterations: 24, source: :reported_metrics, invocations: 100)
        expect(evolver.competition_history[:count]).to eq(1)
        expect(evolver.competition_history(limit: 2)[:count]).to eq(2)
      end
    end
  end

  # ─── compare_results ────────────────────────────────────────────────────

  describe '.compare_results' do
    let(:competition_id) { create_and_return_id }

    it 'reports an empty comparison followed by the fitness and latency of a real trial' do
      messages = []
      allow(evolver.log).to receive(:debug) { |&message| messages << message.call }
      evolver.compare_results(competition_id: competition_id)
      evolver.run_trial(competition_id: competition_id, extension: build_extension(name: 'candidate', avg_latency_ms: 20))
      evolver.compare_results(competition_id: competition_id)
      expect(messages).to include(a_string_including('operation=compare_results', "competition_id=#{competition_id}", 'reason=no_trials'),
                                  a_string_including('operation=compare_results', 'trials=1 leader=candidate fitness=', 'avg_latency_ms=20'))
    end

    it 'returns empty comparison when no trials exist' do
      result = evolver.compare_results(competition_id: competition_id)
      expect(result[:success]).to be true
      expect(result[:comparison]).to be_empty
      expect(result[:leader]).to be_nil
    end

    it 'ranks extensions by fitness descending' do
      ext_high = build_extension(name: 'winner', invocation_count: 1000, impact_score: 0.9, health_score: 1.0)
      ext_low  = build_extension(name: 'loser', invocation_count: 10, impact_score: 0.1, health_score: 0.3)
      evolver.run_trial(competition_id: competition_id, extension: ext_low)
      evolver.run_trial(competition_id: competition_id, extension: ext_high)

      result = evolver.compare_results(competition_id: competition_id)
      expect(result[:leader]).to eq('winner')
      expect(result[:comparison].first[:rank]).to eq(1)
      expect(result[:comparison].first[:extension_name]).to eq('winner')
    end

    it 'breaks ties by lower latency' do
      ext_a = build_extension(name: 'fast', invocation_count: 100, impact_score: 0.7,
                              health_score: 0.8, avg_latency_ms: 10)
      ext_b = build_extension(name: 'slow', invocation_count: 100, impact_score: 0.7,
                              health_score: 0.8, avg_latency_ms: 500)
      evolver.run_trial(competition_id: competition_id, extension: ext_a)
      evolver.run_trial(competition_id: competition_id, extension: ext_b)

      result = evolver.compare_results(competition_id: competition_id)
      expect(result[:leader]).to eq('fast')
    end

    it 'returns failure for nonexistent competition' do
      result = evolver.compare_results(competition_id: 'bogus')
      expect(result[:success]).to be false
    end

    it 'includes all trial data in comparison' do
      ext = build_extension(name: 'solo', error_rate: 0.05, avg_latency_ms: 42)
      evolver.run_trial(competition_id: competition_id, extension: ext)
      result = evolver.compare_results(competition_id: competition_id)
      entry = result[:comparison].first
      expect(entry).to include(:fitness, :error_rate, :avg_latency_ms, :rank)
    end
  end

  # ─── declare_winner ─────────────────────────────────────────────────────

  describe '.declare_winner' do
    let(:competition_id) { create_and_return_id }

    before do
      ext_a = build_extension(name: 'champion', invocation_count: 1000, impact_score: 0.9, health_score: 1.0)
      ext_b = build_extension(name: 'challenger', invocation_count: 10, impact_score: 0.1, health_score: 0.3)
      evolver.run_trial(competition_id: competition_id, extension: ext_a)
      evolver.run_trial(competition_id: competition_id, extension: ext_b)
    end

    it 'returns success: true with the winner' do
      result = evolver.declare_winner(competition_id: competition_id)
      expect(result[:success]).to be true
      expect(result[:winner]).to eq('champion')
    end

    it 'returns the losers list' do
      result = evolver.declare_winner(competition_id: competition_id)
      expect(result[:losers]).to contain_exactly('challenger')
    end

    it 'transitions competition to :decided' do
      evolver.declare_winner(competition_id: competition_id)
      status = evolver.competition_status(competition_id: competition_id)
      expect(status[:status]).to eq(:decided)
    end

    it 'sets the winner on the competition' do
      evolver.declare_winner(competition_id: competition_id)
      status = evolver.competition_status(competition_id: competition_id)
      expect(status[:winner]).to eq('champion')
    end

    it 'calls Evolver.replace_extension for each loser' do
      expect(Legion::Extensions::MindGrowth::Runners::Evolver).to receive(:replace_extension)
        .with(old_name: 'challenger', new_proposal_id: 'winner:champion')
        .and_return({ success: true, replaced: 'challenger' })
      evolver.declare_winner(competition_id: competition_id)
    end

    it 'returns failure for nonexistent competition' do
      result = evolver.declare_winner(competition_id: 'bogus')
      expect(result[:success]).to be false
      expect(result[:reason]).to eq(:not_found)
    end

    it 'returns failure when already decided' do
      evolver.declare_winner(competition_id: competition_id)
      result = evolver.declare_winner(competition_id: competition_id)
      expect(result[:success]).to be false
      expect(result[:reason]).to eq(:already_decided)
    end

    it 'returns failure when no trials exist' do
      cid = create_and_return_id(proposal_ids: %w[x y])
      result = evolver.declare_winner(competition_id: cid)
      expect(result[:success]).to be false
      expect(result[:reason]).to eq(:no_trials)
    end

    it 'does not replace an extension on a missing observation or tie' do
      expect(Legion::Extensions::MindGrowth::Runners::Evolver).not_to receive(:replace_extension)
      cid = create_and_return_id
      evolver.run_trial(competition_id: cid, extension: build_extension(name: 'left'))
      expect(evolver.declare_winner(competition_id: cid)).to include(success: false, reason: :incomplete_trials)
      evolver.run_trial(competition_id: cid, extension: build_extension(name: 'right'))
      expect(evolver.declare_winner(competition_id: cid)).to include(success: false, reason: :tied)
      expect(evolver.competition_status(competition_id: cid)).to include(status: :active, winner: nil)
    end

    it 'allows retry after a failed replacement without claiming a winner' do
      allow(Legion::Extensions::MindGrowth::Runners::Evolver).to receive(:replace_extension)
        .and_return({ success: false }, { success: true })
      expect(evolver.declare_winner(competition_id: competition_id)).to include(success: false, reason: :replacement_failed)
      expect(evolver.competition_status(competition_id: competition_id)).to include(status: :active, winner: nil)
      expect(evolver.declare_winner(competition_id: competition_id)).to include(success: true, winner: 'champion')
    end

    it 'does not replace a loser twice while another decision is being recorded' do
      started = Queue.new
      release = Queue.new
      id = competition_id
      expect(Legion::Extensions::MindGrowth::Runners::Evolver).to receive(:replace_extension).once do
        started << true
        raise 'replacement not released' unless release.pop(timeout: 5)

        { success: true }
      end

      first = Thread.new { evolver.declare_winner(competition_id: id) }
      begin
        expect(started.pop(timeout: 2)).to be(true)
        expect(evolver.declare_winner(competition_id: id)).to include(success: false, reason: :decision_in_progress)
        late = evolver.run_trial(competition_id: id, extension: build_extension(name: 'challenger'))
        expect(late).to include(success: false, reason: :trial_not_admitted)
      ensure
        release << true
        result = first.value
      end
      expect(result).to include(success: true, winner: 'champion')
    end
  end

  # ─── competition_status ─────────────────────────────────────────────────

  describe '.competition_status' do
    it 'returns competition details' do
      cid = create_and_return_id(gap: 'prediction', proposal_ids: %w[a b c])
      result = evolver.competition_status(competition_id: cid)
      expect(result[:success]).to be true
      expect(result[:gap]).to eq('prediction')
      expect(result[:competitors]).to eq(%w[a b c])
      expect(result[:trial_count]).to eq(0)
    end

    it 'returns failure for nonexistent competition' do
      result = evolver.competition_status(competition_id: 'missing')
      expect(result[:success]).to be false
    end
  end

  # ─── active_competitions ────────────────────────────────────────────────

  describe '.active_competitions' do
    it 'returns empty list when no competitions exist' do
      result = evolver.active_competitions
      expect(result[:success]).to be true
      expect(result[:count]).to eq(0)
    end

    it 'includes pending and active competitions' do
      create_and_return_id(gap: 'gap1')
      cid2 = create_and_return_id(gap: 'gap2')
      evolver.run_trial(competition_id: cid2, extension: build_extension(name: 'e1'))

      result = evolver.active_competitions
      expect(result[:count]).to eq(2)
    end

    it 'excludes decided competitions' do
      cid = create_and_return_id
      evolver.run_trial(competition_id: cid, extension: build_extension(name: 'a', invocation_count: 1000))
      evolver.run_trial(competition_id: cid, extension: build_extension(name: 'b', invocation_count: 1))
      evolver.declare_winner(competition_id: cid)

      result = evolver.active_competitions
      expect(result[:count]).to eq(0)
    end
  end

  # ─── competition_history ────────────────────────────────────────────────

  describe '.competition_history' do
    it 'returns empty list when no competitions exist' do
      result = evolver.competition_history
      expect(result[:success]).to be true
      expect(result[:count]).to eq(0)
    end

    it 'returns competitions sorted by most recent first' do
      create_and_return_id(gap: 'first')
      _cid2 = create_and_return_id(gap: 'second')

      result = evolver.competition_history
      expect(result[:count]).to eq(2)
      expect(result[:competitions].first[:gap]).to eq('second')
    end

    it 'respects the limit parameter' do
      3.times { |i| create_and_return_id(gap: "gap-#{i}") }
      result = evolver.competition_history(limit: 2)
      expect(result[:count]).to eq(2)
    end

    it 'includes winner and trial_count for decided competitions' do
      cid = create_and_return_id
      evolver.run_trial(competition_id: cid, extension: build_extension(name: 'w', invocation_count: 1000))
      evolver.run_trial(competition_id: cid, extension: build_extension(name: 'l', invocation_count: 1))
      evolver.declare_winner(competition_id: cid)

      result = evolver.competition_history
      entry = result[:competitions].find { |c| c[:id] == cid }
      expect(entry[:winner]).to eq('w')
      expect(entry[:trial_count]).to eq(2)
    end
  end

  # ─── thread safety ─────────────────────────────────────────────────────

  describe 'thread safety' do
    it 'handles concurrent competition creation' do
      threads = Array.new(10) do |i|
        Thread.new { evolver.create_competition(gap: "gap-#{i}", proposal_ids: %w[a b]) }
      end
      results = threads.map(&:value)
      expect(results.count { |r| r[:success] }).to eq(10)
      expect(evolver.competition_history[:count]).to eq(10)
    end
  end
end
