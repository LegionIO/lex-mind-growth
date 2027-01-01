# frozen_string_literal: true

require 'tmpdir'
require 'etc'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/candidate_repair'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'

RSpec.describe 'spent admission and review hold lifecycle' do
  let(:identity) { { kind: 'evaluation', id: 'a' * 64 } }
  let(:source) { "module SpentControl\n  def self.call(input)\n    data = input\n    data\n  end\nend\n" }
  let(:scope) do
    { path: 'input.rb', source_sha256: Digest::SHA256.hexdigest(source), task: 'Return the input as text.',
      statements: [{ method: 'call', line: 3, sha256: Digest::SHA256.hexdigest('data = input') }] }
  end
  let(:policy) { { enabled: true, scope: scope, provider: nil, instance: nil, model: nil, seed: nil, temperature: nil, top_p: nil } }
  let(:request) { { mode: 'baseline', trial_id: 'spent-control', run_id: 'one', path: 'input.rb' } }
  let(:reply) do
    edits = [{ path: 'input.rb', before: 'data = input', after: 'data = input.to_s' }]
    { valid: true, data: { edits: edits }, raw: Legion::JSON.dump({ edits: edits }),
      metadata: { request_id: 'spent-request', routing: { provider: 'unit', instance: nil, model: 'unit' },
                  output_limit: { requested_max_tokens: 8192, effective_max_tokens: 8192 },
                  stop: { reason: 'end_turn' }, tokens: { output: 32 } } }
  end

  # Use the full configured limits so equality checks against settings pass.
  let(:configured_limits) { Legion::Settings.dig(:extensions, :mind_growth, :canary_limits) }

  let(:parent_evidence) do
    { **identity, record_sha256: 'b' * 64, approved: false, request: request, sources: { 'input.rb' => source },
      scope: { objective: scope[:task] }, repair: policy, classification: 'independent_baseline',
      limits: configured_limits,
      counts: { examples: 2, failures: 1, pending: 0 },
      execution: { stages: { specs: { passed: false, exit_code: 1, evidence: { examples: [{ id: 'c' * 64, status: 'failed' }] } } } } }
  end

  around do |example|
    Dir.mktmpdir('spent-lifecycle-', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      growth = { enabled: true, autonomous_build: true, base_path: @root, canary_limits: { max_revisions: 1, output_tokens: 8192 },
                 local_verification: { enabled: true, request: request, repair: policy } }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end
  end

  before do
    reader = double('authenticated parent')
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(reader)
    allow(reader).to receive(:execution_evidence).and_return(parent_evidence)
    allow(reader).to receive(:spent_review).and_return(nil)
  end

  def write_baseline_marker(root:, evaluation_id:)
    marker = { record_id: evaluation_id, assessed: true, written_at: Time.now.to_i }
    marker[:marker_id] = Digest::SHA256.hexdigest(Legion::JSON.dump(marker))
    File.open(File.join(root, 'validated-baseline.json'), 'wx', 0o400) { |f| f.write(Legion::JSON.dump(marker)) }
  end

  def create_spent_admission(root:)
    router = double('provider boundary', llm_connected?: true)
    allow(router).to receive(:llm_structured).and_raise(SystemExit.new(1))
    repair = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new(router: router)
    expect { repair.advance(parent: identity) }.to raise_error(SystemExit)

    marker_path = File.join(root, "repair-attempt-#{identity[:id]}.json")
    expect(File).to exist(marker_path)
    expect(File).not_to exist(File.join(root, "repair-#{identity[:id]}.json"))
    expect(File).not_to exist(File.join(root, "repair-receipt-#{identity[:id]}.json"))
    marker_path
  end

  describe Legion::Extensions::MindGrowth::Helpers::CandidateRepair, '#spent_admission' do
    it 'returns an authenticated reference when marker exists without artifact or receipt' do
      create_spent_admission(root: @root)
      repair = described_class.new
      evidence = repair.spent_admission(parent: identity)
      expect(evidence).to be_a(Hash)
      expect(evidence[:kind]).to eq('repair_admission')
      expect(evidence[:id]).to eq(identity[:id])
      expect(evidence[:parent]).to eq(identity)
      expect(evidence[:parent_record_sha256]).to eq('b' * 64)
      expect(evidence[:files]).to be_a(Hash)
      expect(evidence[:absent]).to include("repair-#{identity[:id]}.json", "repair-receipt-#{identity[:id]}.json")
    end

    it 'returns nil when a published artifact exists' do
      router = double('provider boundary', llm_connected?: true, llm_structured: reply)
      repair = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new(router: router)
      result = repair.advance(parent: identity)
      expect(result[:success]).to be(true)

      evidence = described_class.new.spent_admission(parent: identity)
      expect(evidence).to be_nil
    end

    it 'returns nil when a receipt exists after crash before publication' do
      router = double('provider boundary', llm_connected?: true, llm_structured: reply)
      repair = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new(router: router)
      allow(repair).to receive(:materialize).and_raise(SystemExit.new(1))
      expect { repair.advance(parent: identity) }.to raise_error(SystemExit)
      expect(File).to exist(File.join(@root, "repair-receipt-#{identity[:id]}.json"))

      evidence = described_class.new.spent_admission(parent: identity)
      expect(evidence).to be_nil
    end

    it 'returns nil when admission lock is held by a live proposer' do
      create_spent_admission(root: @root)
      marker_path = File.join(@root, "repair-attempt-#{identity[:id]}.json")

      # Hold an exclusive lock on the marker simulating a live proposer
      File.open(marker_path, File::RDONLY | File::NOFOLLOW) do |held_lock|
        held_lock.flock(File::LOCK_EX)
        evidence = described_class.new.spent_admission(parent: identity)
        expect(evidence).to be_nil
      end
    end

    it 'returns nil for a comparison admission (not primary A)' do
      create_spent_admission(root: @root)
      marker_path = File.join(@root, "repair-attempt-#{identity[:id]}.json")
      admission = Legion::JSON.load(File.binread(marker_path))
      admission[:binding][:comparison_execution] = { arm_id: 'test' }
      File.binwrite(marker_path, Legion::JSON.dump(admission))

      evidence = described_class.new.spent_admission(parent: identity)
      expect(evidence).to be_nil
    end

    it 'returns nil when parent is not an independent_baseline' do
      create_spent_admission(root: @root)
      allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(
        double('reader', execution_evidence: parent_evidence.merge(classification: 'generated'))
      )
      evidence = described_class.new.spent_admission(parent: identity)
      expect(evidence).to be_nil
    end
  end

  describe Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment, '.hold_spent_repair' do
    it 'persists a durable hold when the repair admission is spent' do
      write_baseline_marker(root: @root, evaluation_id: identity[:id])
      create_spent_admission(root: @root)

      result = described_class.hold_spent_repair(root: @root, request: request)
      expect(result).to be_a(Hash)
      expect(result[:reason]).to eq(:repair_return_unavailable)
      expect(result[:reference][:kind]).to eq('repair_admission')
      expect(result[:reference][:id]).to eq(identity[:id])

      held_path = File.join(@root, 'successor-a-held.json')
      expect(File).to exist(held_path)
      held = Legion::JSON.load(File.binread(held_path))
      expect(held[:reason]).to eq('repair_return_unavailable')
    end

    it 'does not overwrite an existing held file' do
      write_baseline_marker(root: @root, evaluation_id: identity[:id])
      create_spent_admission(root: @root)

      described_class.hold_spent_repair(root: @root, request: request)
      held_bytes = File.binread(File.join(@root, 'successor-a-held.json'))

      described_class.hold_spent_repair(root: @root, request: request)
      expect(File.binread(File.join(@root, 'successor-a-held.json'))).to eq(held_bytes)
    end

    it 'returns nil when the admission is recoverable (receipt exists)' do
      write_baseline_marker(root: @root, evaluation_id: identity[:id])
      router = double('provider boundary', llm_connected?: true, llm_structured: reply)
      repair = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new(router: router)
      allow(repair).to receive(:materialize).and_raise(SystemExit.new(1))
      expect { repair.advance(parent: identity) }.to raise_error(SystemExit)

      result = described_class.hold_spent_repair(root: @root, request: request)
      expect(result).to be_nil
      expect(File).not_to exist(File.join(@root, 'successor-a-held.json'))
    end
  end

  describe Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment, '.hold_spent_review' do
    let(:generation_id) { Digest::SHA256.hexdigest('test-generation') }

    it 'persists a durable hold when spent_review returns lock evidence' do
      reader = double('verifier')
      allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(reader)
      lock_sha = Digest::SHA256.hexdigest('review-binding-digest')
      allow(reader).to receive(:spent_review).with(parent: identity, generation_id: generation_id).and_return(
        { kind: 'review_lock', id: generation_id, lock_sha256: lock_sha, parent: identity }
      )

      result = described_class.hold_spent_review(
        root: @root, request: request, parent: identity, generation_id: generation_id
      )
      expect(result).to be_a(Hash)
      expect(result[:reason]).to eq(:review_return_unavailable)

      held = Legion::JSON.load(File.binread(File.join(@root, 'successor-a-held.json')))
      expect(held[:reason]).to eq('review_return_unavailable')
      expect(held[:reference][:kind]).to eq('review_lock')
      expect(held[:reference][:record_sha256]).to eq(lock_sha)
    end

    it 'persists a durable hold when spent_review returns uncertain evidence' do
      reader = double('verifier')
      allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(reader)
      vid = Digest::SHA256.hexdigest('uncertain-verification')
      lock_sha = Digest::SHA256.hexdigest('uncertain-lock')
      allow(reader).to receive(:spent_review).with(parent: identity, generation_id: generation_id).and_return(
        { kind: 'review_uncertain', id: generation_id, verification_id: vid,
          lock_sha256: lock_sha, result_sha256: Digest::SHA256.hexdigest('result'), parent: identity }
      )

      result = described_class.hold_spent_review(
        root: @root, request: request, parent: identity, generation_id: generation_id
      )
      expect(result).to be_a(Hash)
      expect(result[:reason]).to eq(:review_return_unavailable)

      held = Legion::JSON.load(File.binread(File.join(@root, 'successor-a-held.json')))
      expect(held[:reference][:kind]).to eq('review_uncertain')
    end

    it 'returns nil when spent_review returns nil' do
      reader = double('verifier')
      allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(reader)
      allow(reader).to receive(:spent_review).and_return(nil)

      result = described_class.hold_spent_review(
        root: @root, request: request, parent: identity, generation_id: generation_id
      )
      expect(result).to be_nil
      expect(File).not_to exist(File.join(@root, 'successor-a-held.json'))
    end

    it 'does not overwrite an existing held file from a prior reason' do
      hold = { success: false, status: :held, reason: :continuation_rejected,
               reference: { kind: 'verification', id: Digest::SHA256.hexdigest('prior'), record_sha256: Digest::SHA256.hexdigest('prior-rec') } }
      File.open(File.join(@root, 'successor-a-held.json'), 'wx', 0o600) { |f| f.write(Legion::JSON.dump(hold)) }

      reader = double('verifier')
      allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(reader)
      allow(reader).to receive(:spent_review).and_return(
        { kind: 'review_lock', id: generation_id, lock_sha256: Digest::SHA256.hexdigest('new'), parent: identity }
      )

      result = described_class.hold_spent_review(
        root: @root, request: request, parent: identity, generation_id: generation_id
      )
      expect(result).to be_nil

      held = Legion::JSON.load(File.binread(File.join(@root, 'successor-a-held.json')))
      expect(held[:reason]).to eq('continuation_rejected')
    end
  end

  describe 'recorded_disposition recognizes spent holds' do
    it 'returns held (not closed) for repair_return_unavailable' do
      hold = { success: false, status: :held, reason: :repair_return_unavailable,
               reference: { kind: 'repair_admission', id: identity[:id], record_sha256: Digest::SHA256.hexdigest('marker') } }
      File.open(File.join(@root, 'successor-a-held.json'), 'wx', 0o600) { |f| f.write(Legion::JSON.dump(hold)) }

      disposition = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.recorded_disposition(root: @root)
      expect(disposition[:status]).to eq(:held)
      expect(disposition[:reason]).to eq('repair_return_unavailable')
    end

    it 'returns held (not closed) for review_return_unavailable' do
      gen = Digest::SHA256.hexdigest('review-gen')
      hold = { success: false, status: :held, reason: :review_return_unavailable,
               reference: { kind: 'review_lock', id: gen, record_sha256: Digest::SHA256.hexdigest('lock') } }
      File.open(File.join(@root, 'successor-a-held.json'), 'wx', 0o600) { |f| f.write(Legion::JSON.dump(hold)) }

      disposition = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.recorded_disposition(root: @root)
      expect(disposition[:status]).to eq(:held)
      expect(disposition[:reason]).to eq('review_return_unavailable')
    end
  end

  describe 'reply recovery preserves receipt binding checks' do
    it 'rejects a receipt whose call_id does not match its admission' do
      router = double('provider boundary', llm_connected?: true, llm_structured: reply)
      repair = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new(router: router)
      allow(repair).to receive(:materialize).and_raise(SystemExit.new(1))
      expect { repair.advance(parent: identity) }.to raise_error(SystemExit)

      receipt_path = File.join(@root, "repair-receipt-#{identity[:id]}.json")
      receipt = Legion::JSON.load(File.binread(receipt_path))
      receipt[:call_id] = 'f' * 24
      File.binwrite(receipt_path, Legion::JSON.dump(receipt))

      result = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new(router: router).advance(parent: identity)
      expect(result).to include(success: false, reason: :invalid_repair_receipt)
    end

    it 'recovers a valid receipt exactly once then replays the published artifact' do
      router = double('provider boundary', llm_connected?: true, llm_structured: reply)
      repair = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new(router: router)
      allow(repair).to receive(:materialize).and_raise(SystemExit.new(1))
      expect { repair.advance(parent: identity) }.to raise_error(SystemExit)

      receipt_bytes = File.binread(File.join(@root, "repair-receipt-#{identity[:id]}.json"))
      marker_bytes = File.binread(File.join(@root, "repair-attempt-#{identity[:id]}.json"))

      recovered = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new(router: router).advance(parent: identity)
      expect(recovered).to include(success: true, status: :revision_generated)

      replayed = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new(router: router).advance(parent: identity)
      expect(replayed).to include(success: true, status: :revision_ready)

      expect(File.binread(File.join(@root, "repair-receipt-#{identity[:id]}.json"))).to eq(receipt_bytes)
      expect(File.binread(File.join(@root, "repair-attempt-#{identity[:id]}.json"))).to eq(marker_bytes)
      expect(router).to have_received(:llm_structured).once
    end
  end
end
