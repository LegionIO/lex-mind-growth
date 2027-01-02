# frozen_string_literal: true

require 'legion/extensions/exec/settings'
require 'legion/extensions/exec/helpers/public_call'
require 'legion/extensions/mind_growth/helpers/retained_repair_use'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse, 'managed execution and native input evidence' do
  subject(:reader) { described_class.new }

  let(:identity) do
    { project_ref: 'use-project', request_ref: 'use-request', request_revision: 1, request_digest: 'a' * 64, scope_ref: 'use-scope' }
  end
  let(:context) { { tenant_id: 'use-tenant' } }
  let(:owner) { Module.new }
  let(:schema) { Module.new }
  let(:public_input) { Legion::JSON.dump({ siblings: [{ path: 'lib/source.rb', source: "module Source\n  def read = true\nend\n" }] }) }
  let(:manifest) do
    source = File.binread(File.expand_path('../../../../fixtures/native_codegen_context_0_2_33.rb', __dir__))
    entry = 'lib/legion/extensions/codegen/helpers/sibling_context.rb'
    document = { schema_version: 1, entries: [{ path: entry, role: 'source', mode: 0o644, bytes: source, byte_length: source.bytesize, sha256: sha(source) }],
                 dependencies: [], entry: entry, receiver: 'Legion::Extensions::Codegen::Helpers::SiblingContext',
                 method: 'sibling_api_contract', calling_convention: 'keyword' }
    document.merge(source_set_digest: Legion::Extensions::Exec::Helpers::SourceManifest.new(document: document).source_set_digest)
  end
  let(:descriptor) do
    isolation = Legion::Extensions::Exec.default_settings[:isolation]
    { manifest: manifest, runtime: Legion::Extensions::Exec::Helpers::IsolatedRuby.runtime,
      limits: isolation, source_set_digest: manifest[:source_set_digest],
      execution_limits: { timeout_seconds: isolation[:timeout_seconds], output_bytes: isolation[:output_bytes],
                          stderr_bytes: Legion::Extensions::Exec::Helpers::IsolatedProcess::STDERR_LIMIT,
                          cpu_seconds: isolation[:timeout_seconds].ceil, file_bytes: 1_048_576 } }
  end
  let(:envelope) do
    result = Legion::Extensions::Exec::Helpers::PublicCall.new.call_manifest(
      manifest: manifest, runtime: descriptor[:runtime], public_input: public_input, input_digest: sha(public_input), protected_paths: [File.realpath(Dir.pwd)]
    )
    raise 'native test producer did not execute' unless result[:success]

    result
  end
  let(:observation) { Legion::JSON.load(Legion::JSON.dump(envelope))[:observation] }
  let(:operations) do
    { observe:   { action: 'observe', input_ref: 'observe-input', effect_receipt_ref: 'observe-effect',
                    destination: { function_id: 101 }, next_stage: 'construct' },
      construct: { action: 'construct', input_ref: 'construct-input', effect_receipt_ref: 'construct-effect', destination: { function_id: 102 } } }
  end
  let(:producer_assignment) do
    identity.merge(schema: 1, operation_id: 'observe', action: 'observe', destination: operations[:observe][:destination],
                   public_input_ref: 'public-input', public_input_digest: sha(public_input))
  end
  let(:raw_ack) { { success: true, reference: 'raw-context', digest: observation[:raw_string_sha256], byte_length: observation[:output].bytesize } }
  let(:producer_ack) do
    { success: true, reference: 'observation', digest: sha(materials.fetch('observation')), byte_length: materials.fetch('observation').bytesize,
      context_output: raw_ack }
  end
  let(:producer_effect) { effect_for(operation: :observe, assignment: producer_assignment, acknowledgement: producer_ack, task_id: 401) }
  let(:item) do
    { label: 'selected-sibling-api', reference: raw_ack[:reference], digest: raw_ack[:digest], byte_length: raw_ack[:byte_length], role: 'context',
      lineage: { producer: 'Legion::Extensions::Developer::Build::Runners::Construction.observe', task_id: 401,
                 input_ref: 'public-input', input_digest: sha(public_input), output_ref: raw_ack[:reference], output_digest: raw_ack[:digest],
                 observation_ref: 'observation', observation_digest: sha(materials.fetch('observation')), raw_string_sha256: observation[:raw_string_sha256],
                 serialized_output_digest: observation[:output_digest], source_set_digest: observation[:source_set_digest],
                 implementation_digest: observation[:implementation_digest], execution_ref: observation.dig(:execution, :start_id) } }
  end
  let(:consumer_assignment) do
    identity.merge(schema: 1, operation_id: 'construct', action: 'construct', destination: operations[:construct][:destination],
                   predecessor_effect_ref: producer_effect[:receipt][:reference], predecessor_effect_digest: producer_effect[:receipt][:digest],
                   context: { schema: 1, items: [item] })
  end
  let(:consumption) do
    text = "header\n#{observation[:output]}\nfooter"
    { state: 'consumed', items: [item], effective_input: {
      request_id: 'technical-request', execution_id: 'technical-execution', attempt: 1, tool_round: 0, outcome: 'callable_completed',
      field: { path: ['messages', 0, 'content'], bytes: text.bytesize, sha256: sha(text), encoding: 'UTF-8' },
      ranges: [{ path: item[:label], sha256: item[:digest], length: item[:byte_length], final_start: "header\n".bytesize }]
    } }
  end
  let(:materials) { { 'observation' => Legion::JSON.dump(envelope), 'observe-input' => Legion::JSON.dump(producer_assignment) } }

  around do |example|
    Legion::Settings.with_overlay(extensions: { exec: Legion::Extensions::Exec.default_settings }) { example.run }
  end

  before do
    # The original project-custody and model-attempt receipts are inert test
    # records only. The producer below is real cold Exec; no model call occurs.
    stub_const('Legion::Extensions::Developer', Module.new)
    stub_const('Legion::Extensions::Developer::Helpers', Module.new)
    stub_const('Legion::Extensions::Developer::Helpers::ProjectSchema', schema)
    allow(schema).to receive(:bytes) { |value:| Legion::JSON.dump(Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical(value)) }
    allow(schema).to receive(:digest) { |bytes:| sha(bytes) }
    custody = { success: true, original: identity.merge(request: { operations: operations }), owner: owner, task_context: context, custody: :fleet }
    allow(reader).to receive(:resolve_project_custody).with(project_ref: 'use-project', request_ref: 'use-request').and_return(custody)
    allow(reader).to receive(:selected_use_descriptor).and_return(descriptor)
    allow(owner).to receive(:read_material) do |reference:, digest:, task_context:, **|
      expect(task_context).to eq(context)
      bytes = materials[reference]
      bytes && sha(bytes) == digest ? { success: true, material: bytes } : { success: false, reason: :unavailable }
    end
    allow(owner).to receive(:effect) do |operation_id:, task_context:, **|
      expect(task_context).to eq(context)
      operation_id == 'observe' ? producer_effect : { success: true, state: :absent }
    end
  end

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  def effect_for(operation:, assignment:, acknowledgement:, task_id:)
    declaration = operations.fetch(operation)
    payload = { schema: 1, action: declaration[:action], destination: declaration[:destination],
                request: identity.slice(:project_ref, :request_ref, :request_revision, :request_digest).merge(tenant_id: context[:tenant_id]),
                input: { reference: declaration[:input_ref], digest: sha(Legion::JSON.dump(assignment)) },
                effect: { task_id: task_id }, observed_result: acknowledgement }
    { success: true, state: :completed, receipt: { reference: declaration[:effect_receipt_ref], digest: sha(schema.bytes(value: payload)), payload: payload } }
  end

  def read_use
    reader.project_use(project_ref: 'use-project', request_ref: 'use-request', operation_id: 'observe',
                       receipt_ref: 'observation', receipt_digest: sha(materials.fetch('observation')))
  end

  def install_consumer
    context_receipt = identity.merge(schema: 1, claim: 'consumed_context', operation_id: 'construct', consumption: consumption)
    materials['consumed-context'] = Legion::JSON.dump(context_receipt)
    candidate = identity.merge(schema: 1, claim: 'project_candidate', consumed_context_ref: 'consumed-context',
                               consumed_context_digest: sha(materials.fetch('consumed-context')))
    materials['candidate'] = Legion::JSON.dump(candidate)
    materials['construct-input'] = Legion::JSON.dump(consumer_assignment)
    acknowledgement = { success: true, reference: 'candidate', digest: sha(materials.fetch('candidate')) }
    consumer = effect_for(operation: :construct, assignment: consumer_assignment, acknowledgement: acknowledgement, task_id: 402)
    allow(owner).to receive(:effect) { |operation_id:, **| operation_id == 'observe' ? producer_effect : consumer }
  end

  it 'authenticates actual cold producer bytes without starting a consumer or claiming provider use' do
    result = read_use

    expect(result).to include(success: true, use_state: :executed, reason: :consumer_pending,
                              invocation_ref: observation.dig(:execution, :start_id), raw_string_sha256: observation[:raw_string_sha256])
    expect(result).not_to have_key(:consumed_digest)
  end

  it 'refuses changed observation data even when its material reference remains the same' do
    producer_effect
    changed = Legion::JSON.load(materials.fetch('observation'))
    changed[:observation][:raw_string_sha256] = 'f' * 64
    materials['observation'] = Legion::JSON.dump(changed)

    expect(read_use).to include(success: false, use_state: :unknown, reason: :producer_receipt_mismatch)
  end

  it 'keeps matched callable evidence below consumed when positive submission/conformance is absent' do
    install_consumer

    expect(read_use).to include(success: true, use_state: :executed, reason: :native_input_match_submission_unknown,
                                consumer_receipt_ref: 'consumed-context')
    expect(read_use).not_to have_key(:consumed_digest)
  end

  it 'does not credit a cached reply as a fresh submission' do
    consumption[:effective_input][:outcome] = 'cache_replay'
    install_consumer

    expect(read_use).to include(success: true, use_state: :executed, reason: :cache_replay_no_fresh_use)
    expect(read_use).not_to have_key(:consumed_digest)
  end

  it 'does not attribute identical context bytes from a different producer' do
    item[:lineage][:producer] = 'another producer'
    install_consumer

    expect(read_use).to include(success: true, use_state: :executed, reason: :consumer_context_unverified)
    expect(read_use).not_to have_key(:consumed_digest)
  end
end
