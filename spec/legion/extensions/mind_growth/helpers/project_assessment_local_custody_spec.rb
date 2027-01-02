# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator, 'local project assessment custody' do
  subject(:orchestrator) { described_class }

  let(:project_ref) { 'project-local-017' }
  let(:request_ref) { 'request-local-017' }
  let(:request_digest) { 'a' * 64 }
  let(:material_digest) { 'b' * 64 }
  let(:trace) { { started_at: Time.now.utc, steps: [] } }
  let(:context_api) do
    Module.new.tap do |value|
      value.define_singleton_method(:current_task_context) { Thread.current[:growth_project_local_context] }
      value.define_singleton_method(:with_task_context) do |context, &block|
        previous = Thread.current[:growth_project_local_context]
        begin
          Thread.current[:growth_project_local_context] = context
          block.call
        ensure
          Thread.current[:growth_project_local_context] = previous
        end
      end
    end
  end
  let(:need) { { schema_version: 1, kind: 'technical_need', scope_ref: 'scope-local-017' } }
  let(:local_context) do
    { task_id: 517, function_id: 241, principal_id: 'process:owner-a', principal_type: :human,
      principal_source: :process, operation_owner: :process, source: 'api' }
  end
  let(:fleet_context) do
    { task_id: 518, function_id: 241, tenant_id: 'fleet-017', principal_id: 'fleet-owner', principal_type: :human,
      principal_source: :api, source: 'api' }
  end
  let(:original) do
    {
      success:          true,
      project_ref:      project_ref,
      request_ref:      request_ref,
      request_revision: 1,
      request_digest:   request_digest,
      scope_ref:        'scope-local-017',
      request:          {
        materials:  [{ reference: 'technical-need-local-017', role: 'technical_need', sha256: material_digest }],
        operations: { 'construct-local-017' => { input_ref: 'technical-need-local-017', materials: [], outputs: {} } }
      }
    }
  end
  let(:local_response) { original }
  let(:local_available) { true }
  let(:local_resolution_contexts) { [] }
  let(:local_material_contexts) { [] }
  let(:fleet_resolution_contexts) { [] }
  let(:fleet_material_contexts) { [] }
  let(:submissions) { [] }
  let(:workspace) { instance_double(Legion::Extensions::MindGrowth::Helpers::BuildWorkspace, resolve: { success: true, path: '/tmp/growth-local-assessment' }) }
  let(:preparation) { instance_double(Legion::Extensions::MindGrowth::Helpers::ContractPreparation, inventory_for_request: { success: true, inventory: {} }) }

  let(:local_owner) do
    response = -> { local_response }
    available = -> { local_available }
    resolution_contexts = local_resolution_contexts
    material_contexts = local_material_contexts
    Module.new.tap do |owner|
      owner.define_singleton_method(:local_candidate?) do |task_context:, **|
        task_context[:tenant_id].nil? && %i[entry_binding relationship_id chain_id parent_id master_id].all? { |key| task_context[key].nil? }
      end
      owner.define_singleton_method(:local?) do |task_context:, **|
        available.call && task_context[:operation_owner] == :process && task_context[:principal_source] == :process &&
          task_context[:principal_type] == :human && task_context[:principal_id].is_a?(String)
      end
      owner.define_singleton_method(:resolve_request) do |task_context:, **|
        resolution_contexts << task_context
        response.call
      end
      owner.define_singleton_method(:read_material) do |task_context:, **|
        material_contexts << task_context
        { success: true, material: '{"schema_version":1}' }
      end
    end
  end

  let(:fleet_owner) do
    resolution_contexts = fleet_resolution_contexts
    material_contexts = fleet_material_contexts
    response = -> { original }
    Module.new.tap do |owner|
      owner.define_singleton_method(:resolve_request) do |task_context:, **|
        resolution_contexts << task_context
        response.call
      end
      owner.define_singleton_method(:read_material) do |task_context:, **|
        material_contexts << task_context
        { success: true, material: '{"schema_version":1}' }
      end
    end
  end

  let(:requests) do
    submitted = submissions
    digest = -> { request_digest }
    Module.new.tap do |runner|
      runner.define_singleton_method(:submit) do |project_ref:, request_ref:, **|
        submitted << [project_ref, request_ref]
        { success: true, status: 'accepted', project_ref: project_ref, request_ref: request_ref,
          request_revision: 1, request_digest: digest.call, task_id: 517 }
      end
    end
  end

  let(:request_status) do
    digest = request_digest
    Module.new.tap do |reader|
      reader.define_singleton_method(:read) do |project_ref:, request_ref:, **|
        { success: true, status: 'task.pending', project_ref: project_ref, request_ref: request_ref,
          request_revision: 1, request_digest: digest, scope_ref: 'scope-local-017', root_task_id: 617 }
      end
    end
  end

  before do
    stub_const('Legion::Context', context_api)
    stub_const('Legion::Extensions::Developer', Module.new)
    stub_const('Legion::Extensions::Developer::Helpers', Module.new)
    stub_const('Legion::Extensions::Developer::Helpers::ProjectRequest', fleet_owner)
    stub_const('Legion::Extensions::Developer::Helpers::LocalProjectRequest', local_owner)
    stub_const('Legion::Extensions::Developer::Helpers::RequestStatus', request_status)
    stub_const('Legion::Extensions::Developer::Runners', Module.new)
    stub_const('Legion::Extensions::Developer::Runners::Requests', requests)
    allow(Legion::Extensions::MindGrowth::Helpers::BuildWorkspace).to receive(:new).and_return(workspace)
    allow(Legion::Extensions::MindGrowth::Helpers::ContractPreparation).to receive(:new).and_return(preparation)
    allow(orchestrator).to receive(:assessment_owners_available?).and_return(true)
    allow(orchestrator).to receive(:decode_technical_need).and_return(need)
    allow(orchestrator).to receive(:scoped_technical_need?).and_return(true)
    allow(orchestrator).to receive(:prepare_growth_candidates).and_return(success: true, assessment: { status: 'assessed', disposition: 'repair' })
  end

  around do |example|
    Legion::Settings.with_overlay(extensions: { mind_growth: { enabled: true } }) { example.run }
  end

  def within(context, &)
    Legion::Context.with_task_context(context, &)
  end

  it 'reads an owner-scoped local pair without a tenant or fleet fallback' do
    result = within(local_context) { orchestrator.run_growth_cycle(project_ref: project_ref, request_ref: request_ref) }

    expect(result).to include(success: true, status: :pending, project_ref: project_ref, request_ref: request_ref,
                              request_revision: 1, operation_id: 'construct-local-017')
    expect(local_resolution_contexts).to contain_exactly(include(task_id: 517, principal_id: 'process:owner-a', operation_owner: :process))
    expect(local_material_contexts).to contain_exactly(include(task_id: 517, principal_id: 'process:owner-a', operation_owner: :process))
    expect(fleet_resolution_contexts).to be_empty
    expect(fleet_material_contexts).to be_empty
    expect(submissions).to be_empty
  end

  it 'retains the existing fleet reader only for an explicit tenant context' do
    result = within(fleet_context) { orchestrator.run_growth_cycle(project_ref: project_ref, request_ref: request_ref) }

    expect(result).to include(success: true, status: :pending, project_ref: project_ref, request_ref: request_ref)
    expect(fleet_resolution_contexts).to contain_exactly(include(tenant_id: 'fleet-017'))
    expect(fleet_material_contexts).to contain_exactly(include(tenant_id: 'fleet-017'))
    expect(local_resolution_contexts).to be_empty
    expect(local_material_contexts).to be_empty
  end

  it 'holds a cross-owner local pair without falling back to fleet custody' do
    local_context[:principal_id] = 'process:owner-b'
    allow(local_owner).to receive(:resolve_request) do |task_context:, **|
      local_resolution_contexts << task_context
      { success: false, reason: :unavailable_material }
    end

    result = within(local_context) { orchestrator.run_growth_cycle(project_ref: project_ref, request_ref: request_ref) }

    expect(result).to include(success: false, error: :unavailable_material)
    expect(fleet_resolution_contexts).to be_empty
    expect(submissions).to be_empty
  end

  it 'holds a local candidate when the public local owner is unavailable' do
    allow(local_owner).to receive(:local?).and_return(false)

    result = within(local_context) { orchestrator.run_growth_cycle(project_ref: project_ref, request_ref: request_ref) }

    expect(result).to include(success: false, error: :local_project_custody_unavailable)
    expect(local_resolution_contexts).to be_empty
    expect(fleet_resolution_contexts).to be_empty
    expect(submissions).to be_empty
  end

  it 'reads the same local owner from a fresh task context without a fleet conversion' do
    first = within(local_context) { orchestrator.send(:project_assessment_request, project_ref: project_ref, request_ref: request_ref) }
    second_context = local_context.merge(task_id: 519)
    second = within(second_context) { orchestrator.send(:project_assessment_request, project_ref: project_ref, request_ref: request_ref) }

    expect(first).to include(success: true, custody: :local)
    expect(second).to include(success: true, custody: :local)
    expect(local_resolution_contexts).to contain_exactly(include(task_id: 517), include(task_id: 519))
    expect(fleet_resolution_contexts).to be_empty
  end
end
