# frozen_string_literal: true

require 'tmpdir'
require 'json_schemer'
require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/eval'
require 'legion/extensions/mind_growth/helpers/candidate_repair'
require 'legion/extensions/mind_growth/helpers/successor_worker'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateRepair do
  let(:repair) { described_class.new }
  let(:identity) { { kind: 'evaluation', id: 'a' * 64 } }
  let(:path) { 'input.rb' }
  let(:statement) { 'data = input' }
  let(:source) { "module RepairInput\n  def self.call(input)\n    #{statement}\n    data\n  end\nend\n" }
  let(:scope) do
    { path: path, source_sha256: Digest::SHA256.hexdigest(source), task: 'Satisfy the frozen public task.',
      statements: [{ method: 'call', line: 3, sha256: Digest::SHA256.hexdigest(statement) }] }
  end
  let(:policy) do
    { enabled: true, scope: scope, provider: nil, instance: nil, model: nil, seed: nil, temperature: nil, top_p: nil }
  end
  let(:request) { { mode: 'baseline', trial_id: 'unit-repair', run_id: 'one', path: path } }
  let(:review_policy) do
    Legion::JSON.load(Legion::JSON.dump({ validation: Legion::Settings.dig(:codegen, :self_generate, :validation),
                                          review:     Legion::Settings.dig(:extensions, :eval, :review) || {} }))
  end
  let(:edit) { { path: path, before: statement, after: 'data = input.to_s' } }
  let(:rejected_reference) { { kind: 'verification', id: 'e' * 64, record_sha256: 'f' * 64 } }
  let(:history_projection) { { source: 'independent_rejected_repair', reference: rejected_reference, outcome: { stage: 'specs', verdict: 'revise' } } }
  let(:history_metadata) { rejected_reference.merge(projection_sha256: Digest::SHA256.hexdigest(Legion::JSON.dump(history_projection))) }
  let(:task_excerpt) { source.lines[1..4].join.chomp }
  let(:task_grant) do
    { path: path, source_sha256: Digest::SHA256.hexdigest(source), selector: scope[:statements].first,
      span: { first_line: 2, last_line: 5 }, excerpt_sha256: Digest::SHA256.hexdigest(task_excerpt) }
  end
  let(:task_projection) { task_grant.merge(excerpt: task_excerpt) }
  let(:task_metadata) { task_grant.merge(projection_sha256: Digest::SHA256.hexdigest(Legion::JSON.dump(task_projection))) }
  let(:selected_reference) { { worker_id: 'source-worker', generation_id: '1' * 64, selection_id: '2' * 64, manifest_sha256: '3' * 64 } }
  let(:selected_metadata) do
    { reference: selected_reference, feature_set: 'mind_growth_context_v1', source_set_sha256: '4' * 64,
      source_digests: { path => Digest::SHA256.hexdigest(source) }, authorities: {} }
  end
  let(:reply) do
    { valid: true, data: { edits: [edit] }, raw: Legion::JSON.dump({ edits: [edit] }),
      metadata: { request_id: 'unit-native-request', routing: { provider: 'unit-provider', instance: nil, model: 'unit-model' },
                  output_limit: { requested_max_tokens: 8192, effective_max_tokens: 8192 }, stop: { reason: 'end_turn' }, tokens: { output: 32 } } }
  end

  around do |example|
    Dir.mktmpdir('native-repair', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      settings = { enabled: true, autonomous_build: true, base_path: @root, canary_limits: { max_revisions: 1, output_tokens: 8192 },
                   local_verification: { enabled: true, request: request, repair: policy } }
      Legion::Settings.with_overlay(extensions: { mind_growth: settings }) { example.run }
    end
  end

  before do
    editor = Class.new { include Legion::Extensions::Codegen::Helpers::StatementEditor }
    stub_const('Legion::Extensions::Codegen::Client', editor)
    allow(repair).to receive_messages(llm_connected?: true, llm_structured: reply)
    reader = double('unit authenticated execution reader')
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(reader)
    allow(reader).to receive(:execution_evidence) do
      limits = Legion::Settings[:extensions][:mind_growth][:canary_limits]
      { kind: 'evaluation', id: identity[:id], record_sha256: 'd' * 64, sources: { path => source }, request: request, scope: { objective: scope[:task] },
        limits: limits, repair: policy, review_policy: review_policy, approved: false, counts: { examples: 3, failures: 1, pending: 0 },
        execution: { stages: { specs: { passed: false, exit_code: 1, evidence: { examples: [{ id: 'b' * 64, status: 'failed' }] } } } } }
    end
  end

  it 'releases the admission lock before inference and preserves an uncertain original attempt without redispatch' do
    allow(repair).to receive(:llm_structured) do
      marker = File.join(@root, "repair-attempt-#{identity[:id]}.json")
      File.open(marker, File::RDONLY | File::NOFOLLOW) do |file|
        expect(file.flock(File::LOCK_EX | File::LOCK_NB)).to be_truthy
      end
      expect(described_class.new.advance(parent: identity)).to include(reason: :repair_already_attempted)
      raise SystemExit, 1
    end

    expect { repair.advance(parent: identity) }.to raise_error(SystemExit)
    expect(described_class.new.advance(parent: identity)).to include(reason: :repair_already_attempted)
    expect(repair).to have_received(:llm_structured).once
  end

  it 'admits one normal-default model request and preserves an inert child across replay' do
    inputs = []
    trace = TracePoint.new(:return) do |event|
      inputs << event.return_value if event.defined_class == Legion::Extensions::MindGrowth::Helpers::Canary && event.method_id == :request_input
    end
    first = nil
    trace.enable { first = repair.advance(parent: identity) }
    expect(first).to include(success: true, status: :revision_generated, approved: false, qualified: false, parent: identity)
    seen = nil
    expect(repair).to have_received(:llm_structured) { |**keywords| seen = keywords }
    expect(seen).to include(maximum_attempts: 1, max_tokens: 8192, tools: [], include_metadata: true)
    expect(seen[:messages].first[:content]).to eq(inputs.last)
    saved = Legion::JSON.load(File.read(File.join(@root, first[:artifact])))
    expect(saved[:binding][:instructions_sha256]).to eq(Digest::SHA256.hexdigest(seen[:system]))
    expect(saved[:binding]).not_to have_key(:rejected_history)
    expect(saved[:binding]).not_to have_key(:task_context)
    expect(saved[:binding]).not_to have_key(:selected_baseline)
    expect(seen.keys & %i[provider instance model tier thinking seed temperature top_p]).to be_empty
    expect(Dir.glob(File.join(@root, '*.rb'))).to be_empty

    expect(Legion::Extensions::MindGrowth::Helpers::SuccessorSettings).not_to receive(:pinned_generation_supported?)
    checked = repair.proposal(parent: identity, generation_id: first[:generation_id])
    expect(checked).to include(success: true, status: :revision_ready, artifact_sha256: match(/\A[a-f0-9]{64}\z/))

    resumed = repair.advance(parent: identity)
    expect(resumed).to include(success: true, status: :revision_ready)
    expect(resumed.dig(:generation, :candidate_sources).values.first).to include('data = input.to_s')
    expect(repair).to have_received(:llm_structured).once
  end

  context 'with an explicitly pinned generation route' do
    let(:route) { { provider: 'vllm', instance: 'native-control', model: 'fixed-model' } }
    let(:policy) { super().merge(route) }

    it 'holds unsupported native controls before creating an attempt or calling the model' do
      expect(Legion::Extensions::MindGrowth::Helpers::SuccessorSettings).to receive(:pinned_generation_supported?).with(route: route).and_return(false)
      expect(repair).not_to receive(:llm_connected?)
      expect(repair).not_to receive(:llm_structured)

      expect(repair.advance(parent: identity)).to include(
        success: false, status: :held, reason: :native_generation_controls_unsupported, assessment_status: :unassessed
      )
      expect(File).not_to exist(File.join(@root, "repair-attempt-#{identity[:id]}.json"))
      expect(File).not_to exist(File.join(@root, "repair-#{identity[:id]}.json"))
    end
  end

  it 'constrains the response to the selected statement, not the indented line in the method excerpt' do
    request.merge!(source_layout: 'canonical', task_context: task_grant)
    expect(repair.advance(parent: identity)).to include(status: :revision_generated)
    expect(repair).to have_received(:llm_structured) do |**arguments|
      document = Legion::JSON.load(arguments.fetch(:messages).first.fetch(:content))
      indented = document.dig(:evidence, :task_context, :excerpt).lines.fetch(1).chomp
      # JSON Schema uses ECMA-262 anchors. Ruby's ^ and $ would accept one
      # matching line of a multiline replacement instead of the whole value.
      schema = JSONSchemer.schema(arguments.dig(:schema, :schema), regexp_resolver: 'ecma')
      expect(schema.valid?({ edits: [edit] })).to be(true)
      expect(schema.valid?({ edits: [edit.merge(before: indented)] })).to be(false)
      expect(schema.valid?({ edits: [edit.merge(before: 'data')] })).to be(false)
      expect(schema.valid?({ edits: [edit, edit] })).to be(false)
      ['  data = input', 'data = input ', "data = input\ndata", "data = input\r", "data = input\n"].each do |replacement|
        expect(schema.valid?({ edits: [edit.merge(after: replacement)] })).to be(false), replacement.inspect
      end
    end
  end

  it 'records a truncated native response without another attempt' do
    reply[:metadata][:stop][:reason] = 'max_tokens'
    expect(repair.advance(parent: identity)).to include(success: false, reason: :invalid_native_receipt)
    expect(repair.advance(parent: identity)).to include(success: false)
    expect(repair).to have_received(:llm_structured).once
  end

  it 'passes the neutral authorized API declaration through the actual model system input' do
    scope[:local_context] = { span: { first_line: 2, last_line: 5 }, structural_symbol_keys: false }
    expect(repair.advance(parent: identity)).to include(success: true, status: :revision_generated)
    expect(repair).to have_received(:llm_structured) do |**keywords|
      expect(keywords[:system]).to include('deeply frozen Ruby Hash with Symbol keys', '@permitted_local_context', 'input_byte_limit: Integer')
      expect(keywords[:system]).not_to include(source, statement, scope[:task])
    end
  end

  it 'prepares the actual input without a provider, reservation, proposal or filesystem change' do
    inputs = []
    systems = []
    trace = TracePoint.new(:return) do |event|
      inputs << event.return_value if event.defined_class == Legion::Extensions::MindGrowth::Helpers::Canary && event.method_id == :request_input
      systems << event.return_value if event.defined_class == described_class && event.method_id == :instructions
    end
    expect(repair).not_to receive(:llm_connected?)
    expect(repair).not_to receive(:reserve)
    result = nil

    trace.enable { result = repair.advance(parent: identity, inspect_only: true) }

    expect(result).to include(success: true, status: :input_prepared, approved: false, qualified: false, parent: identity,
                              parent_record_sha256: 'd' * 64, pid: Process.pid, input_bytes: inputs.last.bytesize,
                              input_sha256: Digest::SHA256.hexdigest(inputs.last), inspection_call_id: match(/\A[0-9a-f]{24}\z/))
    expect(result).to include(instructions_sha256: Digest::SHA256.hexdigest(systems.last), instructions_bytes: systems.last.bytesize)
    expect(result[:input_mechanism].keys).to include(:request_input, :location_input, :feedback_input)
    expect(result[:source][:sha256]).to eq(Digest::SHA256.file(result[:source][:path]).hexdigest)
    expect(repair).not_to have_received(:llm_structured)
    expect(Dir.children(@root)).to be_empty
  end

  it 'does not restore or mutate a spent admission while previewing its currently prepared input' do
    marker = File.join(@root, "repair-attempt-#{identity[:id]}.json")
    artifact = File.join(@root, "repair-#{identity[:id]}.json")
    File.write(marker, 'preserved native admission')
    File.write(artifact, 'preserved native artifact')
    before = Dir.children(@root).to_h { |name| [name, File.binread(File.join(@root, name))] }
    expect(repair).not_to receive(:restore)

    first = repair.advance(parent: identity, inspect_only: true)
    second = repair.advance(parent: identity, inspect_only: true)

    expect(first).to include(success: true, status: :input_prepared)
    expect(second[:input_sha256]).to eq(first[:input_sha256])
    expect(second[:inspection_call_id]).not_to eq(first[:inspection_call_id])
    expect(Dir.children(@root).to_h { |name| [name, File.binread(File.join(@root, name))] }).to eq(before)
    expect(repair).not_to have_received(:llm_structured)
  end

  it 'preserves failed-parent authorization and current-input checks during preview' do
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { max_revisions: 0 } } }) do
      expect(repair.advance(parent: identity, inspect_only: true)).to include(success: false, reason: :revision_not_permitted)
    end
    allow(repair).to receive(:current?).and_return(false)
    expect(repair.advance(parent: identity, inspect_only: true)).to include(success: false, reason: :stale_repair_scope)
    expect(repair.advance(parent: identity.merge(id: 'invalid'), inspect_only: true)).to include(success: false, reason: :invalid_parent_verification)
    expect(repair).not_to have_received(:llm_structured)
    expect(Dir.children(@root)).to be_empty
  end

  def history_input(metadata: history_metadata)
    request[:source_layout] = 'canonical'
    request[:rejected_history] = rejected_reference
    { success: true, input: Legion::JSON.dump({ current_parent: identity, rejected_history: history_projection }),
      mechanism: { request_input: { sha256: 'b' * 64 }, rejected_history: metadata } }
  end

  def use_history_input(input)
    builder = instance_double(Legion::Extensions::MindGrowth::Helpers::Canary)
    allow(Legion::Extensions::MindGrowth::Helpers::Canary).to receive(:new).and_return(builder)
    allow(builder).to receive(:verification_request_input).with(parent: identity, scope: scope).and_return(input)
    builder
  end

  def task_context_input(metadata: task_metadata)
    request[:source_layout] = 'canonical'
    request[:task_context] = task_grant
    { success: true, input: Legion::JSON.dump({ current_parent: identity, task_context: task_projection }),
      mechanism: { request_input: { sha256: 'b' * 64 }, task_context: metadata } }
  end

  def selected_input(metadata: selected_metadata)
    request[:source_layout] = 'canonical'
    request[:selected_baseline] = selected_reference
    { success: true, input: Legion::JSON.dump({ current_parent: identity, source: source }),
      mechanism: { request_input: { sha256: 'b' * 64 }, selected_baseline: metadata } }
  end

  it 'never publishes a repair failure from a failed read-only preview of a spent admission' do
    marker = File.join(@root, "repair-attempt-#{identity[:id]}.json")
    File.write(marker, 'preserved native admission')
    allow(repair).to receive(:current?).and_raise(IOError, 'input read failed')

    expect(repair.advance(parent: identity, inspect_only: true)).to include(success: false, reason: :repair_error)
    expect(Dir.children(@root)).to eq([File.basename(marker)])
    expect(File.read(marker)).to eq('preserved native admission')
  end

  it 'preserves the authenticated canonical parent review policy in the actual generated binding' do
    request[:source_layout] = 'canonical'

    result = repair.advance(parent: identity)

    expect(result).to include(success: true, status: :revision_generated)
    saved = Legion::JSON.load(File.read(File.join(@root, result[:artifact])))
    expect(saved[:binding][:review_policy]).to eq(review_policy)
    expect(repair).to have_received(:llm_structured).once
  end

  it 'refuses canonical parent review policy drift before preparing or reserving a model call' do
    request[:source_layout] = 'canonical'
    review_policy
    Legion::Settings.with_overlay(codegen: { self_generate: { validation: { run_specs: false } } }) do
      expect(repair.advance(parent: identity)).to include(success: false, reason: :invalid_parent_verification)
      expect(repair.advance(parent: identity, inspect_only: true)).to include(success: false, reason: :invalid_parent_verification)
    end
    expect(repair).not_to have_received(:llm_structured)
    expect(Dir.children(@root)).to be_empty
  end

  it 'refuses changed system instructions before a model reservation or preview success' do
    allow(repair).to receive(:instructions).and_return('approved declaration', 'changed declaration')

    expect(repair.advance(parent: identity, inspect_only: true)).to include(success: false, reason: :stale_repair_scope)
    expect(repair).not_to have_received(:llm_structured)
    expect(Dir.children(@root)).to be_empty
  end

  it 'binds informational history to the fresh parent admission and exact model input' do
    input = history_input
    use_history_input(input)
    result = repair.advance(parent: identity)

    expect(result).to include(success: true, status: :revision_generated, parent: identity)
    saved = Legion::JSON.load(File.read(File.join(@root, result[:artifact])))
    expect(saved[:binding]).to include(parent: identity, rejected_history: history_metadata)
    expect(saved[:binding][:request][:rejected_history]).to eq(rejected_reference)
    expect(repair).to have_received(:llm_structured).with(include(messages: [{ role: :user, content: input[:input] }])).once
  end

  it 'previews the pinned historical projection without creating another budget or artifact' do
    use_history_input(history_input)
    expect(repair).not_to receive(:llm_connected?)

    expect(repair.advance(parent: identity, inspect_only: true)).to include(success: true, status: :input_prepared,
                                                                            parent: identity, rejected_history: history_metadata)
    expect(Dir.children(@root)).to be_empty
    expect(repair).not_to have_received(:llm_structured)
  end

  it 'refuses mismatched or missing history metadata before reserving a call' do
    input = history_input(metadata: history_metadata.merge(record_sha256: '0' * 64))
    use_history_input(input)

    expect(repair.advance(parent: identity)).to include(success: false, reason: :invalid_rejected_history)
    input[:mechanism].delete(:rejected_history)
    expect(repair.advance(parent: identity, inspect_only: true)).to include(success: false, reason: :invalid_rejected_history)
    expect(Dir.children(@root)).to be_empty
    expect(repair).not_to have_received(:llm_structured)
  end

  it 'refuses historical projection drift between preparation and admission' do
    input = history_input
    builder = use_history_input(input)
    changed = input.merge(mechanism: input[:mechanism].merge(rejected_history: history_metadata.merge(projection_sha256: '0' * 64)))
    allow(builder).to receive(:verification_request_input).and_return(input, changed)

    expect(repair.advance(parent: identity)).to include(success: false, reason: :stale_repair_scope)
    expect(Dir.children(@root)).to be_empty
    expect(repair).not_to have_received(:llm_structured)
  end

  it 'binds explicit source visibility without changing edit authority' do
    input = task_context_input
    use_history_input(input)
    result = repair.advance(parent: identity)

    expect(result).to include(success: true, status: :revision_generated, parent: identity)
    saved = Legion::JSON.load(File.read(File.join(@root, result[:artifact])))
    expect(saved[:binding]).to include(task_context: task_metadata, policy: policy)
    expect(saved[:binding][:request][:task_context]).to eq(task_grant)
    expect(repair).to have_received(:llm_structured).with(include(messages: [{ role: :user, content: input[:input] }])).once
  end

  it 'previews authenticated task context without reserving or generating' do
    use_history_input(task_context_input)
    expect(repair).not_to receive(:llm_connected?)

    expect(repair.advance(parent: identity, inspect_only: true)).to include(success: true, status: :input_prepared,
                                                                            parent: identity, task_context: task_metadata)
    expect(Dir.children(@root)).to be_empty
    expect(repair).not_to have_received(:llm_structured)
  end

  it 'refuses substituted context metadata and an implicit visibility opt-in' do
    input = task_context_input(metadata: task_metadata.merge(excerpt_sha256: '0' * 64))
    use_history_input(input)
    expect(repair.advance(parent: identity)).to include(success: false, reason: :invalid_task_context)
    input[:mechanism][:task_context] = task_metadata
    request.delete(:task_context)

    expect(repair.advance(parent: identity, inspect_only: true)).to include(success: false, reason: :invalid_task_context)
    expect(Dir.children(@root)).to be_empty
    expect(repair).not_to have_received(:llm_structured)
  end

  it 'refuses context projection drift before reserving a model call' do
    input = task_context_input
    builder = use_history_input(input)
    changed = input.merge(mechanism: input[:mechanism].merge(task_context: task_metadata.merge(projection_sha256: '0' * 64)))
    allow(builder).to receive(:verification_request_input).and_return(input, changed)

    expect(repair.advance(parent: identity)).to include(success: false, reason: :stale_repair_scope)
    expect(Dir.children(@root)).to be_empty
    expect(repair).not_to have_received(:llm_structured)
  end

  it 'binds the real selected-source metadata outside target-only model input' do
    input = selected_input
    use_history_input(input)
    result = repair.advance(parent: identity)
    expect(result).to include(success: true, status: :revision_generated)
    saved = Legion::JSON.load(File.read(File.join(@root, result[:artifact])))
    expect(saved[:binding][:selected_baseline]).to eq(Legion::JSON.load(Legion::JSON.dump(selected_metadata)))
    expect(saved[:binding][:request][:selected_baseline]).to eq(selected_reference)
    expect(repair).to have_received(:llm_structured).with(include(messages: [{ role: :user, content: input[:input] }])).once
    expect(Legion::JSON.load(input[:input])).not_to have_key(:selected_baseline)
  end

  it 'previews selected-source metadata without another grant or admission' do
    use_history_input(selected_input)
    expect(repair).not_to receive(:llm_connected?)
    expect(repair.advance(parent: identity, inspect_only: true)).to include(success: true, status: :input_prepared,
                                                                            selected_baseline: selected_metadata)
    expect(Dir.children(@root)).to be_empty
  end

  it 'refuses wrong selected parent metadata and current source-set drift' do
    input = selected_input(metadata: selected_metadata.merge(reference: selected_reference.merge(generation_id: '0' * 64)))
    builder = use_history_input(input)
    expect(repair.advance(parent: identity)).to include(success: false, reason: :invalid_selected_baseline)
    first = selected_input
    changed = first.merge(mechanism: first[:mechanism].merge(selected_baseline: selected_metadata.merge(source_set_sha256: '0' * 64)))
    allow(builder).to receive(:verification_request_input).and_return(first, changed)
    expect(repair.advance(parent: identity)).to include(success: false, reason: :stale_repair_scope)
    expect(repair).not_to have_received(:llm_structured)
    expect(Dir.children(@root)).to be_empty
  end

  it 'does not spend a call when the root revision budget is zero' do
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { max_revisions: 0 } } }) do
      expect(repair.advance(parent: identity)).to include(reason: :revision_not_permitted)
    end
    expect(repair).not_to have_received(:llm_structured)
    expect(Dir.glob(File.join(@root, 'repair-attempt-*'))).to be_empty
  end

  it 'cannot manufacture a proposal by calling its read-only verification intake' do
    expect(repair.proposal(parent: identity, generation_id: 'c' * 64)).to include(success: false, reason: :invalid_repair_artifact)
    expect(repair).not_to have_received(:llm_structured)
    expect(Dir.glob(File.join(@root, 'repair-attempt-*'))).to be_empty
  end

  it 'delegates comparison transport only to an injected router' do
    router = instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorWorker::Channel, llm_connected?: true)
    allow(router).to receive(:llm_structured).and_return(reply)
    routed = described_class.new(router: router)

    expect(routed.llm_connected?).to be(true)
    expect(routed.llm_structured(messages: [], system: 'unit')).to eq(reply)
    expect(router).to have_received(:llm_structured).with(messages: [], system: 'unit')
  end
end
