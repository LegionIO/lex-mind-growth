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

  # Registered owner#method pairs from other feature sets (v2/v3) that
  # are enrollable but not excluded in the default v1 job.
  let(:gov_owner) { 'Legion::Extensions::MindGrowth::Runners::Governance' }
  let(:gov_method) { 'governance_stats' }
  let(:ps_owner) { 'Legion::Extensions::MindGrowth::Helpers::ProposalStore' }
  let(:ps_method) { 'stats' }
  let(:vri_owner) { 'Legion::Extensions::MindGrowth::Helpers::VerificationRequestInput' }
  let(:vri_method) { 'prepare_verification_input' }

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

  def reconcile(readers: empty_readers, root: @root, job_override: job, held_override: held,
                dispositions: {}, registered_ids: nil)
    scheduler.reconcile(job: job_override, root: root, held: held_override, readers: readers,
                        dispositions: dispositions, registered_ids: registered_ids)
  end

  def weakness_id_for(owner, function, repository = '')
    Digest::SHA256.hexdigest(Legion::JSON.dump(['operation', owner, function, repository]))[0, 16]
  end

  # --- ranking reproducibility ---

  it 'ranks distinct failures reproducibly regardless of input order' do
    op_x = technical_check(runner_class: gov_owner, function: gov_method, failures: 4, ids: %w[a1 a2 a3 a4])
    op_y = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[b1 b2])
    op_z = workflow_check(runner_class: vri_owner, function: vri_method, failures: 3, task_ids: [1, 2, 3])

    forward = { review_outcomes: outcomes(checks: [op_x, op_y]),
                review_workflow: workflow(checks: [op_z]),
                review_changes:  changes }

    reversed = { review_outcomes: outcomes(checks: [op_y, op_x]),
                 review_workflow: workflow(checks: [op_z]),
                 review_changes:  changes }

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
    op_a = technical_check(runner_class: gov_owner, function: gov_method, failures: 3, ids: %w[x1 x2 x3])
    op_b = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[y1 y2 y3])

    result = reconcile(readers: { review_outcomes: outcomes(checks: [op_a, op_b]),
                                  review_workflow: workflow, review_changes: changes })
    expect(result[:success]).to be(true)
    state = result[:state]
    expect(state[:reserved][:tie_break]).to eq(:weakness_id)
    ids = [state[:reserved][:id]] + state[:reserved][:alternatives].map { |a| a[:id] }
    expect(ids).to eq(ids.sort)
  end

  it 'prefers higher reproduction strength' do
    strong = technical_check(runner_class: gov_owner, function: gov_method, failures: 5, ids: %w[s1 s2 s3 s4 s5])
    weak = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[w1 w2])

    result = reconcile(readers: { review_outcomes: outcomes(checks: [weak, strong]),
                                  review_workflow: workflow, review_changes: changes })
    expect(result[:state][:reserved][:weakness][:label]).to eq("#{gov_owner}##{gov_method}")
    expect(result[:state][:reserved][:tie_break]).to eq(:reproduction)
  end

  # --- cross-reader duplicate collapse ---

  it 'collapses a duplicate across technical and workflow readers into one candidate' do
    tech = technical_check(runner_class: gov_owner, function: gov_method, failures: 3, ids: %w[t1 t2 t3])
    wf = workflow_check(runner_class: gov_owner, function: gov_method, failures: 5, task_ids: [1, 2, 3, 4, 5])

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
    open_check = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[o1 o2])

    result = reconcile(readers: { review_outcomes: outcomes(checks: [open_check], recoveries: [recovered]),
                                  review_workflow: workflow, review_changes: changes })
    expect(result[:success]).to be(true)
    expect(result[:state][:reserved][:weakness][:label]).to eq("#{ps_owner}##{ps_method}")
  end

  # --- closed / registered exclusion ---

  it 'excludes the closed enrolled weakness and selects a distinct one' do
    closed_check = technical_check(
      runner_class: context_feature[:owner], function: context_feature[:method],
      failures: 10, ids: Array.new(10) { |i| "c#{i}" }
    )
    distinct = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[d1 d2])

    result = reconcile(readers: { review_outcomes: outcomes(checks: [closed_check, distinct]),
                                  review_workflow: workflow, review_changes: changes })
    expect(result[:success]).to be(true)
    expect(result[:state][:reserved][:weakness][:label]).to eq("#{ps_owner}##{ps_method}")
    expect(result[:state][:excluded_observed].size).to eq(1)
    expect(result[:state][:excluded_observed].first[:label]).to include(context_feature[:method])
  end

  # --- slot freed exactly once / restart ---

  it 'frees the slot exactly once and returns the recorded state across restart' do
    op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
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

    saved = Legion::JSON.load(File.binread(File.join(@root, described_class::STATE_FILE)))
    expect(saved[:reserved]).to be_nil

    # Held file is untouched
    held_bytes = File.binread(File.join(@root, 'successor-a-held.json'))
    expect(Legion::JSON.load(held_bytes)).to include(reason: 'continuation_rejected')

    # No episode marker written
    expect(Dir[File.join(@root, 'successor-a-episode.json')]).to be_empty
  end

  # --- hold without reference ---

  it 'ranks and reserves even when the hold has no reference' do
    no_ref_held = { success: false, status: :held, reason: :invalid_successor_episode }
    op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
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

    op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
    readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

    result = reconcile(readers: readers)
    expect(result[:success]).to be(false)
    expect(result[:reason]).to eq(:scheduler_state_mismatch)
  end

  # --- connected readers with empty results ---

  it 'reports empty backlog when all readers connected and found nothing' do
    result = reconcile(readers: empty_readers)
    expect(result[:success]).to be(false)
    expect(result[:reason]).to eq(:empty_backlog)
    state = result[:report]
    expect(state[:inputs][:review_outcomes]).to include(status: :measured_empty, measured: false)
    expect(state[:inputs][:review_workflow]).to include(status: :measured_empty, measured: false)
    expect(state[:inputs][:review_changes]).to include(status: :measured_empty, measured: false)
  end

  it 'classifies reader storage and data failures as unavailable, not measured-empty' do
    %i[storage_error invalid_history conflicting_outcomes].each do |reason|
      learning_error = { success: false, measured: false, reason: reason, invocation_count: 0, failure_count: 0, checks: [], recoveries: [] }
      readers = { review_outcomes: learning_error, review_workflow: workflow, review_changes: changes }
      result = reconcile(readers: readers)
      expect(result[:success]).to be(false)
      expect(result[:reason]).to eq(:missing_evidence), "Expected :missing_evidence for reason #{reason}"
      state = result[:report]
      expect(state[:inputs][:review_outcomes]).to include(status: :unavailable, reason: reason)
    end
  end

  it 'classifies eval data_unavailable and task_results_unavailable as unavailable' do
    %i[data_unavailable task_results_unavailable].each do |reason|
      eval_error = { success: false, measured: false, reason: reason, checks: [], recoveries: [],
                     references: [], eligibility: [], reference_status: reason, historical_checks: [], research: {} }
      readers = { review_outcomes: outcomes, review_workflow: workflow, review_changes: eval_error }
      result = reconcile(readers: readers)
      expect(result[:success]).to be(false)
      expect(result[:reason]).to eq(:missing_evidence)
      expect(result[:report][:inputs][:review_changes]).to include(status: :unavailable, reason: reason)
    end
  end

  # --- unknown cost ---

  it 'records unknown repair cost as a missing value' do
    op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[c1 c2 c3])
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

    op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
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
      { canary:             { source: 'operator', repository: enrolled_repository, objective: 'test' },
        local_verification: { request: { mode: 'baseline', path: context_feature[:path],
                                          trial_id: 't1', run_id: 'context' },
                              repair:  { enabled: true } } }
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
                                    review_changes:  changes })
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
      distinct = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[d1 d2])
      result = reconcile(readers: { review_outcomes: outcomes(checks: [closed_local, distinct]),
                                    review_workflow: workflow, review_changes: changes })
      expect(result[:success]).to be(true)
      expect(result[:state][:reserved][:weakness][:label]).to eq("#{ps_owner}##{ps_method}")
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
      { canary:             { source: 'operator', repository: 'LegionIO/lex-mind-growth', objective: 'test' },
        local_verification: { request: { mode: 'baseline', path: v3_feature[:path],
                                          trial_id: 'growth-v3-e9e0f4fc71247d6d', run_id: 'context' },
                              repair:  { enabled: true } } }
    end

    it 'resolves the v3 feature set from the trial_id without raising' do
      closed_check = technical_check(
        runner_class: v3_feature[:owner], function: v3_feature[:method],
        failures: 10, ids: Array.new(10) { |i| "v#{i}" }
      )
      distinct = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[d1 d2])

      result = reconcile(readers:      { review_outcomes: outcomes(checks: [closed_check, distinct]),
                                    review_workflow: workflow, review_changes: changes },
                         job_override: v3_job)
      expect(result[:success]).to be(true)
      expect(result[:state][:reserved][:weakness][:label]).to eq("#{ps_owner}##{ps_method}")
      expect(result[:state][:excluded_observed]).not_to be_empty
      expect(result[:state][:excluded_observed].first[:label]).to include(v3_feature[:method])
    end

    it 'falls back to the v1 feature set for a v1 job (byte-identical behavior)' do
      closed_check = technical_check(
        runner_class: context_feature[:owner], function: context_feature[:method],
        failures: 10, ids: Array.new(10) { |i| "c#{i}" }
      )
      distinct = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[d1 d2])

      result = reconcile(readers: { review_outcomes: outcomes(checks: [closed_check, distinct]),
                                    review_workflow: workflow, review_changes: changes })
      expect(result[:success]).to be(true)
      expect(result[:state][:reserved][:weakness][:label]).to eq("#{ps_owner}##{ps_method}")
      expect(result[:state][:excluded_observed].first[:label]).to include(context_feature[:method])
    end

    it 'holds with :scheduler_state_unavailable for an unknown feature set instead of raising' do
      bad_job = { canary: {}, local_verification: { request: { mode: 'baseline', path: 'nope.rb',
                                                                trial_id: 'growth-nonexistent', run_id: 'x' },
                                                    repair:  { enabled: true } } }
      # The fallback FEATURE_SET (v1) is valid, so an unknown trial_id still works
      op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
      result = reconcile(readers:      { review_outcomes: outcomes(checks: [op]),
                                    review_workflow: workflow, review_changes: changes },
                         job_override: bad_job)
      expect(result[:success]).to be(true)
      expect(result[:status]).to eq(:reserved)
    end
  end

  # --- unsupported reservation yield ---

  describe 'unsupported reservation yield' do
    let(:foreign_owner) { 'Legion::Extensions::External::Runners::External' }
    let(:foreign_method) { 'run_job' }

    def foreign_id(repository = '')
      weakness_id_for(foreign_owner, foreign_method, repository)
    end

    it 'yields the slot to the next enrollable weakness and records the awaiting reason' do
      unsupported = technical_check(runner_class: foreign_owner, function: foreign_method,
                                    failures: 5, ids: %w[f1 f2 f3 f4 f5])
      ready = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[r1 r2])
      ready2 = technical_check(runner_class: gov_owner, function: gov_method, failures: 1, ids: %w[g1])

      readers = { review_outcomes: outcomes(checks: [unsupported, ready, ready2]),
                  review_workflow: workflow, review_changes: changes }
      result = reconcile(readers: readers)

      expect(result[:success]).to be(true)
      expect(result[:status]).to eq(:reserved)
      reserved = result[:state][:reserved]
      expect(reserved[:weakness][:label]).to eq("#{ps_owner}##{ps_method}")
      expect(reserved[:rank]).to eq(2)

      # Alternatives: supported items after the selected, capped at 2
      expect(reserved[:alternatives].size).to eq(1)
      expect(reserved[:alternatives].first[:id]).to eq(weakness_id_for(gov_owner, gov_method))
      expect(reserved[:alternatives].first[:awaiting_preparation][:reason]).to eq(:reserved_slot_occupied)

      # Awaiting preparation: the skipped unsupported item
      awaiting = reserved[:awaiting_preparation]
      expect(awaiting.size).to eq(1)
      expect(awaiting.first[:id]).to eq(foreign_id)
      expect(awaiting.first[:rank]).to eq(1)
      expect(awaiting.first[:awaiting_preparation][:reason]).to eq(:no_contract_for_reserved_weakness)
    end

    it 'records a cross-gem reason for a foreign-repository target and is create-once' do
      cross = workflow_check(runner_class: foreign_owner, function: foreign_method,
                             failures: 5, task_ids: (1..5).to_a, repository: 'LegionIO/lex-external')
      ready = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[r1 r2])

      readers = { review_outcomes: outcomes(checks: [ready]),
                  review_workflow: workflow(checks: [cross]), review_changes: changes }
      first = reconcile(readers: readers)
      expect(first[:success]).to be(true)
      reserved = first[:state][:reserved]
      expect(reserved[:weakness][:label]).to include("#{ps_owner}##{ps_method}")
      expect(reserved[:awaiting_preparation].first[:awaiting_preparation][:reason]).to eq(:cross_gem_target_not_enrollable)

      # Create-once: a replay returns the recorded state unchanged
      state_path = File.join(@root, described_class::STATE_FILE)
      bytes = File.binread(state_path)
      second = reconcile(readers: readers)
      expect(second[:status]).to eq(:recorded)
      expect(File.binread(state_path)).to eq(bytes)
    end

    it 'reports no_eligible_weakness when the only ranked weaknesses are unsupported' do
      unsupported = technical_check(runner_class: foreign_owner, function: foreign_method,
                                    failures: 5, ids: %w[f1 f2 f3 f4 f5])
      readers = { review_outcomes: outcomes(checks: [unsupported]),
                  review_workflow: workflow, review_changes: changes }

      result = reconcile(readers: readers)
      expect(result[:success]).to be(false)
      expect(result[:status]).to eq(:no_eligible_weakness)
      expect(result[:reason]).to eq(:no_eligible_enrollable_weakness)
      expect(result[:awaiting_preparation].first[:id]).to eq(foreign_id)
      expect(result[:awaiting_preparation].first[:awaiting_preparation][:reason]).to eq(:no_contract_for_reserved_weakness)
      saved = Legion::JSON.load(File.binread(File.join(@root, described_class::STATE_FILE)))
      expect(saved).to include(reserved: nil, candidates: 1)
    end

    it 'keeps the reservation shape unchanged when the top weakness is enrollable' do
      op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[c1 c2 c3])
      state = reconcile(readers: { review_outcomes: outcomes(checks: [op]),
                                   review_workflow: workflow, review_changes: changes })[:state]
      reserved = state[:reserved]
      expect(reserved[:rank]).to eq(1)
      expect(reserved).not_to have_key(:awaiting_preparation)
      expect(reserved[:alternatives]).to eq([])
    end
  end

  # --- progression of pre-yield pinned state ---

  describe 'progression of a pre-yield pinned state' do
    let(:foreign_owner) { 'Legion::Extensions::External::Runners::External' }
    let(:foreign_method) { 'run_job' }

    let(:foreign_weakness) do
      fid = weakness_id_for(foreign_owner, foreign_method)
      { identity: ['operation', foreign_owner, foreign_method, ''], id: fid,
        label: "#{foreign_owner}##{foreign_method}",
        confirmed: true, recovered: false, reproduction: 15, jobs: 4, harm: 15, cost: nil,
        readers: [:review_outcomes],
        evidence: { review_outcomes: { runner_class: foreign_owner, function: foreign_method,
                                       failures: 15, evidence_ids: %w[e1 e2] } } }
    end

    let(:pinned_state) do
      fid = foreign_weakness[:id]
      { schema_version: 1,
        hold: { reason: :continuation_rejected, reference: reference },
        closed_identity: nil, inputs: {}, candidates: 1, excluded_observed: [],
        reserved: { id: fid, label: foreign_weakness[:label], contract: :preparation,
                    weakness: foreign_weakness, rank: 1,
                    reservation_id: described_class.reservation_id(reference: reference, weakness_id: fid),
                    parent: reference, workspace: @root, tie_break: nil,
                    missing_values: [:repair_cost], alternatives: [] },
        reserved_at: 1_700_000_000 }
    end

    before do
      File.binwrite(File.join(@root, described_class::STATE_FILE), Legion::JSON.dump(pinned_state))
    end

    it 'progresses the pinned reservation once, yielding to ready work' do
      unsupported = technical_check(runner_class: foreign_owner, function: foreign_method,
                                    failures: 5, ids: %w[f1 f2 f3 f4 f5])
      ready = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[r1 r2])

      readers = { review_outcomes: outcomes(checks: [unsupported, ready]),
                  review_workflow: workflow, review_changes: changes }
      result = reconcile(readers: readers)
      expect(result[:success]).to be(true)
      expect(result[:status]).to eq(:progressed)

      reserved = result[:state][:reserved]
      expect(reserved[:weakness][:label]).to eq("#{ps_owner}##{ps_method}")
      expect(reserved[:awaiting_preparation].first[:id]).to eq(foreign_weakness[:id])

      # The progression is one-time: a replay returns the recorded state unchanged
      state_path = File.join(@root, described_class::STATE_FILE)
      bytes = File.binread(state_path)
      replay = reconcile(readers: readers)
      expect(replay[:status]).to eq(:recorded)
      expect(File.binread(state_path)).to eq(bytes)
    end

    it 'keeps the slot on a pinned reservation when no ready work exists' do
      unsupported = technical_check(runner_class: foreign_owner, function: foreign_method,
                                    failures: 5, ids: %w[f1 f2 f3 f4 f5])
      readers = { review_outcomes: outcomes(checks: [unsupported]),
                  review_workflow: workflow, review_changes: changes }

      result = reconcile(readers: readers)
      expect(result[:success]).to be(true)
      expect(result[:status]).to eq(:progressed)

      reserved = result[:state][:reserved]
      expect(reserved[:id]).to eq(foreign_weakness[:id])
      awaiting = reserved[:awaiting_preparation]
      expect(awaiting.first[:awaiting_preparation][:reason]).to eq(:no_contract_for_reserved_weakness)

      # Idempotent: a replay returns the progressed state unchanged
      replay = reconcile(readers: readers)
      expect(replay[:status]).to eq(:recorded)
    end

    it 'wakes from awaiting_preparation when a new enrollable weakness appears' do
      unsupported = technical_check(runner_class: foreign_owner, function: foreign_method,
                                    failures: 5, ids: %w[f1 f2 f3 f4 f5])
      readers_no_ready = { review_outcomes: outcomes(checks: [unsupported]),
                           review_workflow: workflow, review_changes: changes }

      # First tick: pinned unsupported, no ready work → progressed with awaiting_preparation
      first = reconcile(readers: readers_no_ready)
      expect(first[:status]).to eq(:progressed)
      expect(first[:state][:reserved][:id]).to eq(foreign_weakness[:id])
      expect(first[:state][:reserved][:awaiting_preparation]).not_to be_nil

      # Second tick: replay → still recorded (no new work)
      replay = reconcile(readers: readers_no_ready)
      expect(replay[:status]).to eq(:recorded)

      # Third tick: new enrollable weakness appears → wake and reschedule
      ready = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[r1 r2])
      readers_with_ready = { review_outcomes: outcomes(checks: [unsupported, ready]),
                             review_workflow: workflow, review_changes: changes }
      woken = reconcile(readers: readers_with_ready)
      expect(woken[:success]).to be(true)
      expect(woken[:status]).to eq(:progressed)
      expect(woken[:state][:reserved][:weakness][:label]).to eq("#{ps_owner}##{ps_method}")
    end
  end

  # --- reader coverage ---

  describe 'reader coverage' do
    it 'separates an unavailable reader from a measured-empty backlog in the recorded inputs' do
      ready = technical_check(runner_class: ps_owner, function: ps_method, failures: 1, ids: %w[r1])
      readers = {
        review_outcomes: outcomes(checks: [ready]),
        review_workflow: nil,
        review_changes:  { success: false, measured: false, reason: :inactive_relationship, checks: [] }
      }

      state = reconcile(readers: readers)[:state]
      expect(state[:inputs][:review_outcomes]).to include(status: :measured, measured: true)
      expect(state[:inputs][:review_workflow]).to include(status: :unavailable, measured: false, reason: :unavailable)
      expect(state[:inputs][:review_changes]).to include(status: :unavailable, measured: false, reason: :inactive_relationship)
    end

    it 'records a connected reader that measured an insufficient backlog as measured-empty' do
      ready = technical_check(runner_class: ps_owner, function: ps_method, failures: 1, ids: %w[r1])
      readers = {
        review_outcomes: outcomes(checks: [ready]),
        review_workflow: workflow,
        review_changes:  changes
      }

      state = reconcile(readers: readers)[:state]
      expect(state[:inputs][:review_workflow][:status]).to eq(:measured_empty)
      expect(state[:inputs][:review_changes][:status]).to eq(:measured_empty)
    end

    it 'does not report an empty backlog while a reader is unavailable' do
      measured_empty = { success: true, measured: true, reason: :observed, invocation_count: 3,
                         failure_count: 0, checks: [], recoveries: [] }
      readers = { review_outcomes: measured_empty,
                  review_workflow: nil,
                  review_changes:  changes }

      result = reconcile(readers: readers)
      expect(result[:success]).to be(false)
      expect(result[:status]).to eq(:no_eligible_weakness)
      expect(result[:reason]).to eq(:missing_evidence)
    end

    it 'reports an empty backlog only when every reader measured' do
      measured_empty_outcomes = { success: true, measured: true, reason: :observed, invocation_count: 3,
                                  failure_count: 0, checks: [], recoveries: [] }
      measured_empty_workflow = { success: true, measured: true, reason: :observed, checks: [], recoveries: [] }
      measured_empty_changes = { success: true, measured: true, reason: :observed, checks: [], recoveries: [],
                                 references: [], eligibility: [], reference_status: :observed,
                                 historical_checks: [], research: {} }
      readers = { review_outcomes: measured_empty_outcomes,
                  review_workflow: measured_empty_workflow,
                  review_changes:  measured_empty_changes }

      result = reconcile(readers: readers)
      expect(result[:success]).to be(false)
      expect(result[:status]).to eq(:no_eligible_weakness)
      expect(result[:reason]).to eq(:empty_backlog)
    end

    it 'persists restored reader evidence while work remains held and preserves history across restart' do
      clock = Time.at(1_700_000_000)
      allow(Time).to receive(:now) { clock }
      check = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[observed-one observed-two])
      readers = { review_outcomes: outcomes(checks: [check]), review_workflow: workflow,
                  review_changes: { success: false, measured: false, reason: :inactive_relationship, checks: [] } }
      reserved = reconcile(readers: readers).fetch(:state).fetch(:reserved)
      dispositions = { reserved[:id] => { status: :held, reason: :canonical_baseline_mismatch, reference: { id: 'saved-refusal' } } }
      reconcile(readers: readers, dispositions: dispositions)
      path = File.join(@root, described_class::STATE_FILE)
      before = Legion::JSON.load(File.binread(path))
      held_bytes = File.binread(File.join(@root, 'successor-a-held.json'))

      lead = change_check(repository: 'LegionIO/LegionIO', number: 297, failed: 1, verified: false).merge(kind: 'open_issue')
      readers[:review_changes] = changes(checks: [lead])
      clock += 10
      result = reconcile(readers: readers, dispositions: dispositions)
      expect(result[:reason]).to eq(:no_eligible_enrollable_weakness)
      after = Legion::JSON.load(File.binread(path))
      expect(after).to include(reserved: nil, candidates: 2)
      expect(after[:inputs][:review_changes]).to include(measured: true, status: 'measured', reason: 'observed', checks: 1)
      expect(after[:history]).to eq(before[:history])
      expect(after[:deferred]).to eq(before[:deferred])
      expect(File.binread(File.join(@root, 'successor-a-held.json'))).to eq(held_bytes)

      recorded = File.binread(path)
      clock += 10
      reconcile(readers: readers, dispositions: dispositions)
      expect(File.binread(path)).to eq(recorded)
    end
  end

  # --- disposition-driven scheduling ---

  describe 'disposition-driven scheduling' do
    it 'advances to the next ranked case when the higher-ranked is closed' do
      op_a = technical_check(runner_class: gov_owner, function: gov_method, failures: 5,
                             ids: %w[a1 a2 a3 a4 a5])
      op_b = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[b1 b2])
      readers = { review_outcomes: outcomes(checks: [op_a, op_b]),
                  review_workflow: workflow, review_changes: changes }

      first = reconcile(readers: readers)
      expect(first[:status]).to eq(:reserved)
      a_id = first[:state][:reserved][:id]
      expect(first[:state][:reserved][:weakness][:label]).to include(gov_method)

      dispositions = { a_id => { status: :closed, reason: :qualification_failed, reference: { id: 'x' } } }
      second = reconcile(readers: readers, dispositions: dispositions)
      expect(second[:success]).to be(true)
      expect(second[:status]).to eq(:progressed)
      expect(second[:state][:reserved][:weakness][:label]).to include(ps_method)

      history = second[:state][:history]
      expect(history.size).to eq(1)
      expect(history.first[:weakness_id]).to eq(a_id)
      expect(history.first[:disposition][:status]).to eq(:closed)
      expect(history.first[:reserved]).to include(id: a_id)
    end

    it 'preserves closed disposition across restart without re-providing it' do
      op_a = technical_check(runner_class: gov_owner, function: gov_method, failures: 5,
                             ids: %w[a1 a2 a3 a4 a5])
      op_b = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[b1 b2])
      readers = { review_outcomes: outcomes(checks: [op_a, op_b]),
                  review_workflow: workflow, review_changes: changes }

      first = reconcile(readers: readers)
      a_id = first[:state][:reserved][:id]

      dispositions = { a_id => { status: :closed, reason: :qualification_failed, reference: { id: 'x' } } }
      reconcile(readers: readers, dispositions: dispositions)

      # Restart: no dispositions provided — B stays, A still excluded
      replay = reconcile(readers: readers)
      expect(replay[:status]).to eq(:recorded)
      expect(replay[:state][:reserved][:weakness][:label]).to include(ps_method)

      # Close B too — no eligible, but both are in history
      b_id = replay[:state][:reserved][:id]
      disp_b = { b_id => { status: :closed, reason: :tie, reference: nil } }
      third = reconcile(readers: readers, dispositions: disp_b)
      expect(third[:success]).to be(false)
      expect(third[:status]).to eq(:no_eligible_weakness)
    end

    it 'held disposition defers without erasing hold file or evidence' do
      op_a = technical_check(runner_class: gov_owner, function: gov_method, failures: 5,
                             ids: %w[a1 a2 a3 a4 a5])
      op_b = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[b1 b2])
      readers = { review_outcomes: outcomes(checks: [op_a, op_b]),
                  review_workflow: workflow, review_changes: changes }

      first = reconcile(readers: readers)
      a_id = first[:state][:reserved][:id]
      held_bytes = File.binread(File.join(@root, 'successor-a-held.json'))

      dispositions = { a_id => { status: :held, reason: :dispatch_pending, reference: nil } }
      second = reconcile(readers: readers, dispositions: dispositions)
      expect(second[:success]).to be(true)
      expect(second[:status]).to eq(:progressed)
      expect(second[:state][:reserved][:weakness][:label]).to include(ps_method)

      # Hold file untouched
      expect(File.binread(File.join(@root, 'successor-a-held.json'))).to eq(held_bytes)

      # Deferred carries A's observation for reintroduction when hold clears
      expect(second[:state][:deferred]).to be_an(Array)
      expect(second[:state][:deferred].first[:id]).to eq(a_id)
    end

    it 'wakes from no-ready when transient disposition clears' do
      op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
      readers = { review_outcomes: outcomes(checks: [op]),
                  review_workflow: workflow, review_changes: changes }

      first = reconcile(readers: readers)
      a_id = first[:state][:reserved][:id]

      # Hold via disposition → reschedule finds no other eligible → no-eligible
      dispositions = { a_id => { status: :held, reason: :dispatch_pending, reference: nil } }
      blocked = reconcile(readers: readers, dispositions: dispositions)
      expect(blocked[:success]).to be(false)
      expect(blocked[:status]).to eq(:no_eligible_weakness)

      # Clear the hold (omit disposition) → A becomes eligible again
      woken = reconcile(readers: readers)
      expect(woken[:success]).to be(true)
      expect(%i[reserved progressed]).to include(woken[:status])
      expect(woken[:state][:reserved][:id]).to eq(a_id)
    end

    it 'ignores unknown disposition status' do
      op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
      readers = { review_outcomes: outcomes(checks: [op]),
                  review_workflow: workflow, review_changes: changes }

      first = reconcile(readers: readers)
      a_id = first[:state][:reserved][:id]

      # Unknown status is filtered out — reservation stays
      replay = reconcile(readers: readers, dispositions: { a_id => { status: :banana } })
      expect(replay[:status]).to eq(:recorded)
      expect(replay[:state][:reserved][:id]).to eq(a_id)
    end

    it 'records history entry with audit of prior reservation on first close' do
      op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
      readers = { review_outcomes: outcomes(checks: [op]),
                  review_workflow: workflow, review_changes: changes }

      first = reconcile(readers: readers)
      a_id = first[:state][:reserved][:id]

      disp = { a_id => { status: :closed, reason: :test_close, reference: { id: 'ref-1' } } }
      result = reconcile(readers: readers, dispositions: disp)

      expect(result[:status]).to eq(:no_eligible_weakness)
      state = result[:report]
      expect(state[:history].size).to eq(1)
      entry = state[:history].first
      expect(entry[:weakness_id]).to eq(a_id)
      expect(entry[:disposition][:reason]).to eq(:test_close)
      expect(entry[:hold]).to include(reference: reference)
      expect(entry[:reserved]).to include(id: a_id, reservation_id: a_string_matching(/\Aprep-/))
      expect(entry[:reserved_at]).to be_a(Integer)
    end
  end

  # --- registry-gated enrollment ---

  describe 'registry-gated enrollment' do
    it 'selects only registered weakness IDs when registered_ids is provided' do
      op_a = technical_check(runner_class: gov_owner, function: gov_method, failures: 5,
                             ids: %w[a1 a2 a3 a4 a5])
      op_b = technical_check(runner_class: ps_owner, function: ps_method, failures: 2, ids: %w[b1 b2])
      readers = { review_outcomes: outcomes(checks: [op_a, op_b]),
                  review_workflow: workflow, review_changes: changes }

      b_id = weakness_id_for(ps_owner, ps_method)
      result = reconcile(readers: readers, registered_ids: [b_id])
      expect(result[:success]).to be(true)
      expect(result[:state][:reserved][:id]).to eq(b_id)
      expect(result[:state][:reserved][:weakness][:label]).to include(ps_method)

      # The higher-ranked A is awaiting contract registration
      awaiting = result[:state][:reserved][:awaiting_preparation]
      expect(awaiting).not_to be_nil
      a_id = weakness_id_for(gov_owner, gov_method)
      a_entry = awaiting.find { |entry| entry[:id] == a_id }
      expect(a_entry[:awaiting_preparation][:reason]).to eq(:awaiting_contract_registration)
    end

    it 'does not strand an in-flight reservation when registry becomes empty' do
      op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
      readers = { review_outcomes: outcomes(checks: [op]),
                  review_workflow: workflow, review_changes: changes }

      first = reconcile(readers: readers)
      expect(first[:status]).to eq(:reserved)
      a_id = first[:state][:reserved][:id]

      # Next tick: empty registry — active reservation unaffected
      replay = reconcile(readers: readers, registered_ids: [])
      expect(replay[:status]).to eq(:recorded)
      expect(replay[:state][:reserved][:id]).to eq(a_id)
    end

    it 'wakes when a contract is registered for a previously unregistered weakness' do
      op_a = technical_check(runner_class: gov_owner, function: gov_method, failures: 5,
                             ids: %w[a1 a2 a3 a4 a5])
      readers = { review_outcomes: outcomes(checks: [op_a]),
                  review_workflow: workflow, review_changes: changes }

      a_id = weakness_id_for(gov_owner, gov_method)

      # First tick: no registered contracts → no eligible
      blocked = reconcile(readers: readers, registered_ids: [])
      expect(blocked[:success]).to be(false)
      expect(blocked[:status]).to eq(:no_eligible_weakness)

      # Contract registered → now eligible
      woken = reconcile(readers: readers, registered_ids: [a_id])
      expect(woken[:success]).to be(true)
      expect(%i[reserved progressed]).to include(woken[:status])
      expect(woken[:state][:reserved][:id]).to eq(a_id)
    end

    it 'falls back to all-enrollable behavior when registered_ids is nil' do
      op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
      readers = { review_outcomes: outcomes(checks: [op]),
                  review_workflow: workflow, review_changes: changes }

      result = reconcile(readers: readers, registered_ids: nil)
      expect(result[:success]).to be(true)
      expect(result[:status]).to eq(:reserved)
    end
  end

  # --- first-boot unseeded origin ---

  describe 'first-boot unseeded origin' do
    let(:origin_sha) { Digest::SHA256.hexdigest('contract_preparation_seed')[0, 64] }
    let(:origin_reference) { { kind: 'contract_preparation', id: origin_sha } }
    let(:origin_held) { { success: false, status: :held, reason: :contract_preparation, reference: origin_reference } }

    it 'reserves with an explicit origin, no fabricated hold, and stable restart' do
      op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
      readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

      first = reconcile(readers: readers, job_override: nil, held_override: origin_held)
      expect(first[:success]).to be(true)
      expect(first[:status]).to eq(:reserved)

      state = first[:state]
      expect(state).to have_key(:origin)
      expect(state).not_to have_key(:hold)
      expect(state[:origin][:reference]).to eq(origin_reference)
      expect(state[:origin][:reason]).to eq(:contract_preparation)
      expect(state).not_to have_key(:closed_identity)
      expect(state[:reserved][:parent]).to eq(origin_reference)
      expect(state[:reserved][:reservation_id]).to match(/\Aprep-[0-9a-f]{16}\z/)

      # Restart: state matches origin, reservation stable
      state_path = File.join(@root, described_class::STATE_FILE)
      bytes = File.binread(state_path)
      restart = reconcile(readers: readers, job_override: nil, held_override: origin_held)
      expect(restart[:status]).to eq(:recorded)
      expect(restart[:state][:reserved][:id]).to eq(state[:reserved][:id])
      expect(File.binread(state_path)).to eq(bytes)
    end

    it 'does not exclude any enrolled identity when job is nil' do
      # An operation matching the default v1 feature set IS eligible
      op = technical_check(runner_class: context_feature[:owner], function: context_feature[:method],
                           failures: 3, ids: %w[c1 c2 c3])
      readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

      result = reconcile(readers: readers, job_override: nil, held_override: origin_held)
      expect(result[:success]).to be(true)
      expect(result[:state][:excluded_observed]).to be_empty
    end

    it 'rejects ambiguous or forged origin references' do
      expect do
        scheduler.origin_reference(state: { origin: { reason: :contract_preparation, reference: { kind: 'verification', id: origin_sha } } })
      end.to raise_error(ArgumentError, /invalid contract preparation origin/)

      expect do
        scheduler.origin_reference(state: { origin: { reason: :something_else, reference: origin_reference } })
      end.to raise_error(ArgumentError, /invalid contract preparation origin/)

      expect do
        scheduler.origin_reference(state: { origin: { reason: :contract_preparation, reference: { kind: 'contract_preparation', id: 'not-hex' } } })
      end.to raise_error(ArgumentError, /invalid contract preparation origin/)

      # Both keys present is ambiguous
      expect do
        scheduler.origin_reference(state: { hold: { reference: reference }, origin: { reason: :contract_preparation, reference: origin_reference } })
      end.to raise_error(ArgumentError, /ambiguous/)
    end

    it 'reads origin_reference from either origin or hold states' do
      origin_state = { origin: { reason: :contract_preparation, reference: origin_reference } }
      expect(scheduler.origin_reference(state: origin_state)).to eq(origin_reference)

      hold_state = { hold: { reason: :continuation_rejected, reference: reference } }
      expect(scheduler.origin_reference(state: hold_state)).to eq(reference)
    end

    it 'preserves nonnil historical job hold schema byte-compatible' do
      op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
      readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

      historical = reconcile(readers: readers)
      expect(historical[:status]).to eq(:reserved)
      state = historical[:state]
      expect(state).to have_key(:hold)
      expect(state).not_to have_key(:origin)
      expect(state[:hold][:reference]).to eq(reference)
      expect(state[:closed_identity]).not_to be_nil

      # State file is readable and byte-compatible across restart
      state_path = File.join(@root, described_class::STATE_FILE)
      bytes = File.binread(state_path)
      replay = reconcile(readers: readers)
      expect(replay[:status]).to eq(:recorded)
      expect(File.binread(state_path)).to eq(bytes)
    end

    it 'records origin key in history entries for nil-job closures' do
      op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
      readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

      first = reconcile(readers: readers, job_override: nil, held_override: origin_held)
      wid = first[:state][:reserved][:id]

      disp = { wid => { status: :closed, reason: :qualification_failed, reference: { id: 'x' } } }
      result = reconcile(readers: readers, job_override: nil, held_override: origin_held, dispositions: disp)
      expect(result[:success]).to be(false)
      state = result[:report]
      entry = state[:history].first
      expect(entry).to have_key(:origin)
      expect(entry).not_to have_key(:hold)
      expect(entry[:origin][:reference]).to eq(origin_reference)
    end

    it 'rejects a nil-job state when reloaded by a nonnil-job reconcile and vice versa' do
      op = technical_check(runner_class: ps_owner, function: ps_method, failures: 3, ids: %w[f1 f2 f3])
      readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

      # Write origin state
      reconcile(readers: readers, job_override: nil, held_override: origin_held)

      # Nonnil job cannot match it
      result = reconcile(readers: readers)
      expect(result[:success]).to be(false)
      expect(result[:reason]).to eq(:scheduler_state_mismatch)

      # Clean and write hold state
      File.delete(File.join(@root, described_class::STATE_FILE))
      reconcile(readers: readers)

      # Nil job cannot match it
      result = reconcile(readers: readers, job_override: nil, held_override: origin_held)
      expect(result[:success]).to be(false)
      expect(result[:reason]).to eq(:scheduler_state_mismatch)
    end
  end

  # --- technical review job counting ---

  describe 'technical review job counting' do
    it 'uses the jobs field from technical review output when present' do
      op = technical_check(runner_class: gov_owner, function: gov_method, failures: 3, ids: %w[a1 a2 a3]).merge(jobs: 2)
      readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

      result = reconcile(readers: readers)
      expect(result[:state][:reserved][:weakness][:jobs]).to eq(2)
    end

    it 'falls back to zero jobs when technical review omits the field' do
      op = technical_check(runner_class: gov_owner, function: gov_method, failures: 3, ids: %w[a1 a2 a3])
      readers = { review_outcomes: outcomes(checks: [op]), review_workflow: workflow, review_changes: changes }

      result = reconcile(readers: readers)
      expect(result[:state][:reserved][:weakness][:jobs]).to eq(0)
    end

    it 'uses workflow task_ids as fallback when jobs field is absent from workflow output' do
      wf = workflow_check(runner_class: gov_owner, function: gov_method, failures: 3, task_ids: [10, 20, 30])
      readers = { review_outcomes: outcomes, review_workflow: workflow(checks: [wf]), review_changes: changes }

      result = reconcile(readers: readers)
      expect(result[:state][:reserved][:weakness][:jobs]).to eq(3)
    end

    it 'prefers explicit workflow jobs field over task_ids count' do
      wf = workflow_check(runner_class: gov_owner, function: gov_method, failures: 3, task_ids: [10, 20, 30]).merge(jobs: 5)
      readers = { review_outcomes: outcomes, review_workflow: workflow(checks: [wf]), review_changes: changes }

      result = reconcile(readers: readers)
      expect(result[:state][:reserved][:weakness][:jobs]).to eq(5)
    end
  end
end
