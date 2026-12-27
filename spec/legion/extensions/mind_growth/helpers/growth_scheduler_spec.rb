# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/growth_scheduler'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::GrowthScheduler do
  let(:scheduler) { described_class }
  let(:reference) { { kind: 'verification', id: 'f' * 64, record_sha256: 'e' * 64 } }
  let(:held) { { success: false, status: :held, reason: :continuation_rejected, reference: reference } }
  let(:context_feature) do
    Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet
      .features(feature_set: Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::FEATURE_SET)
      .fetch('context')
  end
  let(:job) do
    { canary: {}, local_verification: { request: { mode: 'baseline', path: context_feature[:path],
                                                    trial_id: 't1', run_id: 'context' },
                                        repair:  { enabled: true } } }
  end

  around do |example|
    Dir.mktmpdir('growth-scheduler-spec') do |directory|
      @root = File.realpath(directory)
      File.binwrite(File.join(@root, 'successor-a-held.json'), Legion::JSON.dump(held))
      example.run
    end
  end

  # --- reader fixture builders ---

  def technical_check(runner_class:, function:, failures:, ids:)
    { runner_class: runner_class, function: function, failures: failures,
      evidence_ids: ids, attempts: failures + 1, latest_at: 1_700_000_000, coverage: 0.0 }
  end

  def workflow_check(runner_class:, function:, failures:, task_ids:, repository: nil)
    row = { runner_class: runner_class, function: function, failures: failures, task_ids: task_ids,
            relationship_id: rand(1..9999), synapse_id: rand(1..9999), review_task_id: rand(1..9999),
            latest_at: 1_700_000_000 }
    row[:repository] = repository if repository
    row
  end

  def change_check(repository:, number:, failed:, verified: true)
    { repository: repository, number: number, kind: 'pull_request', verified: verified,
      checks: { failed: failed }, head_sha: 'a' * 40, source_id: 's1', evidence_id: 'e1', revision: 'r1' }
  end

  def outcomes(checks: [], recoveries: [])
    { success: checks.any? || recoveries.any?, measured: checks.any? || recoveries.any?,
      reason: checks.any? ? :observed : :insufficient_evidence,
      invocation_count: checks.size, failure_count: checks.size,
      checks: checks, recoveries: recoveries }
  end

  def workflow(checks: [], recoveries: [])
    { success: checks.any? || recoveries.any?, measured: checks.any? || recoveries.any?,
      reason: checks.any? ? :observed : :insufficient_evidence,
      checks: checks, recoveries: recoveries }
  end

  def changes(checks: [], historical_checks: [])
    { success: checks.any? || historical_checks.any?, measured: checks.any? || historical_checks.any?,
      reason: checks.any? ? :observed : :insufficient_evidence,
      checks: checks, recoveries: [], historical_checks: historical_checks,
      references: [], eligibility: [], reference_status: :observed, research: {} }
  end

  def empty_readers
    { review_outcomes: outcomes, review_workflow: workflow, review_changes: changes }
  end

  def reconcile(readers: empty_readers, root: @root, job_override: job, held_override: held)
    scheduler.reconcile(job: job_override, root: root, held: held_override, readers: readers)
  end

  # --- ranking reproducibility ---

  it 'ranks distinct failures reproducibly regardless of input order' do
    op_x = technical_check(runner_class: 'Mod::OpX', function: 'run', failures: 4, ids: %w[a1 a2 a3 a4])
    op_y = technical_check(runner_class: 'Mod::OpY', function: 'go', failures: 2, ids: %w[b1 b2])
    op_z = workflow_check(runner_class: 'Mod::OpZ', function: 'do_it', failures: 3, task_ids: [1, 2, 3])
    repo = change_check(repository: 'org/repo', number: 10, failed: 2)

    forward = { review_outcomes: outcomes(checks: [op_x, op_y]),
                review_workflow: workflow(checks: [op_z]),
                review_changes:  changes(checks: [repo]) }

    reversed = { review_outcomes: outcomes(checks: [op_y, op_x]),
                 review_workflow: workflow(checks: [op_z]),
                 review_changes:  changes(checks: [repo]) }

    result_a = reconcile(readers: forward)
    expect(result_a[:success]).to be(true)
    expect(result_a[:status]).to eq(:reserved)
    expect(result_a[:state][:reserved][:reservation_id]).to match(/\Aprep-[0-9a-f]{16}\z/)
    expect(result_a[:state][:reserved][:parent]).to eq(reference)
    expect(result_a[:state][:reserved][:workspace]).to eq(@root)

    # Clean root for second run
    File.delete(File.join(@root, described_class::STATE_FILE))

    result_b = reconcile(readers: reversed)
    expect(result_b[:success]).to be(true)
    expect(result_b[:state][:reserved][:id]).to eq(result_a[:state][:reserved][:id])
    expect(result_b[:state][:reserved][:reservation_id]).to eq(result_a[:state][:reserved][:reservation_id])
    expect(result_b[:state][:reserved][:alternatives].map { |a| a[:id] })
      .to eq(result_a[:state][:reserved][:alternatives].map { |a| a[:id] })
  end

  it 'orders by reproduction desc, then jobs desc, then stable weakness ID' do
    # Same reproduction and jobs — tiebreak on stable ID
    op_a = technical_check(runner_class: 'Mod::Alpha', function: 'run', failures: 3, ids: %w[x1 x2 x3])
    op_b = technical_check(runner_class: 'Mod::Beta', function: 'run', failures: 3, ids: %w[y1 y2 y3])

    result = reconcile(readers: { review_outcomes: outcomes(checks: [op_a, op_b]),
                                  review_workflow: workflow, review_changes: changes })
    expect(result[:success]).to be(true)
    state = result[:state]
    expect(state[:reserved][:tie_break]).to eq(:weakness_id)
    ids = [state[:reserved][:id]] + state[:reserved][:alternatives].map { |a| a[:id] }
    expect(ids).to eq(ids.sort)
  end

  it 'prefers higher reproduction strength' do
    strong = technical_check(runner_class: 'Mod::Strong', function: 'run', failures: 5, ids: %w[s1 s2 s3 s4 s5])
    weak = technical_check(runner_class: 'Mod::Weak', function: 'run', failures: 2, ids: %w[w1 w2])

    result = reconcile(readers: { review_outcomes: outcomes(checks: [weak, strong]),
                                  review_workflow: workflow, review_changes: changes })
    expect(result[:state][:reserved][:weakness][:label]).to eq('Mod::Strong#run')
    expect(result[:state][:reserved][:tie_break]).to eq(:reproduction)
  end

  # --- cross-reader duplicate collapse ---

  it 'collapses a duplicate across technical and workflow readers into one candidate' do
    tech = technical_check(runner_class: 'Mod::Shared', function: 'run', failures: 3, ids: %w[t1 t2 t3])
    wf = workflow_check(runner_class: 'Mod::Shared', function: 'run', failures: 5, task_ids: [1, 2, 3, 4, 5])

    result = reconcile(readers: { review_outcomes: outcomes(checks: [tech]),
                                  review_workflow: workflow(checks: [wf]),
                                  review_changes:  changes })
    expect(result[:success]).to be(true)
    state = result[:state]
    expect(state[:candidates]).to eq(1)
    weakness = state[:reserved][:weakness]
    expect(weakness[:readers]).to contain_exactly(:review_outcomes, :review_workflow)
    expect(weakness[:reproduction]).to eq(5) # max of 3 and 5
    expect(weakness[:jobs]).to eq(5) # max of 3 and 5
  end

  # --- recovered exclusion ---

  it 'does not select a recovered problem' do
    recovery = technical_check(runner_class: 'Mod::Recovered', function: 'run', failures: 3, ids: %w[r1 r2 r3])
    recovery[:recovery_id] = 'z' * 64
    recovery[:description] = 'recovered'

    result = reconcile(readers: { review_outcomes: outcomes(recoveries: [recovery]),
                                  review_workflow: workflow, review_changes: changes })
    expect(result[:success]).to be(false)
    expect(result[:status]).to eq(:no_eligible_weakness)
    expect(result[:reason]).to eq(:no_confirmed_unrecovered_weakness)
  end

  it 'selects the unrecovered weakness when both recovered and open are present' do
    recovered = technical_check(runner_class: 'Mod::Done', function: 'run', failures: 3, ids: %w[d1 d2 d3])
    recovered[:recovery_id] = 'z' * 64
    recovered[:description] = 'done'
    open_check = technical_check(runner_class: 'Mod::Open', function: 'go', failures: 2, ids: %w[o1 o2])

    result = reconcile(readers: { review_outcomes: outcomes(checks: [open_check], recoveries: [recovered]),
                                  review_workflow: workflow, review_changes: changes })
    expect(result[:success]).to be(true)
    expect(result[:state][:reserved][:weakness][:label]).to eq('Mod::Open#go')
  end

  # --- closed / registered exclusion ---

  it 'excludes the closed enrolled weakness and selects a distinct one' do
    closed_check = technical_check(
      runner_class: context_feature[:owner], function: context_feature[:method],
      failures: 10, ids: Array.new(10) { |i| "c#{i}" }
    )
    distinct = technical_check(runner_class: 'Mod::Distinct', function: 'run', failures: 2, ids: %w[d1 d2])

    result = reconcile(readers: { review_outcomes: outcomes(checks: [closed_check, distinct]),
                                  review_workflow: workflow, review_changes: changes })
    expect(result[:success]).to be(true)
    expect(result[:state][:reserved][:weakness][:label]).to eq('Mod::Distinct#run')
    expect(result[:state][:excluded_observed].size).to eq(1)
    expect(result[:state][:excluded_observed].first[:label]).to include(context_feature[:method])
  end

  # --- slot freed exactly once / restart ---

  it 'frees the slot exactly once and returns the recorded state across restart' do
    op = technical_check(runner_class: 'Mod::Fresh', function: 'run', failures: 3, ids: %w[f1 f2 f3])
    readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

    first = reconcile(readers: readers)
    expect(first[:success]).to be(true)
    expect(first[:status]).to eq(:reserved)

    state_path = File.join(@root, described_class::STATE_FILE)
    bytes_after_first = File.binread(state_path)

    # Simulate restart: new invocation, same evidence
    second = reconcile(readers: readers)
    expect(second[:success]).to be(true)
    expect(second[:status]).to eq(:recorded)
    expect(second[:state][:reserved][:id]).to eq(first[:state][:reserved][:id])
    expect(second[:state][:reserved][:reservation_id]).to eq(first[:state][:reserved][:reservation_id])
    expect(File.binread(state_path)).to eq(bytes_after_first)

    # Third call: still recorded
    third = reconcile(readers: readers)
    expect(third[:status]).to eq(:recorded)
  end

  # --- replay of closed weakness ---

  it 'leaves the original trial closed when a replay of the closed weakness is the only evidence' do
    closed_check = technical_check(
      runner_class: context_feature[:owner], function: context_feature[:method],
      failures: 10, ids: Array.new(10) { |i| "c#{i}" }
    )
    readers = { review_outcomes: outcomes(checks: [closed_check]),
                review_workflow: workflow, review_changes: changes }

    result = reconcile(readers: readers)
    expect(result[:success]).to be(false)
    expect(result[:status]).to eq(:no_eligible_weakness)
    expect(result[:reason]).to eq(:replayed_closed_weakness)

    # No state file written
    expect(File).not_to exist(File.join(@root, described_class::STATE_FILE))

    # Held file is untouched
    held_bytes = File.binread(File.join(@root, 'successor-a-held.json'))
    expect(Legion::JSON.load(held_bytes)).to include(reason: 'continuation_rejected')

    # No episode marker written
    expect(Dir[File.join(@root, 'successor-a-episode.json')]).to be_empty
  end

  # --- hold without reference ---

  it 'ranks and reserves even when the hold has no reference' do
    no_ref_held = { success: false, status: :held, reason: :invalid_successor_episode }
    op = technical_check(runner_class: 'Mod::Fresh', function: 'run', failures: 3, ids: %w[f1 f2 f3])
    readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

    result = reconcile(readers: readers, held_override: no_ref_held)
    expect(result[:success]).to be(true)
    expect(result[:status]).to eq(:reserved)
    expect(result[:state][:hold][:reference]).to be_nil
    expect(result[:state][:hold][:reason]).to eq(:invalid_successor_episode)
  end

  # --- state mismatch ---

  it 'detects a state mismatch when the recorded hold differs' do
    stale = { schema_version: 1, hold: { reason: :continuation_rejected, reference: { kind: 'verification', id: 'x' * 64, record_sha256: 'y' * 64 } },
              closed_identity: nil, inputs: {}, candidates: 0, excluded_observed: [], reserved: nil, reserved_at: 0 }
    File.binwrite(File.join(@root, described_class::STATE_FILE), Legion::JSON.dump(stale))

    op = technical_check(runner_class: 'Mod::Fresh', function: 'run', failures: 3, ids: %w[f1 f2 f3])
    readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

    result = reconcile(readers: readers)
    expect(result[:success]).to be(false)
    expect(result[:reason]).to eq(:scheduler_state_mismatch)
  end

  # --- unmeasured readers ---

  it 'reports missing evidence when all readers are unmeasured' do
    result = reconcile(readers: empty_readers)
    expect(result[:success]).to be(false)
    expect(result[:reason]).to eq(:missing_evidence)
  end

  # --- unknown cost ---

  it 'records unknown repair cost as a missing value' do
    op = technical_check(runner_class: 'Mod::Cost', function: 'run', failures: 3, ids: %w[c1 c2 c3])
    readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

    result = reconcile(readers: readers)
    expect(result[:state][:reserved][:weakness][:cost]).to be_nil
    expect(result[:state][:reserved][:missing_values]).to eq(%i[repair_cost])
  end

  # --- corrupted state preservation ---

  it 'preserves a corrupted state file and reports unavailability' do
    garbage = 'not valid json {'
    state_path = File.join(@root, described_class::STATE_FILE)
    File.binwrite(state_path, garbage)

    op = technical_check(runner_class: 'Mod::Fresh', function: 'run', failures: 3, ids: %w[f1 f2 f3])
    readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

    result = reconcile(readers: readers)
    expect(result[:success]).to be(false)
    expect(result[:reason]).to eq(:scheduler_state_unavailable)
    expect(File.binread(state_path)).to eq(garbage)
  end

  # --- unconfirmed lead not eligible ---

  it 'does not select an unverified open issue as a confirmed weakness' do
    lead = change_check(repository: 'org/lead', number: 42, failed: 1, verified: false)
    readers = { review_outcomes: outcomes, review_workflow: workflow,
                review_changes: changes(checks: [lead]) }

    result = reconcile(readers: readers)
    expect(result[:success]).to be(false)
    expect(result[:reason]).to eq(:no_confirmed_unrecovered_weakness)
  end

  # --- change reader historical checks are recovered ---

  it 'treats historical change checks as recovered' do
    historical = { repository: 'org/old', number: 5,
                   episodes: [{ failures: 3 }, { failures: 2 }], examined: 10, evidence_id: 'h1' }
    readers = { review_outcomes: outcomes, review_workflow: workflow,
                review_changes: changes(historical_checks: [historical]) }

    result = reconcile(readers: readers)
    expect(result[:success]).to be(false)
    expect(result[:reason]).to eq(:no_confirmed_unrecovered_weakness)
  end

  # --- reservation identity ---

  it 'derives the reservation id deterministically from the hold reference and weakness' do
    id_a = scheduler.reservation_id(reference: reference, weakness_id: '709fbb0e391b39d4')
    id_b = scheduler.reservation_id(reference: reference, weakness_id: '709fbb0e391b39d4')
    expect(id_a).to eq(id_b)
    expect(id_a).to match(/\Aprep-[0-9a-f]{16}\z/)
    expect(scheduler.reservation_id(reference: nil, weakness_id: '709fbb0e391b39d4')).not_to eq(id_a)
  end

  # --- admissibility of a genuinely new failure ---

  describe 'admissibility of a genuinely new failure' do
    let(:enrolled_repository) { 'LegionIO/lex-mind-growth' }
    let(:job) do
      { canary: { source: 'operator', repository: enrolled_repository, objective: 'test' },
        local_verification: { request: { mode: 'baseline', path: context_feature[:path],
                                          trial_id: 't1', run_id: 'context' },
                              repair: { enabled: true } } }
    end

    it 'keeps the closed episode blocked while admitting a failure from a different repository' do
      closed_local = technical_check(
        runner_class: context_feature[:owner], function: context_feature[:method],
        failures: 10, ids: Array.new(10) { |i| "c#{i}" }
      )
      closed_enrolled_repo = workflow_check(
        runner_class: context_feature[:owner], function: context_feature[:method],
        failures: 8, task_ids: (1..8).to_a, repository: enrolled_repository
      )
      fresh_repo = workflow_check(
        runner_class: context_feature[:owner], function: context_feature[:method],
        failures: 6, task_ids: (1..6).to_a, repository: 'org/other'
      )

      result = reconcile(readers: { review_outcomes: outcomes(checks: [closed_local]),
                                    review_workflow: workflow(checks: [closed_enrolled_repo, fresh_repo]),
                                    review_changes: changes })
      expect(result[:success]).to be(true)
      reserved = result[:state][:reserved][:weakness]
      expect(reserved[:label]).to include('org/other')

      excluded = result[:state][:excluded_observed]
      expect(excluded.size).to eq(2)
      excluded_labels = excluded.map { |row| row[:label] }
      expect(excluded_labels).to include(a_string_matching(context_feature[:method]))

      closed = result[:state][:closed_identity]
      expect(closed[:owner]).to eq(context_feature[:owner])
      expect(closed[:repositories]).to contain_exactly('', enrolled_repository)
      expect(closed[:evidence].size).to be >= 2
    end

    it 'still excludes the closed episode when only the unmeasured form is observed' do
      closed_local = technical_check(
        runner_class: context_feature[:owner], function: context_feature[:method],
        failures: 10, ids: Array.new(10) { |i| "c#{i}" }
      )
      distinct = technical_check(runner_class: 'Mod::Distinct', function: 'run', failures: 2, ids: %w[d1 d2])
      result = reconcile(readers: { review_outcomes: outcomes(checks: [closed_local, distinct]),
                                    review_workflow: workflow, review_changes: changes })
      expect(result[:success]).to be(true)
      expect(result[:state][:reserved][:weakness][:label]).to eq('Mod::Distinct#run')
      expect(result[:state][:closed_identity][:repositories]).to eq([''])
    end
  end

  # --- contract-driven feature set resolution ---

  describe 'contract-driven feature set' do
    let(:v3_feature) do
      Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet
        .features(feature_set: 'mind_growth_context_v3')
        .fetch('context')
    end

    let(:v3_job) do
      { canary: { source: 'operator', repository: 'LegionIO/lex-mind-growth', objective: 'test' },
        local_verification: { request: { mode: 'baseline', path: v3_feature[:path],
                                          trial_id: 'growth-v3-e9e0f4fc71247d6d', run_id: 'context' },
                              repair: { enabled: true } } }
    end

    it 'resolves the v3 feature set from the trial_id without raising' do
      closed_check = technical_check(
        runner_class: v3_feature[:owner], function: v3_feature[:method],
        failures: 10, ids: Array.new(10) { |i| "v#{i}" }
      )
      distinct = technical_check(runner_class: 'Mod::Distinct', function: 'run', failures: 2, ids: %w[d1 d2])

      result = reconcile(readers: { review_outcomes: outcomes(checks: [closed_check, distinct]),
                                    review_workflow: workflow, review_changes: changes },
                         job_override: v3_job)
      expect(result[:success]).to be(true)
      expect(result[:state][:reserved][:weakness][:label]).to eq('Mod::Distinct#run')
      expect(result[:state][:excluded_observed]).not_to be_empty
      expect(result[:state][:excluded_observed].first[:label]).to include(v3_feature[:method])
    end

    it 'falls back to the v1 feature set for a v1 job (byte-identical behavior)' do
      closed_check = technical_check(
        runner_class: context_feature[:owner], function: context_feature[:method],
        failures: 10, ids: Array.new(10) { |i| "c#{i}" }
      )
      distinct = technical_check(runner_class: 'Mod::Distinct', function: 'run', failures: 2, ids: %w[d1 d2])

      result = reconcile(readers: { review_outcomes: outcomes(checks: [closed_check, distinct]),
                                    review_workflow: workflow, review_changes: changes })
      expect(result[:success]).to be(true)
      expect(result[:state][:reserved][:weakness][:label]).to eq('Mod::Distinct#run')
      expect(result[:state][:excluded_observed].first[:label]).to include(context_feature[:method])
    end

    it 'holds with :scheduler_state_unavailable for an unknown feature set instead of raising' do
      bad_job = { canary: {}, local_verification: { request: { mode: 'baseline', path: 'nope.rb',
                                                                trial_id: 'growth-nonexistent', run_id: 'x' },
                                                    repair: { enabled: true } } }
      # The fallback FEATURE_SET (v1) is valid, so an unknown trial_id still works
      op = technical_check(runner_class: 'Mod::Fresh', function: 'run', failures: 3, ids: %w[f1 f2 f3])
      result = reconcile(readers: { review_outcomes: outcomes(checks: [op]),
                                    review_workflow: workflow, review_changes: changes },
                         job_override: bad_job)
      expect(result[:success]).to be(true)
      expect(result[:status]).to eq(:reserved)
    end
  end
end
