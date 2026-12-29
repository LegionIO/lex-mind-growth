# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'legion/extensions/mind_growth/helpers/check_comparison_transfer'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CheckComparisonTransfer do
  let(:attempt_class) { Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt }
  let(:reader_class) { Legion::Extensions::MindGrowth::Helpers::CheckComparisonExecutionReader }
  let(:attempt) { attempt_class.new }
  let(:path) { feedback_path }
  let(:source) { "module TransferInput\n  def self.call(input)\n    data = input\n    data\n  end\nend\n" }
  let(:edit) { { path: path, before: 'data = input', after: 'data = input.to_s' } }
  let(:scope) do
    { path: path, source_sha256: sha(source), task: 'Preserve the public input contract.',
      statements: [{ method: 'call', line: 3, sha256: sha(edit[:before]) }] }
  end
  let(:policy) { { enabled: true, scope: scope, provider: nil, instance: nil, model: nil, seed: nil, temperature: nil, top_p: nil } }
  let(:parent_reference) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'e' * 64 } }
  let(:selected_reference) { { worker_id: 'unit-worker', generation_id: 'b' * 64, selection_id: 'c' * 64, manifest_sha256: 'd' * 64 } }
  let(:parent) do
    parent_reference.merge(
      classification: 'independent_baseline', approved: false, sources: { path => source },
      request: { mode: 'baseline', source_layout: 'canonical', trial_id: 'neutral-transfer', run_id: 'shared',
                 path: path, selected_baseline: selected_reference },
      selected_baseline: state.except(:sources),
      review_policy: { validation: { run_specs: true, llm_review: true }, review: {} },
      scope: { objective: scope[:task] }, repair: policy, limits: Legion::Settings[:extensions][:mind_growth][:canary_limits],
      runner_sha256: 'f' * 64, counts: { examples: 2, failures: 1, pending: 0 },
      execution: { stages: { specs: { passed: false, exit_code: 1 } } }
    )
  end
  let(:target_path) { Legion::Extensions::MindGrowth::Helpers::LocalAdoption::TARGET }
  let(:feedback_path) { Legion::Extensions::MindGrowth::Helpers::LocalAdoption::FEEDBACK_TARGET }
  let(:host_paths) do
    { target_path   => { path: '/selected/context.rb', method: 'location_input', owner: 'UnitContext' },
      feedback_path => { path: '/selected/feedback.rb', method: 'feedback_input', owner: 'UnitFeedback' } }
  end
  let(:state) do
    sources = host_paths.to_h { |key, row| [key, key == feedback_path ? source : "unit source for #{row[:method]}"] }
    values = { reference: selected_reference, feature_set: 'mind_growth_context_v1', sources: sources,
               source_digests: sources.transform_values { |bytes| sha(bytes) },
               authorities: sources.to_h { |key, _| [key, { kind: 'baseline' }] } }
    values.merge(source_set_sha256: attempt.digest(values.slice(:feature_set, :source_digests, :authorities)))
  end
  let(:loaded) do
    { loaded: true, pid: Process.pid, reference: selected_reference, source_set_sha256: state[:source_set_sha256],
      loaded_sources: host_paths.to_h { |key, row| [key, row.merge(sha256: state[:source_digests][key])] } }
  end
  let(:enrollment) do
    { case_id: 'neutral-case', arm_id: 'arm-one', parent: parent_reference, selected_reference: selected_reference,
      reset_sha256: attempt.reset_sha256(parent: parent), common_pins: attempt.common_pins(parent: parent) }
  end
  let(:context) { attempt.prepare(enrollment: enrollment) }
  let(:cases) { [enrollment.except(:arm_id, :selected_reference)] }
  let(:stores) { { 'arm-one' => @arm_store } }
  let(:baseline_reference) do
    { kind: 'comparison_baseline', id: '9' * 64, case_id: 'neutral-case', parent: parent_reference }
  end
  let(:reader) { reader_class.new(cases: cases, stores: stores) }

  around do |example|
    Dir.mktmpdir('native-comparison-transport', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      @arm_store = File.join(@root, 'arm-one')
      Dir.mkdir(@arm_store)
      Legion::Settings.with_overlay(extensions: { mind_growth: { base_path: @root } }) { example.run }
    end
  end

  before do
    verifier = double('native execution reader boundary')
    allow(verifier).to receive(:execution_evidence).with(**parent_reference.slice(:kind, :id)).and_return(parent)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    adoption = double('native selected archive boundary')
    allow(adoption).to receive(:snapshot).with(reference: selected_reference, current: true).and_return(state)
    allow(adoption).to receive(:snapshot).with(reference: selected_reference, current: false).and_return(state)
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive_messages(new: adoption, loaded: loaded)
  end

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)
  def record_digest(value) = sha(Legion::JSON.dump(value))

  # Neutral unit records exercise the real custody validator. The native
  # authentication boundaries above are doubles, never runtime evidence.
  def write_unit_generation
    binding = unit_generation_binding
    admission = { binding: binding, call_id: 'a' * 24, started_at: (Time.now.utc - 1).iso8601 }
    admission_bytes = Legion::JSON.dump(admission)
    candidate = source.sub(edit[:before], edit[:after])
    raw = Legion::JSON.dump({ edits: [edit] })
    proposal = unit_generation_proposal(binding: binding, admission_bytes: admission_bytes, candidate: candidate, raw: raw)
    proposal[:generation_id] = record_digest(proposal)
    proposal_bytes = Legion::JSON.dump(proposal)
    File.write(File.join(@arm_store, "repair-attempt-#{parent_reference[:id]}.json"), admission_bytes, mode: 'wx', perm: 0o600)
    File.write(File.join(@arm_store, "repair-#{parent_reference[:id]}.json"), proposal_bytes, mode: 'wx', perm: 0o600)
    { kind: 'repair_generation', arm_id: 'arm-one', parent: parent_reference, generation_id: proposal[:generation_id],
      artifact_sha256: sha(proposal_bytes), admission_sha256: sha(admission_bytes) }
  end

  def unit_generation_binding
    mechanism = loaded[:loaded_sources].values.to_h { |row| [row[:method].to_sym, row.slice(:path, :sha256).merge(line: 1)] }
    { parent: parent_reference.slice(:kind, :id), parent_record_sha256: parent_reference[:record_sha256],
      request: parent[:request], policy: policy, limits: parent[:limits], input_sha256: '1' * 64,
      selected_baseline: parent[:selected_baseline], review_policy: parent[:review_policy],
      source_digests: { path => sha(source) }, comparison_execution: context, input_mechanism: mechanism }
  end

  def unit_generation_proposal(binding:, admission_bytes:, candidate:, raw:)
    {
      binding: binding, classification: 'model_generated_repair', status: 'proposed', qualified: false, approved: false,
      admission_sha256: sha(admission_bytes), edits: [edit], candidate_sources: { path => candidate },
      candidate_digests: { path => sha(candidate) }, raw: raw, raw_sha256: sha(raw),
      native_metadata: { request_id: 'native-unit-request', routing: { provider: 'unit-provider', instance: nil, model: 'unit-model' },
                         output_limit: { requested_max_tokens: parent[:limits][:output_tokens], effective_max_tokens: parent[:limits][:output_tokens] },
                         tokens: { output: 32 }, stop: { reason: 'end_turn' } }
    }
  end

  it 'prepares actual host identity separately from an unchanged common task parent' do
    expect(context).to include(parent: parent_reference, producer_pid: Process.pid, reset_sha256: enrollment[:reset_sha256])
    expect(context[:implementation]).to include(source_set_sha256: state[:source_set_sha256])
    expect(context[:implementation]).not_to have_key(:sources)
    expect(context).to be_frozen
    expect(context[:loaded]).to be_frozen
    expect(parent[:sources]).to eq(path => source)
    expect(parent.dig(:request, :selected_baseline)).to eq(selected_reference)
    expect(attempt.valid?(context: Legion::JSON.load(Legion::JSON.dump(context)), parent: parent)).to be(true)
  end

  it 'rejects a selected proposer that the common task did not enroll' do
    parent[:request].delete(:selected_baseline)
    parent.delete(:selected_baseline)
    expect(attempt.prepare(enrollment: enrollment)).to be_nil
  end

  it 'rejects an unloaded host, altered reset and extra task context grants' do
    loaded[:loaded] = false
    expect(context).to be_nil
    loaded[:loaded] = true
    expect(attempt.prepare(enrollment: enrollment.merge(reset_sha256: '0' * 64))).to be_nil
    parent[:request][:task_context] = {}
    expect(attempt.prepare(enrollment: enrollment)).to be_nil
  end

  it 'projects the existing baseline without another grade, model request or arm origin' do
    projection = reader.call(reference: parent_reference, expectation: { case_id: 'neutral-case' })
    expect(projection).to include(producer_kind: 'native_growth_baseline', execution: parent[:execution], record_sha256: parent_reference[:record_sha256])
    expect(projection.keys & %i[arm_id implementation_sha256 request_id job_ref]).to be_empty
    expect(reader.call(reference: parent_reference, expectation: { reset_sha256: '0' * 64 })).to be_nil
  end

  it 'authenticates a first native generation and derives late request, job and implementation identities' do
    reference = write_unit_generation
    admitted = reader.proposal(reference: reference)
    expect(admitted[:source]).to eq(source.sub(edit[:before], edit[:after]))
    expect(admitted[:proof]).to include(
      parent: parent_reference, case_id: 'neutral-case', arm_id: 'arm-one', request_id: 'native-unit-request',
      job_ref: { pid: Process.pid, id: 'a' * 24 }, implementation_sha256: sha(admitted[:source]),
      producer_implementation_sha256: state[:source_set_sha256], raw_source_sha256: sha(admitted[:source]), record_sha256: reference[:artifact_sha256]
    )
    expect(reader.call(reference: reference, expectation: { arm_id: 'arm-two' })).to be_nil
    expect(reader.proposal(reference: reference)).to eq(admitted)
  end

  it 'yields both the authenticated binding and native metadata from a genuine native proposal' do
    reference = write_unit_generation
    received_binding = nil
    received_metadata = nil
    reader.proposal(reference: reference) do |binding, metadata|
      received_binding = binding
      received_metadata = metadata
    end
    expect(received_binding).to be_a(Hash)
    expect(received_binding[:comparison_execution]).to include(parent: parent_reference)
    expect(received_metadata).to be_a(Hash)
    expect(received_metadata[:routing]).to eq(provider: 'unit-provider', instance: nil, model: 'unit-model')
    expect(received_metadata[:output_limit]).to eq(
      requested_max_tokens: parent[:limits][:output_tokens],
      effective_max_tokens: parent[:limits][:output_tokens]
    )
    expect(received_metadata[:request_id]).to eq('native-unit-request')
  end

  it 'rejects changed archived bytes and an unbound actual input mechanism' do
    reference = write_unit_generation
    artifact = File.join(@arm_store, "repair-#{parent_reference[:id]}.json")
    File.write(artifact, "#{File.read(artifact)} ")
    expect(reader.proposal(reference: reference)).to be_nil
    wrong = { input_mechanism: { location_input: { path: '/other.rb', sha256: '0' * 64 } } }
    expect(attempt.mechanism_bound?(context: context, binding: wrong)).to be(false)
  end

  it 'reads the real unchanged parent source as a blind arm without fabricating a generation' do
    reference = { kind: 'unchanged', arm_id: 'arm-two', parent: parent_reference }
    admitted = reader.proposal(reference: reference)

    expect(admitted[:source]).to eq(source)
    expect(admitted[:proof]).to include(
      producer_kind: 'native_growth_baseline', parent: parent_reference, arm_id: 'arm-two',
      implementation_sha256: sha(source), raw_source_sha256: sha(source)
    )
    expect(admitted[:proof]).not_to have_key(:generation_id)
  end

  it 'accepts an authenticated transfer repair with distinct applied and candidate bytes' do
    applied = source.sub(edit[:before], edit[:after])
    candidate = source.sub(edit[:before], 'data = input.to_s.upcase')
    cases_with_baseline = [cases.first.merge(baseline: baseline_reference)]
    transfer = double('native transfer repair', read: {
                        source: candidate,
                        proof:  {
                          producer_kind: 'native_growth_transfer_repair', parent: parent_reference, case_id: 'neutral-case',
        arm_id: 'arm-one', implementation_sha256: sha(applied), raw_source_sha256: sha(candidate),
        request_id: 'transfer-request', job_ref: { pid: Process.pid, id: 'transfer-task' }
                        }
                      })
    allow(Legion::Extensions::MindGrowth::Helpers::TransferRepair).to receive(:new).and_return(transfer)
    transfer_reference = { kind: 'transfer_repair', arm_id: 'arm-one', case_id: 'neutral-case',
                          parent: parent_reference, baseline: baseline_reference, artifact_sha256: '8' * 64 }
    admitted = reader_class.new(cases: cases_with_baseline, stores: stores).proposal(reference: transfer_reference)

    expect(admitted).to include(source: candidate,
                                proof:  include(implementation_sha256: sha(applied), raw_source_sha256: sha(candidate)))
  end

  it 'uses the native inert-file operation only after admission and preserves the original opaque reference' do
    reference = write_unit_generation
    evaluated = double('native Eval comparison operation')
    allow(evaluated).to receive(:evaluate_check_vector).and_return(status: 'assessed')
    allow(Legion::Extensions::Eval::Client).to receive(:new).and_return(evaluated)
    allow(Legion::Extensions::Eval::Helpers::SpecRunner).to receive(:for_batch_verifier).and_call_original
    transfer = described_class.new(root: File.join(@root, 'comparison'), cases: cases, stores: stores)

    expect(transfer.evaluate(plan_id: 'plan', arm_id: 'arm-one', case_id: 'neutral-case', reference: reference)).to eq(status: 'assessed')
    expect(Legion::Extensions::Eval::Helpers::SpecRunner).to have_received(:for_batch_verifier).once
    expect(evaluated).to have_received(:evaluate_check_vector).with(
      plan_id: 'plan', arm_id: 'arm-one', case_id: 'neutral-case', source: source.sub(edit[:before], edit[:after]), execution_binding: reference
    ).once
    expect(Legion::Extensions::Eval::Client).to have_received(:new) do |**arguments|
      expect(arguments[:spec_runner]).to be_a(Legion::Extensions::Eval::Helpers::SpecRunner)
      expect(arguments[:execution_reader]).to be_a(reader_class)
    end
  end

  it 'does not construct any evaluator for a missing admission or mismatched slot' do
    reference = write_unit_generation
    transfer = described_class.new(root: File.join(@root, 'comparison'), cases: cases, stores: stores)
    expect(Legion::Extensions::Eval::Client).not_to receive(:new)
    expect(transfer.evaluate(plan_id: 'plan', arm_id: 'arm-two', case_id: 'neutral-case', reference: reference)).to include(status: 'unassessed')
    changed = reference.merge(artifact_sha256: '0' * 64)
    expect(transfer.evaluate(plan_id: 'plan', arm_id: 'arm-one', case_id: 'neutral-case', reference: changed)).to include(status: 'unassessed')
  end

  it 'accepts a genuine G0 baseline host without a selected adoption reference' do
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:loaded).and_return(nil)
    observed = Legion::Extensions::MindGrowth::Helpers::GrowthSourceStatus.new.capture
    expect(observed[:status]).to eq(:baseline)
    originals = observed[:methods].transform_values { |row| File.binread(row[:path]) }
    set = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.new(
      feature_set: state[:feature_set], source_scopes: {}, authority: Legion::Extensions::MindGrowth::Helpers::CandidateVerification.allocate
    )
    baseline = set.baseline(sources: originals)
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new).to receive(:baseline_snapshot).and_return(baseline)
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new).to receive(:parent_snapshot)
      .with(reference: selected_reference, current: false).and_return(baseline)
    parent[:request].merge!(source_layout: 'canonical', path: feedback_path, selected_baseline: selected_reference)
    parent[:selected_baseline] = state.except(:sources)
    parent[:sources] = state[:sources].slice(feedback_path)
    result = attempt.prepare(enrollment: enrollment.merge(selected_reference: nil))

    expect(result).to include(parent: parent_reference, arm_id: enrollment[:arm_id], case_id: enrollment[:case_id])
    expect(result[:implementation][:reference]).to be_nil
    expect(result[:loaded]).to include(loaded: false, reference: nil, pid: Process.pid)
    expect(attempt.valid?(context: result, parent: parent)).to be(true)
    expect(result[:implementation][:source_set_sha256]).to eq(baseline[:source_set_sha256])
    expect(result[:implementation][:source_set_sha256]).not_to eq(parent[:selected_baseline][:source_set_sha256])
    parent[:selected_baseline] = parent[:selected_baseline].merge(source_set_sha256: baseline[:source_set_sha256])
    expect(attempt.authenticated_parent(reference: parent_reference)).to be_nil
  end

  it 'retains every approved nested selector in a local-context grant' do
    registry = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment
    bytes = File.binread(File.join(registry::ROOT, feedback_path))
    selectors = registry::STATEMENTS.fetch(:feedback).map do |line|
      { method: 'feedback_input', line: line, sha256: sha(bytes.lines.fetch(line - 1).strip) }
    end
    expect(selectors.size).to eq(2)
    scope.merge!(path: feedback_path, source_sha256: sha(bytes), statements: selectors,
                 local_context: { span: { first_line: 197, last_line: 216 }, structural_symbol_keys: false })
    state[:sources][feedback_path] = bytes
    state[:source_digests][feedback_path] = sha(bytes)
    state[:source_set_sha256] = attempt.digest(state.slice(:feature_set, :source_digests, :authorities))
    parent[:request].merge!(source_layout: 'canonical', path: feedback_path, selected_baseline: selected_reference)
    parent[:selected_baseline] = state.except(:sources)
    parent[:sources] = state[:sources].slice(feedback_path)

    expect(attempt.authenticated_parent(reference: parent_reference)).to eq(parent)
    selectors.last[:sha256] = sha('changed')
    expect(attempt.authenticated_parent(reference: parent_reference)).to be_nil
  end
end
