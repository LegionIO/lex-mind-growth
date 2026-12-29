# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'
require 'legion/extensions/mind_growth/helpers/growth_scheduler'

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator, 'validated contract handoff' do
  let(:verifier) { instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification) }
  let(:repairer) { instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateRepair) }
  let(:validator) { instance_double(Legion::Extensions::MindGrowth::Contract::Validation) }

  let(:reference) { { kind: 'verification', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:held_value) { { success: false, status: :held, reason: 'continuation_rejected', reference: reference } }
  let(:eval_id) { 'e' * 64 }
  let(:generation_id) { 'f' * 64 }
  let(:contract_id) { 'e9e0f4fc71247d6d' }
  let(:registered_contract) do
    Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.registered_contracts
                                                                   .find { |row| row[:weakness_id] == contract_id }
  end

  let(:baseline) do
    { success: true, status: :baseline_recorded, assessment_status: :failed,
      evaluation_id: eval_id, replayed: false, qualified: false, approved: false }
  end

  let(:enrollment_request) { { mode: 'baseline', trial_id: 'native-rsi-041', run_id: 'context' } }
  let(:enrollment_job) do
    { canary:             { source: 'operator', objective: 'test' },
      local_verification: { request: enrollment_request, repair: { enabled: true }, enabled: true, input_action: 'dispatch' } }
  end

  def write_scheduler_state(root:)
    reserved_id = contract_id
    reservation_id = Legion::Extensions::MindGrowth::Helpers::GrowthScheduler
                     .reservation_id(reference: reference, weakness_id: reserved_id)
    state = { schema_version: 1,
              hold: { reason: :continuation_rejected, reference: reference },
              closed_identity: nil, inputs: {}, candidates: 1, excluded_observed: [],
              reserved: { id: reserved_id,
                          label: 'Legion::Extensions::MindGrowth::Helpers::VerificationRequestInput#prepare_verification_input',
                          contract: :preparation, weakness: {}, rank: 1,
                          reservation_id: reservation_id, parent: reference, workspace: root },
              reserved_at: Time.now.to_i }
    File.binwrite(File.join(root, 'growth-scheduler.json'), Legion::JSON.dump(state))
  end

  around do |example|
    Dir.mktmpdir('validated-reactor-') do |dir|
      @test_dir = File.realpath(dir)
      @enrolled_root = File.join(@test_dir, 'enrolled')
      FileUtils.mkdir_p(@enrolled_root, mode: 0o700)

      growth = { enabled: true, autonomous_build: true, base_path: @enrolled_root,
                 canary: nil,
                 canary_limits: { max_revisions: 1, output_tokens: 65_536, input_bytes: 131_072, output_bytes: 65_536,
                                  max_files: 6, max_edits: 16, max_recovery_attempts: 0 },
                 local_verification: { enabled: true, input_action: 'dispatch',
                                       repair: { enabled: true, temperature: 0.0, top_p: 1.0 },
                                       enrollment: { trial_id: 'native-rsi-041', job: enrollment_job,
                                                     route: { provider: 'vllm', instance: 'helios-0001',
                                                              model: 'gemma-4-31b-it' } },
                                       successor: {} },
                 local_adoption: { enabled: true, worker_id: 'growth-test', mode: 'verified_scope',
                                   scope_sha256: 'c' * 64,
                                   rollback: { enabled: false, expected_generation_id: nil } } }

      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end
  end

  before do
    File.binwrite(File.join(@enrolled_root, 'successor-a-held.json'), Legion::JSON.dump(held_value))
    write_scheduler_state(root: @enrolled_root)

    allow(Legion::Extensions::MindGrowth::Runners::Monitor).to receive(:review_outcomes).and_return(
      success: false, measured: false, reason: :learning_unavailable, checks: [], recoveries: [],
      invocation_count: 0, failure_count: 0
    )
    allow(Legion::Extensions::MindGrowth::Runners::Monitor).to receive(:review_workflow).and_return(
      success: false, measured: false, reason: :synapse_unavailable, checks: [], recoveries: []
    )
    allow(Legion::Extensions::MindGrowth::Runners::Monitor).to receive(:review_changes).and_return(
      success: false, measured: false, reason: :eval_unavailable, checks: [], recoveries: [],
      references: [], eligibility: [], reference_status: :eval_unavailable, historical_checks: [],
      research: {}
    )

    allow(Legion::Extensions::MindGrowth::Contract::Validation).to receive(:new).and_return(validator)
    allow(validator).to receive(:baseline).and_return(status: :reproduced, checks: {}, exit_code: 1)
    allow(validator).to receive(:repair).and_return(status: :repaired, candidate_sha256: 'c' * 64, checks: {})
    control_path = registered_contract.dig(:manifest, :context, :controls_file, :path)
    controls = Legion::JSON.load(File.binread(File.join(registered_contract[:package_path], control_path)))
    allow(validator).to receive(:repair).with(hash_including(control: controls[:wrong])).and_return(status: :rejected, checks: {})

    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    allow(verifier).to receive(:verify) { |read_only:, **| baseline.merge(replayed: read_only) }
    allow(verifier).to receive(:verified).and_return(nil)

    Legion::Extensions::MindGrowth::Helpers::LocalAdoption.record_loaded(
      result: { loaded: false, status: :baseline, pid: Process.pid, generation_id: nil,
                reference: nil, worker_store_path: @enrolled_root, worker_id: 'growth-test',
                selection_id: nil, verification_id: nil }
    )
  end

  it 'runs the validated contract baseline on the first tick without a model call' do
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).not_to receive(:new)

    result = described_class.run_growth_cycle
    expect(result).to include(success: true)
    expect(result[:verification]).to include(status: :baseline_recorded)

    receipt_path = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.receipt_path(
      root: @enrolled_root, weakness_id: contract_id
    )
    expect(File).to exist(receipt_path)

    trial_root = File.join(@test_dir, "validated-#{contract_id}")
    expect(File).to exist(File.join(trial_root, 'trial-binding.json'))
    marker_path = File.join(trial_root, 'dispatch-marker.json')
    expect(File).to exist(marker_path)
    marker = Legion::JSON.load(File.binread(marker_path))
    expect(marker[:reservation_id]).to match(/\Aprep-[0-9a-f]{16}\z/)
    expect(marker.dig(:contract, :weakness_id)).to eq(contract_id)
    expect(Digest::SHA256.hexdigest(Legion::JSON.dump(marker.except(:marker_id)))).to eq(marker[:marker_id])

    state = Legion::JSON.load(File.binread(File.join(@enrolled_root, 'growth-scheduler.json')))
    expect(state[:reserved][:id]).to eq(contract_id)
    expect(state[:reserved][:reservation_id]).to match(/\Aprep-[0-9a-f]{16}\z/)
    expect(state[:reserved][:contract].to_s).to eq('preparation')

    held = Legion::JSON.load(File.binread(File.join(@enrolled_root, 'successor-a-held.json')))
    expect(held[:reason]).to eq('continuation_rejected')
  end

  it 'dispatches exactly one repair on the second tick (replayed baseline)' do
    described_class.run_growth_cycle

    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).to receive(:new).and_return(repairer)
    expect(repairer).to receive(:advance).with(parent: hash_including(kind: 'evaluation'))
                                         .and_return(success: true, status: :revision_generated, generation_id: generation_id,
                                                     qualified: false, approved: false)

    result = described_class.run_growth_cycle
    expect(result).to include(success: true)
  end

  it 'does not re-fire CandidateRepair on tick 3 after the repair-dispatch marker exists' do
    # Tick 1: baseline (creates marker file)
    first = described_class.run_growth_cycle
    parent = { kind: 'evaluation', id: first.fetch(:verification).fetch(:evaluation_id) }

    # Tick 2: repair dispatched (creates repair-dispatched.json)
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).to receive(:new).once.and_return(repairer)
    expect(repairer).to receive(:advance).with(parent: parent).once
                                         .and_return(success: true, status: :revision_ready, generation_id: generation_id,
                                                     qualified: false, approved: false)
    expect(verifier).to receive(:verify_repair).with(
      parent: parent, generation_id: generation_id
    ).and_return(success: true, status: :revision_evaluated, generation_id: generation_id,
                 qualified: false, approved: false)
    described_class.run_growth_cycle

    trial_root = File.join(@test_dir, "validated-#{contract_id}")
    expect(File).to exist(File.join(trial_root, 'repair-dispatched.json'))
    marker_bytes = File.binread(File.join(trial_root, 'dispatch-marker.json'))

    # A marker is not a verdict. With no saved proposal, fail closed.
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).not_to receive(:new)
    result = described_class.run_growth_cycle
    expect(result).to include(success: false, status: :held, reason: :missing_dispatched_repair)
    # Dispatch marker is unchanged across ticks
    expect(File.binread(File.join(trial_root, 'dispatch-marker.json'))).to eq(marker_bytes)
  end

  it 'recovers a dispatched proposal for verification only and yields after a durable refusal' do
    first = described_class.run_growth_cycle
    trial_root = File.join(@test_dir, "validated-#{contract_id}")
    parent = { kind: 'evaluation', id: first.fetch(:verification).fetch(:evaluation_id) }
    policy = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.for_contract(
      contract: registered_contract, configured: Legion::Settings[:extensions][:mind_growth], root: trial_root
    )
    request = policy.dig(:local_verification, :enrollment, :job, :local_verification, :request)
    saved = { binding: { parent: parent, request: request }, status: 'proposed', classification: 'model_generated_repair' }
    saved[:generation_id] = Digest::SHA256.hexdigest(Legion::JSON.dump(saved))
    File.binwrite(File.join(trial_root, "repair-#{parent[:id]}.json"), Legion::JSON.dump(saved))
    File.binwrite(File.join(trial_root, 'repair-dispatched.json'), Legion::JSON.dump({ dispatched_at: 1 }))

    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).not_to receive(:new)
    expect(verifier).not_to receive(:verify)
    allow(verifier).to receive(:dispatched_refusal).and_return(nil)
    expect(verifier).to receive(:verify_repair).once.with(parent: parent, generation_id: saved[:generation_id])
                                               .and_return(success: false, status: :held, reason: :canonical_baseline_mismatch,
                                                           candidate_evaluated: false, refusal_id: 'c' * 64)

    expect(described_class.run_growth_cycle.dig(:verification, :candidate_evaluated)).to be(false)
    2.times do
      outcome = described_class.run_growth_cycle
      expect(outcome.dig(:scheduler, :status)).to eq(:no_eligible_weakness)
      report = outcome.dig(:scheduler, :report)
      expect(report[:reserved]).to be_nil
      expect(report[:history].map { |entry| entry[:disposition] }).to contain_exactly(
        a_hash_including(reason: 'canonical_baseline_mismatch', reference: { kind: 'refusal', id: 'c' * 64 })
      )
    end
  end

  [{ success: true, status: :revision_generated }, { success: false, status: :unavailable }].each do |correction|
    it "does not close dispatch for #{correction[:status]} before a revision is ready" do
      described_class.run_growth_cycle
      expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).to receive(:new).and_return(repairer)
      expect(repairer).to receive(:advance).and_return(correction.merge(generation_id: generation_id, qualified: false, approved: false))
      expect(verifier).not_to receive(:verify_repair)

      described_class.run_growth_cycle

      trial_root = File.join(@test_dir, "validated-#{contract_id}")
      expect(File).not_to exist(File.join(trial_root, 'repair-dispatched.json'))
      expect(File).to exist(File.join(@enrolled_root, 'successor-a-held.json'))
    end
  end

  it 'returns recorded without any calls when the trial is durably held' do
    trial_root = File.join(@test_dir, "validated-#{contract_id}")
    FileUtils.mkdir_p(trial_root, mode: 0o700)
    File.binwrite(File.join(trial_root, 'successor-a-held.json'),
                  Legion::JSON.dump(success: false, status: :held, reason: :recovery_attempts_exhausted))

    contract = registered_contract
    Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.bind_trial(contract: contract, run_root: @enrolled_root)

    # Produce the receipt so the gate passes
    Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.eligible_contract(
      contracts: [contract], root: @enrolled_root, validator: validator
    )

    expect(verifier).not_to receive(:verify)
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).not_to receive(:new)

    result = described_class.run_growth_cycle
    expect(result).to include(success: true, status: :recorded)
  end

  it 'releases an identical-edit reservation but withholds the source when no active G1 was recorded' do
    first = described_class.run_growth_cycle
    trial_root = File.join(@test_dir, "validated-#{contract_id}")
    parent = { kind: 'evaluation', id: first.fetch(:verification).fetch(:evaluation_id), record_sha256: '1' * 64 }
    candidate_sha = Digest::SHA256.hexdigest('same unscored control edit')
    proposals = %i[g0 g1].to_h do |role|
      identity = Digest::SHA256.hexdigest(role.to_s)
      reference = { kind: 'repair_generation', parent: parent, generation_id: identity,
                    artifact_sha256: identity, admission_sha256: identity, arm_id: role.to_s }
      [role, { reference: reference, candidate_sha256: candidate_sha, input_sha256: identity, request_id: "fixture-#{role}" }]
    end
    comparison = instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorComparison)
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorComparison).to receive(:new).and_return(comparison)
    allow(comparison).to receive(:compare).with(proposals: proposals).and_return(status: :tie, reason: :identical_proposals)
    policy = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.for_contract(
      contract: registered_contract, configured: Legion::Settings[:extensions][:mind_growth], root: trial_root
    )
    feedback = policy.dig(:local_verification, :successor)
    job = { canary:             feedback[:canary],
            local_verification: { enabled: true, input_action: 'dispatch', request: feedback[:request], repair: feedback[:repair] } }
    reactor = Legion::Extensions::MindGrowth::Helpers::GrowthReactor.new(root: trial_root)
    outcome = reactor.compare(job: job, parent: parent, proposals: proposals, policy: feedback, selection: { selection_id: '2' * 64 })
    expect(outcome).to include(success: true, status: :tie, promotable: false)
    outcome_bytes = File.binread(outcome[:artifact])
    hold_bytes = File.binread(File.join(@enrolled_root, 'successor-a-held.json'))

    expect(verifier).not_to receive(:verify)
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).not_to receive(:new)
    2.times do
      result = described_class.run_growth_cycle
      report = result.dig(:scheduler, :report)
      expect(result.dig(:scheduler, :status)).to eq(:no_eligible_weakness)
      expect(report[:reserved]).to be_nil
      expect(report[:history].size).to eq(1)
      disposition = report[:history].first[:disposition]
      expect(disposition[:status].to_sym).to eq(:held)
      expect(disposition[:reason].to_sym).to eq(:restored_parent_unavailable)
      expect(disposition[:reference]).to include(kind: 'successor_terminal')
      expect(disposition).not_to have_key(:retained_parent)
      expect(Legion::JSON.load(outcome_bytes).fetch(:record)).to include(status: 'tie', reason: 'identical_proposals')
      expect(File.binread(outcome[:artifact])).to eq(outcome_bytes)
      expect(File.binread(File.join(@enrolled_root, 'successor-a-held.json'))).to eq(hold_bytes)
    end
  end
end
