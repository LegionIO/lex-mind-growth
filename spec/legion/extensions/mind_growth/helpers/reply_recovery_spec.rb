# frozen_string_literal: true

require 'tmpdir'
require 'etc'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/helpers/candidate_repair'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateRepair, 'durable reply recovery' do
  let(:identity) { { kind: 'evaluation', id: 'a' * 64 } }
  let(:source) { "module ReceiptControl\n  def self.call(input)\n    data = input\n    data\n  end\nend\n" }
  let(:scope) do
    { path: 'input.rb', source_sha256: Digest::SHA256.hexdigest(source), task: 'Return the input as text.',
      statements: [{ method: 'call', line: 3, sha256: Digest::SHA256.hexdigest('data = input') }] }
  end
  let(:policy) { { enabled: true, scope: scope, provider: nil, instance: nil, model: nil, seed: nil, temperature: nil, top_p: nil } }
  let(:request) { { mode: 'baseline', trial_id: 'receipt-control', run_id: 'one', path: 'input.rb' } }
  let(:reply) do
    edits = [{ path: 'input.rb', before: 'data = input', after: 'data = input.to_s' }]
    { valid: true, data: { edits: edits }, raw: Legion::JSON.dump({ edits: edits }),
      metadata: { request_id: 'receipt-control-request', routing: { provider: 'unit', instance: nil, model: 'unit' },
                  output_limit: { requested_max_tokens: 8192, effective_max_tokens: 8192 },
                  stop: { reason: 'end_turn' }, tokens: { output: 32 } } }
  end
  let(:router) { double('provider boundary', llm_connected?: true, llm_structured: reply) }
  let(:repair) { described_class.new(router: router) }

  around do |example|
    Dir.mktmpdir('native-reply-recovery-', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      @artifact = File.join(@root, "repair-#{identity[:id]}.json")
      @receipt = File.join(@root, "repair-receipt-#{identity[:id]}.json")
      @marker = File.join(@root, "repair-attempt-#{identity[:id]}.json")
      growth = { enabled: true, autonomous_build: true, base_path: @root, canary_limits: { max_revisions: 1, output_tokens: 8192 },
                 local_verification: { enabled: true, request: request, repair: policy } }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end
  end

  before do
    # Independent baseline measurement is the upstream fixture. The production
    # admission, provider boundary, durable receipt, editor and replay run below.
    reader = double('authenticated parent')
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(reader)
    allow(reader).to receive(:execution_evidence) do
      { **identity, record_sha256: 'b' * 64, approved: false, request: request, sources: { 'input.rb' => source },
        scope: { objective: scope[:task] }, repair: policy, limits: Legion::Settings.dig(:extensions, :mind_growth, :canary_limits),
        counts: { examples: 2, failures: 1, pending: 0 },
        execution: { stages: { specs: { passed: false, exit_code: 1, evidence: { examples: [{ id: 'c' * 64, status: 'failed' }] } } } } }
    end
  end

  def interrupt_after_receipt
    allow(repair).to receive(:materialize).and_raise(SystemExit.new(1))
    expect { repair.advance(parent: identity) }.to raise_error(SystemExit)
    expect(File).not_to exist(@artifact)
  end

  it 'materializes a saved native reply without rerunning the proposer or buying another call' do
    interrupt_after_receipt
    receipt = File.binread(@receipt)
    admission = File.binread(@marker)
    expect(Legion::Extensions::MindGrowth::Helpers::Canary).not_to receive(:new)

    resumed = described_class.new(router: router).advance(parent: identity)
    expect(resumed).to include(success: true, status: :revision_generated, approved: false, qualified: false)
    published = Legion::JSON.load(File.binread(@artifact))
    expect(published[:candidate_sources]).to eq('input.rb': source.sub('data = input', 'data = input.to_s'))
    expect(published[:native_metadata]).to eq(reply[:metadata])
    expect(published[:binding]).to eq(Legion::JSON.load(receipt)[:binding])
    replay = described_class.new(router: router).proposal(parent: identity, generation_id: resumed[:generation_id])
    expect(replay).to include(success: true, status: :revision_ready, generation: published)
    expect(File.binread(@receipt)).to eq(receipt)
    expect(File.binread(@marker)).to eq(admission)
    expect(router).to have_received(:llm_structured).once
  end

  it 'refuses a reply whose input binding no longer matches its spent admission' do
    interrupt_after_receipt
    receipt = Legion::JSON.load(File.binread(@receipt))
    receipt[:binding][:input_sha256] = 'f' * 64
    File.binwrite(@receipt, Legion::JSON.dump(receipt))
    admission = File.binread(@marker)

    result = described_class.new(router: router).advance(parent: identity)
    expect(result).to include(success: false, reason: :invalid_repair_receipt)
    expect(File).not_to exist(@artifact)
    expect(File.binread(@marker)).to eq(admission)
    expect(router).to have_received(:llm_structured).once
  end

  it 'keeps an interrupted call without a returned receipt spent across restart' do
    allow(router).to receive(:llm_structured).and_raise(SystemExit.new(1))
    expect { repair.advance(parent: identity) }.to raise_error(SystemExit)
    admission = File.binread(@marker)
    expect(File).not_to exist(@receipt)
    expect(Legion::Extensions::MindGrowth::Helpers::Canary).not_to receive(:new)

    result = described_class.new(router: router).advance(parent: identity)
    expect(result).to include(success: false, reason: :repair_already_attempted)
    expect(File).not_to exist(@artifact)
    expect(File.binread(@marker)).to eq(admission)
    expect(router).to have_received(:llm_structured).once
  end
end
