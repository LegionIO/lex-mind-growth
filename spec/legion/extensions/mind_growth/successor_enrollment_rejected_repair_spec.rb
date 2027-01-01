# frozen_string_literal: true

require 'tmpdir'

RSpec.describe 'native Growth episode closure on durable repair rejection' do
  let(:enrollment) { Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment }
  let(:request) { { mode: 'baseline', trial_id: 'growth-trial', run_id: 'context' } }
  let(:job) { { canary: {}, local_verification: { request: request, repair: { enabled: true } } } }

  around do |example|
    Dir.mktmpdir('growth-rejected-repair') do |workspace|
      @workspace = File.realpath(workspace)
      example.run
    end
  end

  def write_record(name:, record:)
    File.binwrite(File.join(@workspace, name), Legion::JSON.dump(record))
  end

  def digest(value)
    Digest::SHA256.hexdigest(Legion::JSON.dump(value))
  end

  def file_digest(name:)
    Digest::SHA256.hexdigest(File.binread(File.join(@workspace, name)))
  end

  def write_evaluation(for_request:)
    parent = { binding: { request: for_request }, classification: 'independent_baseline' }
    parent[:evaluation_id] = digest(parent)
    write_record(name: "evaluation-record-#{parent[:evaluation_id]}.json", record: parent)
    parent
  end

  def write_repair(name:, record:)
    File.binwrite(File.join(@workspace, name), Legion::JSON.dump(record))
  end

  def rejected_repair_record(for_request:, parent_id:, parent_sha256:, generation_id:, status: 'rejected')
    {
      binding: { request:              for_request,
                 parent:               { kind: 'evaluation', id: parent_id },
                 parent_record_sha256: parent_sha256 },
      classification: 'model_generated_repair', status: status, qualified: false, approved: false,
      reason: 'stale_repair_scope', generation_id: generation_id
    }
  end

  def write_first_rejection
    evaluation = write_evaluation(for_request: request)
    record = {
      binding: { request:   request,
                 admission: { parent: { kind: 'evaluation', id: evaluation[:evaluation_id] },
                               generation_id: 'g' * 64, artifact_sha256: 'h' * 64 } },
      classification: 'model_generated_repair', qualified: false, approved: false,
      execution_custody: { passed: true },
      candidate: { passed: false, verdict: 'revise', stages: { specs: { passed: false, exit_code: 1 } } }
    }
    record[:verification_id] = digest(record)
    write_record(name: "verification-record-#{record[:verification_id]}.json", record: record)
    record
  end

  def derived_fresh_request
    write_first_rejection
    derived = enrollment.continuation(job: job, root: @workspace)
    expect(derived[:status]).to eq(:derived)
    derived.dig(:job, :local_verification, :request)
  end

  it 'closes the episode with a persisted hold when the second-A repair is durably rejected without a verification record' do
    fresh = derived_fresh_request
    parent = write_evaluation(for_request: fresh)
    generation_id = '7' * 64
    write_repair(name:   "repair-#{parent[:evaluation_id]}.json",
                 record: rejected_repair_record(for_request: fresh, parent_id: parent[:evaluation_id],
                                                parent_sha256: file_digest(name: "evaluation-record-#{parent[:evaluation_id]}.json"),
                                                generation_id: generation_id))

    held = enrollment.continuation(job: job, root: @workspace)
    expect(held[:status]).to eq(:held)
    expect(held[:reason]).to eq(:continuation_rejected)
    expect(held[:reference]).to eq(kind: 'repair', id: generation_id,
                                   record_sha256: file_digest(name: "repair-#{parent[:evaluation_id]}.json"))

    persisted = Legion::JSON.load(File.binread(File.join(@workspace, 'successor-a-held.json')))
    expect(persisted[:status]).to eq('held')
    expect(persisted[:reason]).to eq('continuation_rejected')
    expect(persisted[:reference][:kind]).to eq('repair')
    expect(persisted[:reference][:id]).to eq(generation_id)

    replay = enrollment.continuation(job: job, root: @workspace)
    expect(replay).to eq(held.merge(success: false))
  end

  it 'closes the episode when the first-A repair is durably rejected and no marker was written' do
    parent = write_evaluation(for_request: request)
    write_repair(name:   "repair-#{parent[:evaluation_id]}.json",
                 record: rejected_repair_record(for_request: request, parent_id: parent[:evaluation_id],
                                                parent_sha256: file_digest(name: "evaluation-record-#{parent[:evaluation_id]}.json"),
                                                generation_id: '8' * 64))

    held = enrollment.continuation(job: job, root: @workspace)
    expect(held[:status]).to eq(:held)
    expect(held[:reason]).to eq(:continuation_rejected)
    expect(held[:reference][:kind]).to eq('repair')
    expect(File.file?(File.join(@workspace, 'successor-a-held.json'))).to be(true)

    # Another writer can publish after both presence checks. The original
    # immutable hold must survive without a class-receiver logging failure.
    path = File.join(@workspace, 'successor-a-held.json')
    bytes = File.binread(path)
    allow(File).to receive(:file?).and_call_original
    allow(File).to receive(:file?).with(path).and_return(false)
    allow(File).to receive(:exist?).and_call_original
    allow(File).to receive(:exist?).with(path).and_return(false)
    expect(enrollment.continuation(job: job, root: @workspace)).to eq(held)
    expect(File.binread(path)).to eq(bytes)
  end

  it 'does not hold on a qualified repair' do
    fresh = derived_fresh_request
    parent = write_evaluation(for_request: fresh)
    write_repair(name:   "repair-#{parent[:evaluation_id]}.json",
                 record: rejected_repair_record(for_request: fresh, parent_id: parent[:evaluation_id],
                                                parent_sha256: file_digest(name: "evaluation-record-#{parent[:evaluation_id]}.json"),
                                                generation_id: '9' * 64, status: 'qualified'))

    result = enrollment.continuation(job: job, root: @workspace)
    expect(result[:status]).to eq(:derived)
    expect(File.file?(File.join(@workspace, 'successor-a-held.json'))).to be(false)
  end

  it 'does not hold when the binding parent does not match the file name' do
    fresh = derived_fresh_request
    parent = write_evaluation(for_request: fresh)
    write_repair(name:   "repair-#{parent[:evaluation_id]}.json",
                 record: rejected_repair_record(for_request: fresh, parent_id: 'f' * 64,
                                                parent_sha256: '0' * 64, generation_id: '9' * 64))

    result = enrollment.continuation(job: job, root: @workspace)
    expect(result[:status]).to eq(:derived)
  end

  it 'does not hold when the parent record bytes do not match the recorded sha256' do
    fresh = derived_fresh_request
    parent = write_evaluation(for_request: fresh)
    write_repair(name:   "repair-#{parent[:evaluation_id]}.json",
                 record: rejected_repair_record(for_request: fresh, parent_id: parent[:evaluation_id],
                                                parent_sha256: '0' * 64, generation_id: '9' * 64))

    result = enrollment.continuation(job: job, root: @workspace)
    expect(result[:status]).to eq(:derived)
  end

  it 'does not hold when the repair request differs from the episode request' do
    fresh = derived_fresh_request
    parent = write_evaluation(for_request: fresh)
    write_repair(name:   "repair-#{parent[:evaluation_id]}.json",
                 record: rejected_repair_record(for_request: request, parent_id: parent[:evaluation_id],
                                                parent_sha256: file_digest(name: "evaluation-record-#{parent[:evaluation_id]}.json"),
                                                generation_id: '9' * 64))

    result = enrollment.continuation(job: job, root: @workspace)
    expect(result[:status]).to eq(:derived)
  end
end
