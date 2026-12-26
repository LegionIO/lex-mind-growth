# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator, 'local candidate verification' do
  let(:canary) { instance_double(Legion::Extensions::MindGrowth::Helpers::Canary) }
  let(:verifier) { instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification) }
  let(:state) do
    { success: true, generated: false, case_id: 'a' * 64, candidate_id: 'b' * 64,
      assessment_status: :passed, activated: false, verified: false }
  end
  let(:request) { { mode: 'generated', run_id: 'isolated-trial' } }
  let(:policy) { { enabled: false, request: request } }
  let(:growth) { { enabled: true, autonomous_build: true, canary: { source: 'operator' }, local_verification: policy } }

  around do |example|
    Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
  end

  before do
    allow(Legion::Extensions::MindGrowth::Helpers::Canary).to receive(:new).and_return(canary)
    allow(canary).to receive(:run).and_return(state)
  end

  it 'preserves skipped restored candidates unless startup settings enable verification' do
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).not_to receive(:new)
    expect(canary).to receive(:run).with(no_args).and_return(state)

    result = described_class.run_growth_cycle(force: true, local_verification: { enabled: true, request: request })

    expect(result).to include(success: true, status: 'task.skipped', canary: state)
    expect(result).not_to have_key(:verification)
  end

  it 'does not dispatch verification when capability has no request command' do
    policy[:enabled] = true
    policy[:request] = nil
    growth[:canary] = nil
    trace = { started_at: Time.now.utc, steps: [] }
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).not_to receive(:new)
    expect(canary).not_to receive(:run)

    expect(described_class.send(:run_local_growth_request, trace: trace, growth: growth)).to be_nil
  end

  it 'passes restored state without generating a second proposal or rewriting the receipt' do
    policy[:enabled] = true
    verification = { success: true, status: :verified, candidate_id: state[:candidate_id], verification_id: 'd' * 64 }
    expect(canary).to receive(:run).with(generate: false).and_return(state)
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    expect(verifier).to receive(:verify).with(request: request, canary: state).and_return(verification)

    result = described_class.run_growth_cycle

    expect(result).to include(success: true, canary: state, verification: verification)
    expect(result[:trace][:steps]).to contain_exactly(state.merge(step: :canary), verification.merge(step: :local_verification))
    expect(state).to include(activated: false, verified: false)
    expect(result).not_to have_key(:status)
  end

  it 'verifies an operator control separately while preserving a held canary' do
    policy[:enabled] = true
    request[:mode] = 'operator_control'
    state.replace(success: false, status: :held, reason: :not_started, generated: false, verified: false, activated: false)
    verification = { success: true, status: :verified, classification: :assisted_mechanics_only }
    expect(canary).to receive(:run).with(generate: false).and_return(state)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    expect(verifier).to receive(:verify).with(request: request, canary: state).and_return(verification)

    expect(described_class.run_growth_cycle).to include(success: true, canary: state, verification: verification)
    expect(state).to include(success: false, reason: :not_started, verified: false, activated: false)
  end

  it 'keeps a verifier rejection as a failed job with the original candidate result' do
    policy[:enabled] = true
    verification = { success: false, status: :held, reason: :stale_approval }
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    allow(verifier).to receive(:verify).and_return(verification)

    expect(described_class.run_growth_cycle).to include(success: false, canary: state, verification: verification)
  end

  it 'admits a baseline without a fictitious proposal, canary receipt or legacy Git scope' do
    policy[:enabled] = true
    request[:mode] = 'baseline'
    growth[:canary] = nil
    growth[:local_adoption] = { enabled: true, worker_id: 'trial-worker', verification_id: 'e' * 64 }
    evaluation = { success: true, status: :baseline_recorded, assessment_status: :failed, evaluation_id: 'd' * 64,
                   qualified: false, approved: false }
    expect(Legion::Extensions::MindGrowth::Helpers::Canary).not_to receive(:new)
    expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).not_to receive(:new)
    expect(Legion::Extensions::MindGrowth::Runners::Proposer).not_to receive(:propose_concept)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    expect(verifier).to receive(:verify).with(request: request, canary: nil).and_return(evaluation)

    result = described_class.run_growth_cycle

    expect(result).to include(success: true, verification: evaluation)
    expect(result[:trace][:steps]).to contain_exactly(evaluation.merge(step: :local_verification))
    expect(result).not_to have_key(:canary)
    expect(request).not_to have_key(:proposal_path)
    expect(request).not_to have_key(:proposal_sha256)
    expect(result).not_to have_key(:adoption)
  end

  it 'does not admit an unknown external mode through a held canary' do
    policy[:enabled] = true
    request[:mode] = 'unexpected'
    state.replace(success: false, status: :held, reason: :not_started, generated: false)
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).not_to receive(:new)

    expect(described_class.run_growth_cycle).to include(success: false, error: :not_started, canary: state)
  end

  it 'does not substitute generated-candidate verification for a busy canary' do
    policy[:enabled] = true
    state.replace(success: false, reason: :assessment_busy)
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).not_to receive(:new)

    expect(described_class.run_growth_cycle).to include(success: false, status: 'task.skipped', error: :assessment_busy)
  end

  it 'keeps verification inaccessible after the autonomous-build policy is revoked' do
    policy[:enabled] = true
    request[:mode] = 'operator_control'
    growth[:autonomous_build] = false
    expect(canary).not_to receive(:run)
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).not_to receive(:new)

    expect(described_class.run_growth_cycle(force: true)).to include(success: false, error: :autonomous_build_disabled)
  end

  it 'rejects a missing verifier verdict instead of silently skipping verification' do
    policy[:enabled] = true
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    allow(verifier).to receive(:verify).and_return(nil)

    expect { described_class.run_growth_cycle }.to raise_error(ArgumentError, /explicit success/)
  end

  it 'rechecks the autonomous-build policy after reading the candidate' do
    policy[:enabled] = true
    allow(canary).to receive(:run) do
      growth[:autonomous_build] = false
      state
    end
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).not_to receive(:new)

    expect(described_class.run_growth_cycle).not_to have_key(:verification)
  end

  it 'does not hand a restored candidate to verification while the host is shutting down' do
    policy[:enabled] = true
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).not_to receive(:new)

    Legion::Settings.with_overlay(client: { shutting_down: true }) do
      expect(described_class.run_growth_cycle).not_to have_key(:verification)
    end
  end

  it 'selects only the independently qualified and approved verifier outcome when adoption is enabled' do
    policy[:enabled] = true
    growth[:local_adoption] = { enabled: true, worker_id: 'trial-worker', verification_id: 'd' * 64 }
    verification = { success: true, qualified: true, approved: true, verification_id: 'd' * 64 }
    selection = { success: true, status: :selected, generation_id: 'e' * 64 }
    adopter = instance_double(Legion::Extensions::MindGrowth::Helpers::LocalAdoption)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    allow(verifier).to receive(:verify).and_return(verification)
    expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:new).and_return(adopter)
    expect(adopter).to receive(:select).with(verification_id: verification[:verification_id]).and_return(selection)

    result = described_class.run_growth_cycle

    expect(result).to include(success: true, verification: verification, adoption: selection, canary: state)
    expect(result[:trace][:steps].last).to eq(selection.merge(step: :local_adoption))
  end

  it 'does not select a qualified candidate without independent approval' do
    policy[:enabled] = true
    growth[:local_adoption] = { enabled: true, worker_id: 'trial-worker', verification_id: 'd' * 64 }
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    allow(verifier).to receive(:verify).and_return(success: false, qualified: true, approved: false, verification_id: 'd' * 64)
    expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).not_to receive(:new)

    expect(described_class.run_growth_cycle).to include(success: false, adoption: include(success: false, reason: :candidate_not_approved))
  end

  it 'keeps task repair stages separate from adoption even when adoption is enabled' do
    policy[:enabled] = true
    growth[:local_adoption] = { enabled: true, worker_id: 'trial-worker', verification_id: 'd' * 64 }
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).not_to receive(:new)

    verification_fields = { success: true, approved: false, generation_id: 'e' * 64 }
    [{ status: :revision_generated, qualified: false }, { status: :revision_ready, qualified: false },
     { status: :revision_evaluated, qualified: true }].each do |stage|
      verification = verification_fields.merge(stage)
      allow(verifier).to receive(:verify).and_return(verification)

      result = described_class.run_growth_cycle

      expect(result).to include(success: true, verification: verification, canary: state)
      expect(result).not_to have_key(:adoption)
    end
  end
end
