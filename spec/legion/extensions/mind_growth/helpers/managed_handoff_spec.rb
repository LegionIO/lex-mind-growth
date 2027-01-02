# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator, 'managed native handoff' do
  subject(:orchestrator) { described_class }

  let(:binding) do
    { project_ref: 'project-001', request_ref: 'request-001', request_revision: 1,
      request_digest: 'a' * 64, scope_ref: 'scope-001', operation_id: 'intake-001' }
  end
  let(:entry_binding) do
    { chain_id: 41, root_function_id: 101, scope_ref: 'scope-001', request_revision: 1,
      request_digest: 'a' * 64, graph_revision: 'b' * 64 }
  end
  let(:context) { { task_id: 501, function_id: 101, tenant_id: 'tenant-001', chain_id: 41, entry_binding: entry_binding } }
  let(:target) do
    { function_id: 201, runner_class: 'Legion::Extensions::Developer::Runners::Requests', function: 'submit',
      availability: { registered: true, dispatchable: true }, native_destination: { verified: true }, source: { digest: 'c' * 64 } }
  end
  let(:proof) do
    { success: true, task_id: 501, tenant_id: 'tenant-001', chain_id: 41, entry_binding: entry_binding, graph_revision: 'b' * 64,
      relationship: { trigger_id: 101, action_id: 201, engine: 'jsonpath', transformation: '$.results.next' } }
  end

  before do
    stub_const('Legion::Extensions::Tasker', Module.new)
    stub_const('Legion::Extensions::Tasker::Runners', Module.new)
    stub_const('Legion::Extensions::Tasker::Runners::TaskManager', Module.new)
    allow(orchestrator).to receive(:require).with('legion/extensions/tasker/runners/task_manager').and_return(true)
    allow(orchestrator).to receive(:project_request_context).and_return(context)
    allow(orchestrator).to receive(:managed_requests_destination).and_return(target)
    allow(Legion::Extensions::Tasker::Runners::TaskManager).to receive(:next_assignment).with(task_id: 501, function_id: 201).and_return(proof)
  end

  it 'returns only the original public pair as the already installed native next input' do
    result = orchestrator.send(:managed_native_handoff, binding: binding)

    expect(result).to include(success: true, status: :pending, task_id: 501, reason: :native_relationship_pending,
                              next: { project_ref: 'project-001', request_ref: 'request-001' })
    expect(result[:next].keys).to contain_exactly(:project_ref, :request_ref)
  end

  it 'holds an unbound invocation without manufacturing origin metadata' do
    context.delete(:entry_binding)
    expect(Legion::Extensions::Tasker::Runners::TaskManager).not_to receive(:next_assignment)

    expect(orchestrator.send(:managed_native_handoff, binding: binding)).to include(success: false, reason: :managed_origin_required)
  end

  it 'refuses a different immutable request revision before asking for a next assignment' do
    entry_binding[:request_revision] = 2
    expect(Legion::Extensions::Tasker::Runners::TaskManager).not_to receive(:next_assignment)

    expect(orchestrator.send(:managed_native_handoff, binding: binding)).to include(success: false, reason: :managed_origin_required)
  end

  it 'holds a changed operational graph' do
    proof[:graph_revision] = 'd' * 64

    expect(orchestrator.send(:managed_native_handoff, binding: binding)).to include(success: false, reason: :managed_relationship_unavailable)
  end

  it 'holds a relationship to another function or a different mapping' do
    proof[:relationship][:action_id] = 202
    expect(orchestrator.send(:managed_native_handoff, binding: binding)).to include(success: false, reason: :managed_relationship_unavailable)
    proof[:relationship].merge!(action_id: 201, transformation: '$.results')

    expect(orchestrator.send(:managed_native_handoff, binding: binding)).to include(success: false, reason: :managed_relationship_unavailable)
  end

  it 'rechecks the registered destination before offering its next payload' do
    allow(orchestrator).to receive(:managed_requests_destination).and_return(target, target.merge(function_id: 202))

    expect(orchestrator.send(:managed_native_handoff, binding: binding)).to include(success: false, reason: :developer_destination_changed)
  end

  it 'refuses legacy build controls on paired managed work without reading or dispatching custody' do
    expect(orchestrator).not_to receive(:run_contract_intake)

    expect(orchestrator.run_growth_cycle(project_ref: 'project-001', request_ref: 'request-001', force: true))
      .to include(success: false, error: :managed_request_pair_only)
  end
end
