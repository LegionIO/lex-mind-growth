# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment, '.resumed_or_held' do
  around do |example|
    Dir.mktmpdir('resumed-or-held-') do |dir|
      @root = File.realpath(dir)
      example.run
    end
  end

  let(:request) { { mode: 'baseline', trial_id: 'test-trial', run_id: 'context' } }
  let(:job) { { canary: {}, local_verification: { request: request, repair: { enabled: true } } } }
  let(:codec) { described_class.new }

  def write_rejection_record(root:, request:, evaluation_id: nil)
    evaluation_id ||= Digest::SHA256.hexdigest(Legion::JSON.dump({ request: request, timestamp: 1 }))
    evaluation = { binding: { request: request }, classification: 'independent_baseline',
                   evaluation_id: evaluation_id }
    evaluation[:evaluation_id] = Digest::SHA256.hexdigest(Legion::JSON.dump(evaluation.except(:evaluation_id)))
    File.open(File.join(root, "evaluation-record-#{evaluation[:evaluation_id]}.json"), 'wx', 0o400) do |f|
      f.write(Legion::JSON.dump(evaluation))
    end

    record = { binding: { request: request, admission: { parent: { kind: 'evaluation', id: evaluation[:evaluation_id] },
               generation_id: 'g' * 64, artifact_sha256: 'a' * 64 }, source_digests: {}, candidate_digests: {} },
               classification: 'model_generated_repair', qualified: false, approved: false,
               execution_custody: { passed: true },
               candidate: { passed: false, verdict: 'revise', stages: { specs: { passed: false, exit_code: 1 } } },
               candidate_sources: {} }
    record[:verification_id] = Digest::SHA256.hexdigest(Legion::JSON.dump(record))
    File.open(File.join(root, "verification-record-#{record[:verification_id]}.json"), 'wx', 0o400) do |f|
      f.write(Legion::JSON.dump(record))
    end
    record[:verification_id]
  end

  it 'delegates to continuation when no rejection exists' do
    result = described_class.resumed_or_held(job: job, root: @root, recovery_attempts: 0)
    expect(result[:status]).to eq(:unchanged)
    expect(result[:job]).to eq(job)
  end

  it 'delegates to continuation when recovery_attempts is positive' do
    write_rejection_record(root: @root, request: request)
    result = described_class.resumed_or_held(job: job, root: @root, recovery_attempts: 1)
    expect(result[:status]).to eq(:derived)
    expect(result[:job]).to be_a(Hash)
  end

  it 'durably holds when recovery_attempts is zero and a rejection exists' do
    vid = write_rejection_record(root: @root, request: request)
    result = described_class.resumed_or_held(job: job, root: @root, recovery_attempts: 0)
    expect(result[:status]).to eq(:held)
    expect(result[:reason]).to eq(:recovery_attempts_exhausted)
    expect(result[:reference][:id]).to eq(vid)

    held_path = File.join(@root, 'successor-a-held.json')
    expect(File).to exist(held_path)
    held = Legion::JSON.load(File.binread(held_path))
    expect(held[:reason]).to eq('recovery_attempts_exhausted')
  end

  it 'returns held on replay after a durable hold was persisted' do
    write_rejection_record(root: @root, request: request)
    described_class.resumed_or_held(job: job, root: @root, recovery_attempts: 0)
    # Second call: rejection still exists + held file also exists
    result = described_class.resumed_or_held(job: job, root: @root, recovery_attempts: 0)
    expect(result[:status]).to eq(:held)
  end

  it 'delegates to continuation when recovery_attempts is nil (v1 compat)' do
    write_rejection_record(root: @root, request: request)
    result = described_class.resumed_or_held(job: job, root: @root, recovery_attempts: nil)
    expect(result[:status]).to eq(:derived)
  end
end
