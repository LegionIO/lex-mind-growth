# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator, 'local owner build dispatch' do
  let(:helper) { instance_double(Legion::Extensions::MindGrowth::Helpers::OperatorBuildCommand) }

  it 'defaults the owner command to disabled' do
    expect(Legion::Extensions::MindGrowth.default_settings[:approved_build]).to eq(enabled: false, request: nil)
  end

  it 'keeps the existing actor path and never falls through to proposal generation after a rejected command' do
    allow(Legion::Extensions::MindGrowth::Helpers::OperatorBuildCommand).to receive(:new).and_return(helper)
    allow(helper).to receive(:run).and_return(success: false, status: 'task.failed', error: :operator_review_scope_mismatch)
    expect(Legion::Extensions::MindGrowth::Runners::Proposer).not_to receive(:propose_concept)
    Legion::Settings.with_overlay(extensions: { mind_growth: { enabled: true, autonomous_build: true,
                                                               approved_build: { enabled: true, request: nil } } }) do
      result = described_class.run_growth_cycle(force: true, approved_build: { enabled: false })
      expect(result).to include(success: false, status: 'task.failed', error: :operator_review_scope_mismatch)
      expect(result[:trace][:steps]).to contain_exactly(include(step: :approved_build))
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
