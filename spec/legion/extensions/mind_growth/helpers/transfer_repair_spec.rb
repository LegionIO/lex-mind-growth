# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'
require 'spec_helper'
require 'legion/extensions/mind_growth/helpers/transfer_repair'
RSpec.describe Legion::Extensions::MindGrowth::Helpers::TransferRepair do
  subject(:repair) { described_class.new(root: root) }

  let(:root) { File.realpath(Dir.mktmpdir('mind-growth-transfer-repair')) }
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:baseline) { { kind: 'comparison_baseline', id: 'c' * 64, case_id: 'c07', parent: parent } }
  let(:control) { { case_id: 'c07', method: 'call' } }
  let(:implementation) { { kind: 'unchanged', arm_id: 'arm-one', parent: parent } }
  let(:store_class) { Legion::Extensions::Eval::Helpers::ComparisonStore }
  let(:codec) { Legion::Extensions::Eval::Helpers::ComparisonCodec }
  let(:arm_store) { File.join(root, 'comparison-arms', 'arm-one') }
  let(:sha) { ->(v) { Digest::SHA256.hexdigest(v) } }
  let(:slot_key) { codec.digest(value: { arm_id: 'arm-one', case_id: 'c07' }) }
  let(:names) do
    { admission:  "transfer-attempt-#{slot_key}.json",
      invocation: "transfer-invocation-#{slot_key}.json",
      proposal:   "transfer-#{slot_key}.json" }
  end

  after { FileUtils.remove_entry(root) if File.directory?(root) }

  it 'rejects an implementation from another arm before opening the model route' do
    allow(repair).to receive(:valid_slot?).and_return(true)
    result = repair.advance(plan_id: 'plan', arm_id: 'arm-one', case_id: 'c07', parent: parent,
                            baseline: baseline, implementation: implementation.merge(arm_id: 'arm-two'),
                            control: control, store: File.join(root, 'comparison-arms', 'arm-one'))

    expect(result).to include(success: false, status: :held, reason: :invalid_transfer_pins)
  end

  it 'does not issue a second attempt after a terminal arm record exists' do
    allow(repair).to receive(:arm_path).with('arm-one').and_return(arm_store)
    archive = instance_double(store_class)
    allow(store_class).to receive(:new).and_return(archive)
    allow(archive).to receive(:synchronize).and_yield
    allow(archive).to receive(:exists?).and_return(true)
    allow(repair).to receive_messages(
      valid_slot?:  true,
      authenticate: {
        baseline:              { source: 'source', raw_source_sha256: '0' * 64 },
        implementation_sha256: '0' * 64
      },
      restore:      { success: false, status: :held, reason: :invalid_transfer_response }
    )
    expect(repair).not_to receive(:generate)
    expect(Legion::Extensions::MindGrowth::Helpers::SuccessorSettings).not_to receive(:pinned_generation_supported?)

    result = repair.advance(plan_id: 'plan', arm_id: 'arm-one', case_id: 'c07', parent: parent,
                            baseline: baseline, implementation: implementation, control: control, store: arm_store)

    expect(result).to include(success: false, reason: :invalid_transfer_response)
  end

  it 'holds unsupported pinned generation before constructing input or claiming an attempt' do
    route = { provider: 'vllm', instance: 'native-control', model: 'fixed-model' }
    allow(repair).to receive_messages(valid_slot?: true, authenticate: { implementation_sha256: '0' * 64 }, request_options: route)
    expect(Legion::Extensions::MindGrowth::Helpers::SuccessorSettings).to receive(:pinned_generation_supported?).with(route: route).and_return(false)
    expect(repair).not_to receive(:public_input)
    expect(repair).not_to receive(:llm_structured)

    result = repair.advance(plan_id: 'plan', arm_id: 'arm-one', case_id: 'c07', parent: parent,
                            baseline: baseline, implementation: implementation, control: control, store: arm_store)

    expect(result).to include(success: false, status: :unassessed, reason: :native_generation_controls_unsupported)
    expect(File).not_to exist(File.join(arm_store, names[:admission]))
  end

  context 'with transfer interruption recovery' do
    let(:common_pins) { { limits: { input_bytes: 65_536 } } }
    let(:auth_baseline) do
      { source: "def call\n  nil\nend\n", raw_source_sha256: sha.call("def call\n  nil\nend\n"),
        reset_sha256: 'r' * 64, common_pins: common_pins, case_id: 'c07', id: 'c' * 64,
        contract: { method: 'call' }, path: 'source.rb' }
    end
    let(:context) do
      { baseline: auth_baseline, source: 'candidate-source', implementation_sha256: sha.call('candidate-source') }
    end
    let(:policy) do
      { options: {}, output_tokens: 65_536, output_bytes: 1_048_576, input_bytes: 65_536 }
    end
    let(:call_id) { 'abc123def456abc123ef' }
    let(:started_at) { (Time.now.utc - 5).iso8601(6) }
    let(:observed_at) { Time.now.utc.iso8601(6) }
    let(:input_text) { 'repair this method body' }
    let(:mechanism) { { pid: 42, implementation_sha256: sha.call('candidate-source'), input_sha256: sha.call(input_text) } }
    let(:request) do
      { arm_id: 'arm-one', case_id: 'c07', parent: parent, baseline: baseline,
        plan_id: 'plan', implementation: implementation, control: control, store: arm_store }
    end
    let(:admission_payload) do
      { schema_version: 2, request: request, input: input_text, input_sha256: sha.call(input_text),
        mechanism: mechanism, implementation_sha256: sha.call('candidate-source'),
        policy: policy, job_ref: { pid: 999, id: call_id },
        call_id: call_id, started_at: started_at }
    end
    let(:raw_body) { Legion::JSON.dump({ body: "    true\n" }) }
    let(:invocation_payload) do
      { request_id: 'req-001', metadata: { request_id: 'req-001', stop: { reason: 'end_turn' },
                                            routing: {}, output_limit: { requested_max_tokens: 65_536, effective_max_tokens: 65_536 },
                                            tokens: { input: 100, output: 25 } },
        raw: raw_body, raw_sha256: sha.call(raw_body), call_id: call_id,
        admission_sha256: codec.digest(value: admission_payload),
        valid: true, data: { body: "    true\n" },
        observed_at: observed_at }
    end

    let(:archive) { instance_double(store_class) }

    before do
      allow(repair).to receive_messages(valid_slot?: true, arm_path: arm_store)
      allow(repair).to receive(:authenticate).and_return(context)
      allow(store_class).to receive(:new).and_return(archive)
      allow(archive).to receive(:synchronize).and_yield

      canary_limits = { output_tokens: 65_536, output_bytes: 1_048_576 }
      allow(repair).to receive(:settings).and_return(
        canary_limits: canary_limits, local_verification: { repair: {} }
      )
    end

    it 'releases the archive lock before inference and keeps a concurrent or interrupted transfer unassessed' do
      allow(store_class).to receive(:new).and_call_original
      allow(repair).to receive(:public_input).and_return(input: input_text, mechanism: mechanism)
      allow(repair).to receive(:llm_structured) do
        store = store_class.new(root: arm_store, bytes: 4_194_304)
        expect(store.synchronize(timeout: 0) { true }).to be(true)
        expect(repair.advance(**request)).to include(status: :unassessed, reason: :transfer_repair_incomplete)
        raise SystemExit, 1
      end

      expect { repair.advance(**request) }.to raise_error(SystemExit)
      expect(repair.advance(**request)).to include(status: :unassessed, reason: :transfer_repair_incomplete)
      expect(repair).to have_received(:llm_structured).once
    end

    it 'returns unassessed for admission-only interrupted evidence without a second dispatch' do
      allow(archive).to receive(:exists?).with(name: names[:admission]).and_return(true)
      allow(archive).to receive(:exists?).with(name: names[:invocation]).and_return(false)
      allow(archive).to receive(:exists?).with(name: names[:proposal]).and_return(false)
      expect(repair).not_to receive(:llm_structured)

      result = repair.advance(plan_id: 'plan', arm_id: 'arm-one', case_id: 'c07', parent: parent,
                              baseline: baseline, implementation: implementation, control: control, store: arm_store)

      expect(result).to include(success: false, status: :unassessed, reason: :transfer_repair_incomplete)
    end

    it 'returns unassessed when proposal exists but invocation record is missing' do
      allow(archive).to receive(:exists?).with(name: names[:admission]).and_return(true)
      allow(archive).to receive(:exists?).with(name: names[:invocation]).and_return(false)
      allow(archive).to receive(:exists?).with(name: names[:proposal]).and_return(true)
      allow(archive).to receive(:read).with(name: names[:proposal]).and_return(
        payload: { status: 'proposed', request: request }, record_sha256: 'x' * 64
      )

      result = repair.advance(plan_id: 'plan', arm_id: 'arm-one', case_id: 'c07', parent: parent,
                              baseline: baseline, implementation: implementation, control: control, store: arm_store)

      expect(result).to include(success: false, status: :unassessed, reason: :transfer_repair_incomplete)
    end

    it 'preserves a rejected proposal without redispatch or status change' do
      allow(archive).to receive(:exists?).and_return(true)
      allow(archive).to receive(:read).with(name: names[:proposal]).and_return(
        payload:       { status: 'rejected', kind: 'native_growth_transfer_repair',
                   reason: 'invalid_transfer_response', request: request },
        record_sha256: 'x' * 64
      )
      expect(repair).not_to receive(:llm_structured)

      result = repair.advance(plan_id: 'plan', arm_id: 'arm-one', case_id: 'c07', parent: parent,
                              baseline: baseline, implementation: implementation, control: control, store: arm_store)

      expect(result).to include(success: false, status: :held, reason: :invalid_transfer_response)
    end

    it 'returns unassessed when proposal request does not match current request' do
      wrong_request = request.merge(plan_id: 'different-plan')
      allow(archive).to receive(:exists?).and_return(true)
      allow(archive).to receive(:read).with(name: names[:proposal]).and_return(
        payload: { status: 'proposed', request: wrong_request }, record_sha256: 'x' * 64
      )

      result = repair.advance(plan_id: 'plan', arm_id: 'arm-one', case_id: 'c07', parent: parent,
                              baseline: baseline, implementation: implementation, control: control, store: arm_store)

      expect(result).to include(success: false, status: :unassessed, reason: :invalid_transfer_archive)
    end

    it 'recovers interrupted publication from saved invocation without a second dispatch' do
      allow(store_class).to receive(:new).and_call_original
      store = store_class.new(root: arm_store, bytes: 4_194_304)
      store.write(name: names[:admission], payload: admission_payload)
      store.write(name: names[:invocation], payload: invocation_payload)
      allow(repair.instance_variable_get(:@input)).to receive(:valid?).and_return(true)

      expect(repair).not_to receive(:llm_structured)

      result = repair.advance(plan_id: 'plan', arm_id: 'arm-one', case_id: 'c07', parent: parent,
                              baseline: baseline, implementation: implementation, control: control, store: arm_store)

      expect(result).to include(success: true, store: arm_store)
      saved = store.read(name: names[:proposal]).fetch(:payload)
      expect(saved.fetch(:source)).to eq("def call\n  true\nend\n")
      expect(saved.dig(:proof, :request_id)).to eq('req-001')
      expect(saved.dig(:proof, :job_ref)).to eq(admission_payload[:job_ref])
      expect(repair.read(reference: result.fetch(:reference))).to include(source: saved[:source])
    end

    it 'returns unassessed for old schema_version admissions during invocation recovery' do
      old_admission = admission_payload.except(:schema_version).merge(schema_version: 1)
      allow(archive).to receive(:exists?).with(name: names[:admission]).and_return(true)
      allow(archive).to receive(:exists?).with(name: names[:invocation]).and_return(true)
      allow(archive).to receive(:exists?).with(name: names[:proposal]).and_return(false)
      allow(archive).to receive(:read).with(name: names[:admission]).and_return(
        payload: old_admission, id: sha.call('adm'), record_sha256: sha.call('adm-rec')
      )
      allow(archive).to receive(:read).with(name: names[:invocation]).and_return(
        payload: invocation_payload, id: sha.call('inv'), record_sha256: sha.call('inv-rec')
      )

      result = repair.advance(plan_id: 'plan', arm_id: 'arm-one', case_id: 'c07', parent: parent,
                              baseline: baseline, implementation: implementation, control: control, store: arm_store)

      expect(result).to include(success: false, status: :unassessed, reason: :invalid_transfer_archive)
    end

    it 'returns unassessed when invocation call_id does not match admission' do
      mismatched_invocation = invocation_payload.merge(call_id: 'wrong-call-id')
      allow(archive).to receive(:exists?).with(name: names[:admission]).and_return(true)
      allow(archive).to receive(:exists?).with(name: names[:invocation]).and_return(true)
      allow(archive).to receive(:exists?).with(name: names[:proposal]).and_return(false)
      allow(archive).to receive(:read).with(name: names[:admission]).and_return(
        payload: admission_payload, id: sha.call('adm'), record_sha256: sha.call('adm-rec')
      )
      allow(archive).to receive(:read).with(name: names[:invocation]).and_return(
        payload: mismatched_invocation, id: sha.call('inv'), record_sha256: sha.call('inv-rec')
      )
      allow(repair.instance_variable_get(:@input)).to receive(:valid?).and_return(true)

      result = repair.advance(plan_id: 'plan', arm_id: 'arm-one', case_id: 'c07', parent: parent,
                              baseline: baseline, implementation: implementation, control: control, store: arm_store)

      expect(result).to include(success: false, status: :unassessed, reason: :invalid_transfer_archive)
    end
  end

  it 'preserves Ruby backreferences in the body accepted by the real scoped editor' do
    source = "def call(value)\n  value.strip\nend\n"
    body = 'value.gsub(/(a)/, %q{\\1-\\&})'
    context = { baseline: { source: source, path: 'source.rb', contract: { method: 'call' } } }
    materialized = repair.send(:materialized_source, context: context, request: { control: control }, body: body)
    expect(materialized.fetch(:source)).to eq("def call(value)\n  #{body}\nend\n")
  end
end
