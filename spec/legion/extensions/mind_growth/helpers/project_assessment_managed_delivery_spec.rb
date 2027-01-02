# frozen_string_literal: true

require 'tmpdir'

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

  describe 'existing local observation wake' do
    let(:binding) do
      original.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref).merge(
        operation_id: 'operation-growth-1', custody: { kind: 'fleet', tenant_id: fleet_context[:tenant_id] }
      )
    end

    around do |example|
      Dir.mktmpdir('growth-owner-observation-', Etc.systmpdir) do |root|
        directory = File.join(root, 'contract-preparation')
        FileUtils.mkdir_p(directory)
        File.write(File.join(directory, "#{'a' * 16}-#{'b' * 64}.json"), 'wake hint, not authority')
        Legion::Settings.with_overlay(extensions: { mind_growth: { base_path: root, autonomous_build: false } }) { example.run }
      end
    end

    before do
      expect(Legion::LLM).not_to receive(:chat)
      expect(orchestrator).not_to receive(:submit_managed_request)
      expect(Legion::Extensions::MindGrowth::Runners::Analyzer).not_to receive(:recommend_priorities)
      allow(orchestrator).to receive(:retained_assessment_status).and_return(success: true, records: [{ original_request: binding }])
    end

    it 'reads the original request through its current owner without construction providers or new work' do
      hide_const('Legion::Extensions::Codegen') if defined?(Legion::Extensions::Codegen)
      hide_const('Legion::Extensions::Exec') if defined?(Legion::Extensions::Exec)
      reader = Module.new
      stub_const('Legion::Extensions::Developer::Helpers::RequestStatus', reader)
      expect(reader).to receive(:read).with(project_ref: project_ref, request_ref: request_ref, task_context: fleet_context).and_return(
        original.except(:request).merge(status: 'task.pending', root_task_id: 44)
      )

      result = orchestrator.run_growth_cycle

      expect(result).to include(success: true, status: :recorded)
      expect(result.dig(:managed_requests, :records)).to contain_exactly(include(status: 'task.pending', root_task_id: 44))
    end

    it 'holds an unavailable owner instead of opening a legacy attempt' do
      result = orchestrator.run_growth_cycle
      expect(result).to include(success: false, status: :held)
      expect(result[:managed_requests]).to include(reason: :developer_status_unavailable)
    end

    it 'preserves a negative terminal receipt as read evidence without importing or selecting it' do
      reader = Module.new
      stub_const('Legion::Extensions::Developer::Helpers::RequestStatus', reader)
      expect(reader).to receive(:read).and_return(original.except(:request).merge(status: 'task.completed', outcome: 'declined', reason: :original_loss))
      expect(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).not_to receive(:new)
      expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).not_to receive(:new)
      result = orchestrator.run_growth_cycle
      expect(result.dig(:managed_requests, :records)).to contain_exactly(include(status: 'task.completed', outcome: 'declined', reason: :original_loss))
    end

    it 'rechecks local enablement before reopening retained custody' do
      expect(orchestrator).not_to receive(:retained_assessment_status)
      Legion::Settings.with_overlay(extensions: { mind_growth: { enabled: false } }) do
        expect(orchestrator.run_growth_cycle).to include(success: false, error: :disabled)
      end
    end

    it 'rechecks shutdown before reopening any retained request' do
      expect(orchestrator).not_to receive(:retained_assessment_status)
      Legion::Settings.with_overlay(client: { shutting_down: true }) do
        result = orchestrator.run_growth_cycle
        expect(result).to include(success: false)
        expect(result.dig(:trace, :failure_reason)).to eq(:shutting_down)
      end
    end

    it 'keeps unreadable evidence held without falling through to proposals' do
      allow(orchestrator).to receive(:retained_assessment_status).and_return(success: false, reason: :evidence_unavailable, records: [])
      result = orchestrator.run_growth_cycle
      expect(result).to include(success: false)
      expect(result.dig(:trace, :failure_reason)).to eq(:evidence_unavailable)
    end

    it 'does not turn an empty native binding set into new work' do
      allow(orchestrator).to receive(:retained_assessment_status).and_return(success: true, records: [])
      result = orchestrator.run_growth_cycle
      expect(result).to include(success: true, status: :recorded)
      expect(result[:managed_requests]).to include(status: :empty, count: 0)
    end

    it 'preserves the explicit independent inventory path' do
      expect(orchestrator).not_to receive(:retained_assessment_status)
      allow(orchestrator).to receive(:current_growth_source).and_return(status: :baseline)
      expect(orchestrator).to receive(:run_cycle_request).with(hash_including(existing_extensions: [])).and_return(
        success: false, status: :held, reason: :independent_inventory_control
      )
      expect(orchestrator.run_growth_cycle(existing_extensions: [])).to include(reason: :independent_inventory_control)
    end
  end

  # Controller contract checks use the existing owner boundary doubles.
  # Genuine qualification evidence belongs to the retained native chain fixture.
  describe 'the existing native entry for an admitted project' do
    let(:original) do
      super().merge(request: { initial_assignment: { operation_id: 'result-original' }, materials: [],
                              operations: { 'result-original' => { action: 'result' } } })
    end
    let(:native_status) do
      original.except(:request).merge(status: 'task.completed', operation_id: 'result-original', root_task_id: 44,
                                      receipt_ref: 'original-result', receipt_digest: 'c' * 64, outcome: 'declined',
                                      result: { outcome: 'declined' }, effect: { reference: 'original-effect' })
    end
    let(:status_reader) { Module.new }

    before do
      stub_const('Legion::Extensions::Developer::Helpers::RequestStatus', status_reader)
      allow(status_reader).to receive(:read).and_return(native_status)
      expect(orchestrator).not_to receive(:project_technical_need)
      expect(orchestrator).not_to receive(:prepare_growth_candidates)
      expect(orchestrator).not_to receive(:submit_managed_request)
      expect(Legion::LLM).not_to receive(:chat)
    end

    it 'reads the original completed receipt without requiring another technical need' do
      result = orchestrator.run_growth_cycle(project_ref: project_ref, request_ref: request_ref)

      expect(status_reader).to have_received(:read).with(project_ref: project_ref, request_ref: request_ref, task_context: fleet_context)
      expect(result).to include(success: true, status: :recorded, operation_id: 'result-original', task_id: 44,
                                outcome: 'declined', result: native_status[:result], effect: native_status[:effect])
      expect(result).not_to have_key(:verification)
    end

    it 'keeps an admitted acknowledgment pending without importing a qualification' do
      native_status[:status] = 'task.pending'
      native_status.delete(:operation_id)
      expect(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).not_to receive(:new)

      result = orchestrator.run_growth_cycle(project_ref: project_ref, request_ref: request_ref)
      expect(result).to include(success: true, status: :pending, task_id: 44, operation_id: 'result-original')
    end

    it 'preserves original owner refusal instead of opening another intake' do
      allow(status_reader).to receive(:read).and_return(success: false, reason: :withdrawn_request)
      expect(orchestrator).not_to receive(:run_contract_intake)
      expect(orchestrator.run_growth_cycle(project_ref: project_ref, request_ref: request_ref)).to include(success: false, error: :withdrawn_request)
    end

    it 'holds a changed revision without treating a receipt as new intake' do
      native_status[:request_revision] = 2
      expect(orchestrator).not_to receive(:run_contract_intake)
      expect(orchestrator.run_growth_cycle(project_ref: project_ref, request_ref: request_ref)).to include(success: false, error: :developer_status_mismatch)
    end

    it 'does not invent a terminal operation from the initial assignment' do
      native_status.delete(:operation_id)
      expect(orchestrator).not_to receive(:run_contract_intake)
      expect(orchestrator.run_growth_cycle(project_ref: project_ref, request_ref: request_ref)).to include(success: false, error: :developer_status_mismatch)
    end

    it 'preserves original intake for an unadmitted request' do
      allow(status_reader).to receive(:read).and_return(success: false, reason: :submission_unavailable)
      expect(orchestrator).to receive(:run_contract_intake).with(hash_including(project_ref: project_ref, request_ref: request_ref)).and_return(
        success: false, status: :held, reason: :original_intake_control
      )
      expect(orchestrator.run_growth_cycle(project_ref: project_ref, request_ref: request_ref)).to include(reason: :original_intake_control)
    end

    it 'preserves the actual bound Growth roots normal handoff path' do
      binding = { root_function_id: 241 }
      native_status.merge!(status: 'task.pending', entry_binding: binding)
      context = fleet_context.merge(task_id: 44, function_id: 241, entry_binding: binding)
      expect(orchestrator).to receive(:run_contract_intake).and_return(success: false, status: :held, reason: :original_handoff_control)

      context_api.with_task_context(context) do
        expect(orchestrator.run_growth_cycle(project_ref: project_ref, request_ref: request_ref)).to include(reason: :original_handoff_control)
      end
    end
  end
end
