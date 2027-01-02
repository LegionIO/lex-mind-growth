# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator do
  subject(:orchestrator) { described_class }

  let(:project_ref) { 'project-growth-1' }
  let(:request_ref) { 'request-growth-1' }
  let(:request_digest) { 'a' * 64 }
  let(:material_digest) { 'b' * 64 }
  let(:trace) { { started_at: Time.now.utc, steps: [] } }
  let(:fleet_context) { { tenant_id: 'fleet-growth', principal_id: 'fleet-owner', principal_type: :human, source: 'api' } }
  let(:context_api) do
    Module.new.tap do |value|
      value.define_singleton_method(:current_task_context) { Thread.current[:growth_project_delivery_context] }
      value.define_singleton_method(:with_task_context) do |context, &block|
        previous = Thread.current[:growth_project_delivery_context]
        begin
          Thread.current[:growth_project_delivery_context] = context
          block.call
        ensure
          Thread.current[:growth_project_delivery_context] = previous
        end
      end
    end
  end
  let(:need) { { schema_version: 1, kind: 'technical_need', scope_ref: 'scope-growth-1' } }
  let(:original) do
    {
      success:          true,
      project_ref:      project_ref,
      request_ref:      request_ref,
      request_revision: 1,
      request_digest:   request_digest,
      scope_ref:        'scope-growth-1',
      request:          {
        materials:  [{ reference: 'technical-need-1', role: 'technical_need', sha256: material_digest }],
        operations: { 'operation-growth-1' => { input_ref: 'technical-need-1', materials: [], outputs: {} } }
      }
    }
  end

  let(:owner) do
    request = original
    Module.new.tap do |value|
      value.define_singleton_method(:resolve_request) { |**| request }
      value.define_singleton_method(:read_material) { |**| { success: true, material: '{"schema_version":1}' } }
    end
  end

  let(:workspace) { instance_double(Legion::Extensions::MindGrowth::Helpers::BuildWorkspace, resolve: { success: true, path: '/tmp/growth-assessment' }) }
  let(:preparation) { instance_double(Legion::Extensions::MindGrowth::Helpers::ContractPreparation, inventory_for_request: { success: true, inventory: {} }) }

  before do
    stub_const('Legion::Context', context_api)
    stub_const('Legion::Extensions::Developer', Module.new)
    stub_const('Legion::Extensions::Developer::Helpers', Module.new)
    stub_const('Legion::Extensions::Developer::Helpers::ProjectRequest', owner)
    allow(Legion::Extensions::MindGrowth::Helpers::BuildWorkspace).to receive(:new).and_return(workspace)
    allow(Legion::Extensions::MindGrowth::Helpers::ContractPreparation).to receive(:new).and_return(preparation)
    allow(orchestrator).to receive(:assessment_owners_available?).and_return(true)
    allow(orchestrator).to receive(:decode_technical_need).and_return(need)
    allow(orchestrator).to receive(:scoped_technical_need?).and_return(true)
    allow(orchestrator).to receive(:prepare_growth_candidates).and_return(success: true, assessment: { status: 'assessed', disposition: 'repair' })
  end

  around do |example|
    previous = Thread.current[:growth_project_delivery_context]
    begin
      Thread.current[:growth_project_delivery_context] = fleet_context
      Legion::Settings.with_overlay(extensions: { mind_growth: { enabled: true } }) { example.run }
    ensure
      Thread.current[:growth_project_delivery_context] = previous
    end
  end

  describe 'managed Developer admission' do
    it 'retains reuse and composition as advice without offering a construction successor' do
      %w[reuse compose].each do |disposition|
        allow(orchestrator).to receive(:prepare_growth_candidates).and_return(success: true, assessment: { status: 'assessed', disposition: disposition })
        expect(orchestrator).not_to receive(:submit_managed_request)

        result = orchestrator.send(:run_project_assessment, trace: trace, project_ref: project_ref, request_ref: request_ref)

        expect(result).to include(success: true, status: :recorded, assessment: { status: 'assessed', disposition: disposition })
      end
    end

    it 'holds a managed assessment when the documented Requests API is not deployed' do
      result = orchestrator.send(:run_project_assessment, trace: trace, project_ref: project_ref, request_ref: request_ref)

      expect(result).to include(success: false, status: :held, reason: :developer_status_unavailable,
                                project_ref: project_ref, request_ref: request_ref, request_revision: 1)
    end

    it 'recovers the original native root through its pure owner instead of invoking Requests' do
      digest = request_digest
      requests = Module.new
      requests.define_singleton_method(:read) do |project_ref:, request_ref:, **|
        {
          success:          true,
          status:           'task.pending',
          project_ref:      project_ref,
          request_ref:      request_ref,
          request_revision: 1,
          request_digest:   digest,
          scope_ref:        'scope-growth-1',
          root_task_id:     44
        }
      end
      stub_const('Legion::Extensions::Developer::Helpers::RequestStatus', requests)

      result = orchestrator.send(:run_project_assessment, trace: trace, project_ref: project_ref, request_ref: request_ref)

      expect(result).to include(success: true, status: :pending, project_ref: project_ref, request_ref: request_ref,
                                request_revision: 1, task_id: 44, operation_id: 'operation-growth-1')
    end

    it 'holds a mismatched native admission rather than accepting a different custody revision' do
      digest = request_digest
      requests = Module.new
      requests.define_singleton_method(:read) do |project_ref:, request_ref:, **|
        {
          success:          true,
          status:           'task.pending',
          project_ref:      project_ref,
          request_ref:      request_ref,
          request_revision: 2,
          request_digest:   digest,
          scope_ref:        'scope-growth-1',
          root_task_id:     44
        }
      end
      stub_const('Legion::Extensions::Developer::Helpers::RequestStatus', requests)

      result = orchestrator.send(:run_project_assessment, trace: trace, project_ref: project_ref, request_ref: request_ref)

      expect(result).to include(success: false, status: :held, reason: :developer_submission_mismatch)
    end
  end

  describe 'managed Developer status' do
    it 'reads the exact retained binding through the pure owner reader without submitting work' do
      digest = request_digest
      requests = Module.new
      requests.define_singleton_method(:read) do |project_ref:, request_ref:, **|
        {
          success:          true,
          status:           'pending',
          project_ref:      project_ref,
          request_ref:      request_ref,
          request_revision: 1,
          request_digest:   digest,
          scope_ref:        'scope-growth-1'
        }
      end
      stub_const('Legion::Extensions::Developer::Helpers::RequestStatus', requests)
      binding = original.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref).merge(operation_id: 'operation-growth-1')

      result = orchestrator.send(:managed_assessment_status, records: [{ original_request: binding }])

      expect(result).to include(success: true, status: :observed, count: 1)
      expect(result[:records].first).to include(success: true, status: 'pending', project_ref: project_ref, request_ref: request_ref,
                                                request_revision: 1, operation_id: 'operation-growth-1')
    end

    it 'does not infer status when the documented Requests API is unavailable' do
      binding = original.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref).merge(operation_id: 'operation-growth-1')

      result = orchestrator.send(:managed_assessment_status, records: [{ original_request: binding }])

      expect(result).to include(success: false, status: :held, reason: :developer_status_unavailable, count: 1, records: [])
    end

    it 'does not reinterpret a retained request from another native tenant as this tenant work' do
      reader = Module.new
      stub_const('Legion::Extensions::Developer::Helpers::RequestStatus', reader)
      expect(reader).not_to receive(:read)
      binding = original.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref).merge(
        operation_id: 'operation-growth-1', custody: { kind: 'fleet', tenant_id: 'different-fleet' }
      )

      result = orchestrator.send(:managed_assessment_status, records: [{ original_request: binding }])

      expect(result).to include(success: false, count: 1)
      expect(result[:records]).to contain_exactly(include(success: false, status: :held, reason: :project_custody_mismatch))
    end
  end
end
