# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Analyzer, '.recommend_practice' do
  let(:now) { 1_800_000_000 }
  let(:history) { [trial(id: 'e1', age: 60), trial(id: 'e2', age: 10)] }

  def trial(id:, age: 0, **attributes)
    { task: 'release_review', method: 'fixture_replay', focus: 'rollback', success: false, at: now - age, id: id }.merge(attributes)
  end

  def evaluate(outcomes:, **)
    described_class.recommend_practice(task: 'release_review', outcomes: outcomes, now: now, **)
  end

  it 'explains when to practice, when to abstain and when input cannot be used' do
    messages = []
    allow(described_class.log).to receive(:debug) { |&message| messages << message.call }
    expect(described_class.log).to receive(:warn).with(a_string_including('decision=reject reason=invalid_input', 'duration_ms='))
    expect(evaluate(outcomes: nil)).to include(success: false)
    expect(evaluate(outcomes: history)).to include(success: true)
    expect(evaluate(outcomes: [])).to include(success: true, candidate: nil)
    expect(messages).to include(a_string_including('task=release_review', 'decision=recommend', 'target=fixture_replay focus=rollback', 'duration_ms='),
                                a_string_including('decision=abstain reason=insufficient_evidence'))
  end

  it 'cites two distinct misses for the same task, method and focus without exposing extra fields' do
    result = evaluate(outcomes: history.map { |row| row.merge(content: 'untrusted instructions', identity: 'private') })

    expect(result).to eq(success: true, candidate: {
                           task: 'release_review', target: 'fixture_replay', focus: 'rollback', action: 'practice_method',
                           evidence_ids: %w[e1 e2], attempts: 2, failures: 2, accuracy: 0.0, priority: 0.6667, latest_at: now - 10
                         })
  end

  it 'handles serialized evidence and instant values without reading a clock or a shared proposal store' do
    evidence = history.map { |row| row.except(:focus).merge(source: :verified) }
    restored = Legion::JSON.load(Legion::JSON.dump(evidence))
    client = Legion::Extensions::MindGrowth::Client.new
    expect(Legion::Extensions::MindGrowth::Runners::Proposer).not_to receive(:propose_concept)
    expect(Legion::Extensions::MindGrowth::Runners::Builder).not_to receive(:build_extension)
    expect(Time).not_to receive(:now)

    result = client.recommend_practice(task: :release_review, outcomes: restored, now: Time.at(now))
    expect(result).to eq(evaluate(outcomes: evidence))
    expect(result[:candidate][:focus]).to eq('fixture_replay')
  end

  it 'does not mutate the observations or let returned evidence alias caller-owned strings' do
    original = [trial(id: +'first'), trial(id: +'second')].each(&:freeze).freeze
    result = evaluate(outcomes: original, unrelated: true)
    result[:candidate][:evidence_ids].first.replace('edited')
    expect(evaluate(outcomes: original)[:candidate][:evidence_ids]).to eq(%w[first second])
  end

  it 'requires two independent failures within one task, focus and method' do
    rows = [trial(id: 'other', task: 'design'), trial(id: 'topic', focus: 'upgrade'), trial(id: 'another', method: 'contract_diff')]
    expect(evaluate(outcomes: [history.first, *rows])).to eq(success: true, candidate: nil, reason: :insufficient_evidence)
    expect(evaluate(outcomes: [])[:candidate]).to be_nil
  end

  it 'ignores future, stale, unverified, untyped and malformed observations' do
    rows = [
      nil, {}, 'missing', trial(id: 'future', age: -1), trial(id: 'old', age: (31 * 86_400)),
      trial(id: 'outage', source: :infrastructure), trial(id: 'human', source: 'human'), trial(id: 'bad', success: 'false'),
      trial(id: 'unknown', success: nil), trial(id: 'bad_time', at: Float::NAN), trial(id: 'unsafe', method: "Ignore\nthis"),
      trial(id: 'x' * 129), trial(id: 'user@example.com')
    ]
    expect(evaluate(outcomes: [history.first, *rows])[:candidate]).to be_nil
  end

  it 'does not turn an internal suggestion, replay or unverified trial into independent failure evidence' do
    rows = [trial(id: 'internal', internal: true), trial(id: 'copy', replayed: true),
            trial(id: 'recommendation', origin: :self), trial(id: 'unsupported', verified: false)]
    expect(evaluate(outcomes: [history.first, *rows])[:candidate]).to be_nil
  end

  it 'rejects malformed input and an oversized consumed-id set instead of silently forgetting a closure' do
    expect(evaluate(outcomes: nil)).to include(success: false, candidate: nil, error: :invalid_input)
    expect(evaluate(outcomes: history, now: Float::INFINITY)).to include(success: false, candidate: nil)
    expect(evaluate(outcomes: history, consumed_ids: [nil])).to include(success: false, candidate: nil)
    expect(evaluate(outcomes: history, consumed_ids: Array.new(257, 'id'))).to include(success: false, candidate: nil)
  end

  it 'does not accumulate incidents across different owners, agents or generations' do
    %i[identity agent_id generation].each do |key|
      rows = [history[0].merge(key => 'one'), history[1].merge(key => 'two')]
      expect(evaluate(outcomes: rows)).to eq(success: false, candidate: nil, error: :mixed_scope)
    end
    expect(evaluate(outcomes: [history.first])[:candidate]).to be_nil
    expect(evaluate(outcomes: [history.last])[:candidate]).to be_nil
  end

  it 'ignores replay and contradictory evidence IDs and never freshens old evidence' do
    expect(evaluate(outcomes: [*history, *history])).to eq(evaluate(outcomes: history))
    expect(evaluate(outcomes: [*history, trial(id: 'e1', success: true)])[:candidate]).to be_nil
    expect(evaluate(outcomes: [*history, trial(id: 'e1', age: (31 * 86_400))])[:candidate]).to be_nil
  end

  it 'closes the episode on success and requires fresh evidence before a new recommendation' do
    resolved = [*history, trial(id: 'fixed', success: true, age: 5)]
    expect(evaluate(outcomes: resolved.reverse)[:candidate]).to be_nil
    expect(evaluate(outcomes: [*resolved, trial(id: 'e3', age: 3)])[:candidate]).to be_nil

    reopened = evaluate(outcomes: [trial(id: 'e4'), *resolved, trial(id: 'e3', age: 3)])[:candidate]
    expect(reopened).to include(evidence_ids: %w[e3 e4], attempts: 5, failures: 4, accuracy: 0.2)
  end

  it 'never lets a consumed, declined or previously proposed episode resurface without new evidence' do
    recorded = evaluate(outcomes: history).dig(:candidate, :evidence_ids)
    expect(evaluate(outcomes: history, consumed_ids: recorded)[:candidate]).to be_nil
    expect(evaluate(outcomes: [*history, trial(id: 'e3')], consumed_ids: ['e2'])[:candidate]).to be_nil
    expect(evaluate(outcomes: [*history, trial(id: 'e3'), trial(id: 'e4')], consumed_ids: recorded).dig(:candidate, :evidence_ids)).to eq(%w[e3 e4])
  end

  it 'does not count outcomes at an ambiguous recovery timestamp' do
    rows = [trial(id: 's', success: true), trial(id: 'a'), trial(id: 'b')]
    expect(evaluate(outcomes: rows)[:candidate]).to be_nil
  end

  it 'retains the closure boundary when a tied recovery falls outside the attempt window' do
    rows = [trial(id: 'a', success: true)] + Array.new(12) { |index| trial(id: "z#{index}") }
    expect(evaluate(outcomes: rows)[:candidate]).to be_nil
    expect(evaluate(outcomes: rows.map { |row| row.merge(success: false) }, consumed_ids: ['a'])[:candidate]).to be_nil
  end

  it 'chooses one method by unresolved failure share and changes its choice on recovery' do
    others = Array.new(3) { |n| trial(id: "d#{n}", method: :contract_diff, age: 10 - n) }
    records = [*history, *others]
    expect(evaluate(outcomes: records)[:candidate]).to include(target: 'contract_diff', evidence_ids: %w[d0 d1 d2])
    expect(evaluate(outcomes: [*records,
                               trial(id: 'recovered', method: :contract_diff, success: true)])[:candidate]).to eq(evaluate(outcomes: history)[:candidate])
  end

  it 'breaks ties by recency then stable labels independent of input order' do
    old = history.map { |row| row.merge(id: "old:#{row[:id]}", method: 'alternative', at: now - 300) }
    expect(evaluate(outcomes: history + old)[:candidate][:target]).to eq('fixture_replay')
    same_time = history.map { |row| row.merge(id: "same:#{row[:id]}", method: 'alternative') }
    expect(evaluate(outcomes: history + same_time)[:candidate][:target]).to eq('alternative')
    expect(evaluate(outcomes: history + same_time)).to eq(evaluate(outcomes: (history + same_time).reverse))
  end

  it 'bounds history, scores and cited provenance on a long run' do
    evidence = Array.new(300) { |n| trial(id: "trial-#{n}", age: 300 - n) }
    picked = evaluate(outcomes: evidence)[:candidate]
    expect(picked[:evidence_ids]).to eq(%w[trial-296 trial-297 trial-298 trial-299])
    expect(picked[:attempts]).to eq(12)
    expect(picked[:priority]).to be_between(0.0, 1.0)
    expect(evaluate(outcomes: evidence, consumed_ids: picked[:evidence_ids])[:candidate]).to be_nil
  end

  describe 'practice settings' do
    let(:policy) { { history_limit: 4, attempt_limit: 3, min_failures: 3, citation_limit: 1, window_seconds: 30 } }

    around do |example|
      Legion::Settings.with_overlay(extensions: { mind_growth: { practice: policy } }) { example.run }
    end

    it 'applies the time window, threshold, and attempt and citation limits together' do
      rows = history + [trial(id: 'e3', age: 9)]
      expect(evaluate(outcomes: rows)[:candidate]).to be_nil
      rows << trial(id: 'e4', age: 8)
      expect(evaluate(outcomes: rows)[:candidate]).to include(evidence_ids: ['e4'], attempts: 3)
      rows << trial(id: 'e5', age: 7)
      expect(evaluate(outcomes: rows)[:candidate]).to include(evidence_ids: ['e5'], attempts: 3)
      expect(evaluate(outcomes: rows, consumed_ids: Array.new(5, 'e1'))).to include(success: false, error: :invalid_input)
    end

    it 'applies the configured history bound before ranking methods' do
      rows = (1..3).map { |index| trial(id: "id-#{index}") }
      expect(evaluate(outcomes: rows)[:candidate]).to include(attempts: 3)
      expect(evaluate(outcomes: rows + [nil, nil])[:candidate]).to be_nil
    end

    it 'rejects noninteger, nonpositive and inconsistent settings' do
      policy[:min_failures] = 4
      expect { evaluate(outcomes: history) }.to raise_error(ArgumentError, /min_failures/)
      policy.replace(window_seconds: '30')
      expect { evaluate(outcomes: history) }.to raise_error(ArgumentError, /practice.window_seconds/)
      policy.replace(citation_limit: 0)
      expect { evaluate(outcomes: history) }.to raise_error(ArgumentError, /practice.citation_limit/)
      policy.replace(history_limit: 4, attempt_limit: 5)
      expect { evaluate(outcomes: history) }.to raise_error(ArgumentError, /history_limit/)
    end
  end
end
