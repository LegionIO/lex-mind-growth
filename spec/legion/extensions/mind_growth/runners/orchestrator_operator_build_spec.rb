# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator, 'local owner build dispatch' do
  let(:helper) { instance_double(Legion::Extensions::MindGrowth::Helpers::OperatorBuildCommand) }

  it 'does not dispatch an owner command when capability has no request command' do
    Legion::Settings.with_overlay(extensions: { mind_growth: { enabled: true, autonomous_build: true,
                                                               approved_build: { enabled: true, request: nil } } }) do
      trace = { started_at: Time.now.utc, steps: [] }
      growth = described_class.settings
      expect(Legion::Extensions::MindGrowth::Helpers::OperatorBuildCommand).not_to receive(:new)
      expect(described_class.send(:run_local_growth_request, trace: trace, growth: growth)).to be_nil
    end
  end

  it 'always requests the strict existing Builder for an approved artifact' do
    implementation = { mode: 'operator_supplied', proposal_id: 'actual-id', files_sha256: {}, project_sha256: 'a' * 64 }
    expect(Legion::Extensions::MindGrowth::Runners::Builder).to receive(:build_extension)
      .with(proposal_id: 'actual-id', require_verifier: true, implementation: implementation).and_return(success: false, error: :eval_failed)
    expect(described_class.build_approved_proposal(proposal_id: 'actual-id', implementation: implementation))
      .to include(success: false, error: :eval_failed)
  end

  it 'normalizes invalid autonomous build results and never counts failures as success' do
    expect(Legion::Extensions::MindGrowth::Runners::Builder).to receive(:build_extension)
      .with(proposal_id: 'invalid', base_path: '/private/operator', require_verifier: true).and_return(nil)
    result = described_class.send(:build_proposals, [{ proposal: { id: 'invalid' } }], '/private/operator')
    expect(result).to contain_exactly(include(success: false, error: :invalid_build_result))
  end

  it 'returns failure at the normal cycle boundary when an attempted build fails' do
    trace = { started_at: Time.now.utc, steps: [{ step: :propose, proposals: ['actual-id'] }] }
    allow(described_class).to receive(:build_autonomous_proposals)
      .and_return(success: false, error: :build_failed, builds: [{ success: false, error: :exec_unavailable }], held: [])
    result = described_class.send(:execute_build_step, trace, nil, false)
    expect(result).to include(success: false, error: :build_failed)
    expect(result[:trace][:steps].last).to include(step: :build, attempted: 1, failed: 1, succeeded: 0)
  end
end
