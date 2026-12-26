# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator, 'earned source handoff' do
  let(:verification_id) { 'd' * 64 }
  let(:generation_id) { 'e' * 64 }
  let(:adoption) do
    { success: true, status: :selected, verification_id: verification_id, generation_id: generation_id,
      worker_id: 'normal-worker', selection_id: 'f' * 64 }
  end

  it 'passes only the actual independently approved outcome to selection and reports restart separately' do
    verifier = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification)
    source = instance_double(Legion::Extensions::MindGrowth::Helpers::LocalAdoption)
    result = { success: true, status: :verified, qualified: true, approved: true, verification_id: verification_id }
    request = { mode: 'operator_control', run_id: 'native-source-job' }
    growth = { enabled: true, autonomous_build: true, canary: nil, local_verification: { enabled: true, request: request },
               local_adoption: { enabled: true, worker_id: 'normal-worker', mode: 'verified_scope', scope_sha256: 'a' * 64 } }
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    allow(verifier).to receive(:verify).with(request: request, canary: nil).and_return(result)
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive_messages(new:    source,
                                                                                      loaded: {
                                                                                        loaded: false, generation_id: nil, pid: Process.pid
                                                                                      })
    expect(source).to receive(:select).with(verification_id: verification_id).and_return(adoption)
    trace = { started_at: Time.now.utc, steps: [] }
    Legion::Settings.with_overlay(extensions: { mind_growth: growth }) do
      actual = described_class.send(:verification_response, trace: trace, verification: result)
      expect(actual).to include(success: true, adoption: adoption)
      expect(actual[:handoff]).to include(status: :restart_required, verification_id: verification_id, generation_id: generation_id)
      expect(actual[:handoff]).not_to have_key(:activated)
    end
  end

  it 'does not select a failed or review-held candidate even when an old source is already selected' do
    growth = { local_adoption: { enabled: true, worker_id: 'old-source', mode: 'explicit' } }
    expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).not_to receive(:new)
    Legion::Settings.with_overlay(extensions: { mind_growth: growth }) do
      expect(described_class.send(:select_verified_candidate, verification: { success: false, qualified: true, approved: false, status: :review_held }))
        .to include(success: false, status: :held)
    end
  end
end
