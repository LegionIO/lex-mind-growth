# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/mind_growth/helpers/candidate_repair'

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
  let(:edit) { { path: path, before: statement, after: 'data = input.to_s' } }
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
    allow(repair).to receive(:llm_connected?).and_return(true)
    allow(repair).to receive(:llm_structured).and_return(reply)
    reader = double('unit authenticated execution reader')
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(reader)
    allow(reader).to receive(:execution_evidence) do
      limits = Legion::Settings[:extensions][:mind_growth][:canary_limits]
      { kind: 'evaluation', id: identity[:id], record_sha256: 'd' * 64, sources: { path => source }, request: request, scope: { objective: scope[:task] },
        limits: limits, repair: policy, approved: false, counts: { examples: 3, failures: 1, pending: 0 },
        execution: { stages: { specs: { passed: false, exit_code: 1, evidence: { examples: [{ id: 'b' * 64, status: 'failed' }] } } } } }
    end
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
    expect(seen.keys & %i[provider instance model tier thinking seed temperature top_p]).to be_empty
    expect(Dir.glob(File.join(@root, '*.rb'))).to be_empty

    checked = repair.proposal(parent: identity, generation_id: first[:generation_id])
    expect(checked).to include(success: true, status: :revision_ready, artifact_sha256: match(/\A[a-f0-9]{64}\z/))

    resumed = repair.advance(parent: identity)
    expect(resumed).to include(success: true, status: :revision_ready)
    expect(resumed.dig(:generation, :candidate_sources).values.first).to include('data = input.to_s')
    expect(repair).to have_received(:llm_structured).once
  end

  it 'records a truncated native response without another attempt' do
    reply[:metadata][:stop][:reason] = 'max_tokens'
    expect(repair.advance(parent: identity)).to include(success: false, reason: :invalid_native_receipt)
    expect(repair.advance(parent: identity)).to include(success: false)
    expect(repair).to have_received(:llm_structured).once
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
end
