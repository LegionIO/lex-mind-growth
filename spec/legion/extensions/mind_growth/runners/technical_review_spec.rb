# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Monitor, '.review_outcomes' do
  subject(:monitor) { described_class }

  let(:dreams) { Legion::Extensions::MindGrowth::Runners::DreamIdeation }
  let(:source) { 'Legion::Extensions::Garden::Runners::Seeds' }
  let(:client) { double('learning client') }

  def receipt(id:, success: false, at: 100, runner: source, function: 'grow', **)
    { id: id.to_s(16).rjust(64, '0'), at: at, runner_class: runner, function: function, success: success }
  end

  def supply(outcomes:)
    stub_const('Legion::Extensions::Agentic::Learning::OutcomeListener::Client', Class.new)
    allow(Legion::Extensions::Agentic::Learning::OutcomeListener::Client).to receive(:new).and_return(client)
    allow(client).to receive(:technical_outcomes).and_return(success: true, outcomes: outcomes, invocation_count: outcomes.size)
  end

  it 'distinguishes absent or older optional readers from a healthy observation' do
    expect(monitor.review_outcomes).to include(success: false, measured: false, checks: [], reason: :learning_unavailable)
    stub_const('Legion::Extensions::Agentic::Learning::OutcomeListener::Client', Class.new)
    expect(monitor.review_outcomes).to include(success: false, measured: false, checks: [], reason: :learning_unavailable)
  end

  it 'reports an empty measurement separately from a successful operation' do
    supply(outcomes: [])
    expect(monitor.review_outcomes).to include(success: false, measured: false, checks: [], reason: :insufficient_evidence)
    allow(client).to receive(:technical_outcomes).and_return(success: true, outcomes: [receipt(id: 1, success: true)])
    expect(monitor.review_outcomes(now: 101)).to include(success: true, measured: true, checks: [], failure_count: 0, invocation_count: 1)
  end

  it 'allows neither a replay nor conflicting receipts to manufacture a second failure' do
    first = receipt(id: 1)
    second = receipt(id: 2)
    supply(outcomes: [first, first.merge(at: 102), second, second.merge(success: true)])
    expect(monitor.review_outcomes(now: 110)).to include(invocation_count: 1, failure_count: 1, checks: [])
  end

  it 'retains bounded task diagnostics with their exact cited failure instead of inventing new operations' do
    rows = [1, 2].map do |id|
      receipt(id: id).merge(outcome_code:   'validation_failed',
                            task_reference: { task_id: id, attempt_id: "attempt-#{id}", scope_sha256: 'a' * 64 })
    end
    supply(outcomes: rows)
    report = monitor.review_outcomes(now: 101)
    expect(report[:checks]).to contain_exactly(
      include(runner_class: source, function: 'grow', failures: 2, evidence_ids: rows.map { |row| row[:id] },
              observations: rows.map { |row| row.slice(:id, :outcome_code, :task_reference) })
    )
    rows.first[:task_reference][:attempt_id].replace('reused')
    expect(report[:checks].first[:observations].first.dig(:task_reference, :attempt_id)).to eq('attempt-1')
  end

  it 'counts distinct authenticated task references by scope and task_id independently of attempt_id' do
    scope_a = 'a' * 64
    scope_b = 'b' * 64
    rows = [
      receipt(id: 1).merge(task_reference: { task_id: 10, attempt_id: 'first',  scope_sha256: scope_a }),
      receipt(id: 2).merge(task_reference: { task_id: 10, attempt_id: 'second', scope_sha256: scope_a }),
      receipt(id: 3).merge(task_reference: { task_id: 20, attempt_id: 'first',  scope_sha256: scope_a }),
      receipt(id: 4).merge(task_reference: { task_id: 10, attempt_id: 'first',  scope_sha256: scope_b })
    ]
    supply(outcomes: rows)
    report = monitor.review_outcomes(now: 101)
    check = report[:checks].first
    # 3 distinct (scope, task_id) pairs: (a, 10), (a, 20), (b, 10)
    expect(check[:jobs]).to eq(3)
    # evidence_ids still bounded by citation_limit (default 4)
    expect(check[:evidence_ids].size).to eq(4)
  end

  it 'reports zero jobs when failures have no authenticated task references' do
    supply(outcomes: [receipt(id: 1), receipt(id: 2)])
    report = monitor.review_outcomes(now: 101)
    check = report[:checks].first
    expect(check[:jobs]).to eq(0)
    expect(check[:failures]).to eq(2)
    expect(check[:evidence_ids].size).to eq(2)
  end

  it 'counts jobs across the full episode not just the citation window' do
    scope = 'c' * 64
    rows = (1..6).map do |id|
      receipt(id: id).merge(task_reference: { task_id: id, attempt_id: 'a', scope_sha256: scope })
    end
    supply(outcomes: rows)
    Legion::Settings.with_overlay(extensions: { mind_growth: { technical_review: { citation_limit: 2 } } }) do
      report = monitor.review_outcomes(now: 101)
      check = report[:checks].first
      # Only 2 evidence_ids due to citation_limit
      expect(check[:evidence_ids].size).to eq(2)
      # But jobs counts across all 6 failures
      expect(check[:jobs]).to eq(6)
      expect(check[:failures]).to eq(6)
    end
  end

  it 'does not forward arbitrary diagnostic payloads or merge conflicting task references' do
    first = receipt(id: 1).merge(task_reference: { error: 'private diagnostic body' })
    second = receipt(id: 2).merge(outcome_code:   'validation_failed',
                                  task_reference: { task_id: 2, attempt_id: 'one', scope_sha256: 'b' * 64 })
    conflicting = second.merge(task_reference: second[:task_reference].merge(task_id: 3))
    supply(outcomes: [first, second, conflicting, receipt(id: 4)])
    report = monitor.review_outcomes(now: 101)
    expect(report).to include(invocation_count: 2, failure_count: 2)
    expect(report[:checks]).to contain_exactly(include(evidence_ids: [first[:id], receipt(id: 4)[:id]]))
    expect(Legion::JSON.dump(report)).not_to include('private diagnostic body', 'task_reference')
  end

  it 'honors source order for recovery and new failures recorded in the same second' do
    failures = [receipt(id: 5), receipt(id: 4)]
    recovery = receipt(id: 7, success: true)
    supply(outcomes: [recovery, *failures])
    check = monitor.review_outcomes(now: 100).fetch(:checks).fetch(0)
    expect(check).to include(runner_class: source, function: 'grow', attempts: 3, failures: 2,
                             evidence_ids: failures.map { |row| row[:id] }, coverage: 0.333)
    allow(client).to receive(:technical_outcomes).and_return(success: true, outcomes: [*failures, recovery])
    expect(monitor.review_outcomes(now: 100)).to include(measured: true, checks: [])
  end

  it 'cites only the first recovery and retracts it when a later failure arrives' do
    now = Time.now.to_i
    failures = [receipt(id: 1, at: now), receipt(id: 2, at: now)]
    success = receipt(id: 3, at: now, success: true)
    next_success = receipt(id: 4, at: now, success: true)
    supply(outcomes: [*failures, success])
    agenda = dreams.dream_agenda_items
    expect(agenda).to include(items: [], count: 0, reason: :verified_recovery)
    expect(agenda[:recoveries]).to contain_exactly(
      runner_class: source, function: 'grow', failures: 2, jobs: 0, evidence_ids: failures.map { |row| row[:id] }, recovery_id: success[:id],
      description: a_string_including('succeeded after 2 consecutive failures')
    )
    allow(client).to receive(:technical_outcomes).and_return(success: true, outcomes: [*failures, success, next_success])
    expect(dreams.dream_agenda_items(technical_only: true)[:recoveries]).to eq(agenda[:recoveries])
    allow(client).to receive(:technical_outcomes).and_return(success: true, outcomes: [*failures, success, receipt(id: 5, at: now)])
    expect(dreams.dream_agenda_items).to include(items: [], recoveries: [])
  end

  it 'selects just the latest closed episode of each operation' do
    events = [false, false, true, false, false, true].map.with_index { |success, id| receipt(id: id, success: success) }
    supply(outcomes: events)
    report = monitor.review_outcomes(now: 101)
    expect(report[:recoveries]).to contain_exactly(include(recovery_id: events.last[:id], evidence_ids: [events[3][:id], events[4][:id]]))
    expect(report[:failure_count]).to eq(4)
    expect(report[:checks]).to be_empty
  end

  it 'separates operations and excludes stale, future, invalid, and self-referential evidence' do
    supply(outcomes: [
             receipt(id: 1), receipt(id: 2, function: 'plant'), receipt(id: 3, runner: 'Other'), receipt(id: 4, at: 111),
             receipt(id: 5, at: 40), receipt(id: 6, function: 'grow this'), receipt(id: 7).merge(id: 'invalid'),
             receipt(id: 8, runner: monitor.name, function: 'review_outcomes')
           ])
    Legion::Settings.with_overlay(extensions: { mind_growth: { technical_review: { window_seconds: 30 } } }) do
      expect(monitor.review_outcomes(now: 110)).to include(invocation_count: 3, checks: [])
    end
  end

  it 'uses configured bounds and prioritizes the most recent equal-size episode' do
    rows = [receipt(id: 1), receipt(id: 2, function: 'plant', at: 101), receipt(id: 3, function: 'water', at: 102)]
    supply(outcomes: rows)
    limits = { history_limit: 2, max_checks: 1, min_failures: 1, citation_limit: 1 }
    Legion::Settings.with_overlay(extensions: { mind_growth: { technical_review: limits } }) do
      report = Legion::Extensions::MindGrowth::Client.new.review_outcomes(now: 103)
      expect(report).to include(failure_count: 2, invocation_count: 2)
      expect(report[:checks]).to contain_exactly(include(function: 'water', evidence_ids: [rows.last[:id]]))
    end
  end

  it 'keeps independent failures in the bounded history when review jobs finish' do
    failures = [receipt(id: 1), receipt(id: 2)]
    reviews = [
      receipt(id: 3, runner: monitor.name, function: 'review_outcomes', success: true),
      receipt(id: 4, runner: 'Legion::Extensions::Synapse::Runners::GaiaReport', function: 'review_workflow', success: true),
      receipt(id: 5, runner: 'Legion::Extensions::MindGrowth::Runners::Orchestrator', function: 'run_growth_cycle', success: true),
      receipt(id: 6, runner: 'Legion::Extensions::MindGrowth::Runners::Orchestrator', function: 'run_growth_cycle', success: false)
    ]
    supply(outcomes: [receipt(id: 0, function: 'older'), *failures, *reviews])
    Legion::Settings.with_overlay(extensions: { mind_growth: { technical_review: { history_limit: 2 } } }) do
      report = monitor.review_outcomes(now: 101)
      expect(report).to include(invocation_count: 2, failure_count: 2, recoveries: [])
      expect(report[:checks]).to contain_exactly(include(function: 'grow', evidence_ids: failures.map { |row| row[:id] }))
      expect(client).to have_received(:technical_outcomes).with(exclude_operations: contain_exactly(
        [monitor.name, 'review_outcomes'],
        [monitor.name, 'review_workflow'],
        [monitor.name, 'review_changes'],
        %w[Legion::Extensions::MindGrowth::Runners::Orchestrator run_growth_cycle],
        %w[Legion::Extensions::Eval::Canary::Runners::Technical evaluate_change],
        %w[Legion::Extensions::Synapse::Runners::GaiaReport review_workflow]
      ))
    end
  end

  it 'rejects invalid policy before touching the optional reader' do
    supply(outcomes: [])
    expect(client).not_to receive(:technical_outcomes)
    [{ min_failures: 0 }, { max_checks: 0 }, { history_limit: 2, min_failures: 3 }].each do |invalid|
      Legion::Settings.with_overlay(extensions: { mind_growth: { technical_review: invalid } }) do
        expect { monitor.review_outcomes }.to raise_error(ArgumentError, /technical_review/)
      end
    end
  end

  it 'retains an unavailable reason and propagates programming errors' do
    supply(outcomes: [])
    allow(client).to receive(:technical_outcomes).and_return(success: false, reason: :storage_error, outcomes: [])
    expect(monitor.review_outcomes).to include(success: false, reason: :storage_error, measured: false, checks: [])
    allow(client).to receive(:technical_outcomes).and_raise(NoMethodError, 'broken reader')
    expect { monitor.review_outcomes }.to raise_error(NoMethodError, /broken reader/)
  end

  it 'puts only technical evidence in the agenda and leaves governance and human goals alone' do
    now = Time.now.to_i
    rows = [receipt(id: 1, at: now), receipt(id: 2, at: now)]
    supply(outcomes: rows.map { |row| row.merge(payload: 'not an observation') })
    expect(Legion::Extensions::MindGrowth::Runners::Proposer).not_to receive(:propose_concept)
    expect(Legion::Extensions::MindGrowth::Runners::Analyzer).not_to receive(:recommend_practice)
    agenda = dreams.dream_agenda_items
    expect(agenda).to include(success: true, count: 1)
    item = agenda.fetch(:items).first
    expect(item).to include(type: :architectural_gap, weight: 1.0)
    expect(item[:content]).to include(model: :technical_execution, coverage: 0.0, gap_name: "#{source}#grow",
                                      question: a_string_including('recovery'), description: a_string_including('2 tracked calls'))
    expect(item.dig(:content, :evidence, :evidence_ids)).to eq(rows.map { |row| row[:id] })
    expect(Legion::JSON.dump(item)).not_to include('not an observation')
    expect(dreams.dream_agenda_items).to eq(agenda)
    allow(client).to receive(:technical_outcomes).and_return(success: true, outcomes: [*rows, receipt(id: 3, at: now, success: true)])
    expect(dreams.dream_agenda_items).to include(items: [], count: 0)
  end

  it 'does not read the local history for supplied inventories or when disabled' do
    supply(outcomes: [])
    expect(client).not_to receive(:technical_outcomes)
    dreams.dream_agenda_items(existing_extensions: [:working_memory])
    expect(dreams.dream_agenda_items(technical_only: true, existing_extensions: [])).to include(success: false, reason: :conflicting_inputs)
    Legion::Settings.with_overlay(extensions: { mind_growth: { enabled: false } }) do
      expect(monitor.review_outcomes).to include(measured: false, reason: :disabled)
      expect(dreams.dream_agenda_items).to include(items: [], reason: :disabled)
    end
  end

  it 'rechecks just the same open questions without rescanning the architecture' do
    now = Time.now.to_i
    supply(outcomes: [receipt(id: 1, at: now), receipt(id: 2, at: now)])
    questions = dreams.dream_agenda_items.fetch(:items)
    expect(Legion::Extensions::MindGrowth::Runners::Proposer).not_to receive(:analyze_gaps)
    expect(dreams.dream_agenda_items(technical_only: true)).to include(success: true, measured: true, items: questions, count: 1)
  end
end
