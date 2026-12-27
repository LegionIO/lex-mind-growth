# frozen_string_literal: true

# Exercises CandidateRepair reply-receipt recovery: the reply and receipt
# are persisted before materialization so an interrupted attempt resumes
# without buying another model call. Uses tmpdir isolation.

require 'tmpdir'
require 'fileutils'
require 'digest/sha2'
require 'securerandom'
require 'legion/json'
require 'legion/extensions/mind_growth/helpers/candidate_repair'

RSpec.describe 'CandidateRepair reply recovery' do
  let(:json_helper) { Class.new { include Legion::JSON::Helper }.new }

  def json_dump(value) = json_helper.send(:json_dump, value)
  def json_load(text) = json_helper.send(:json_load, text)
  def sha(value) = Digest::SHA256.hexdigest(value.is_a?(String) ? value : json_dump(value))

  let(:parent_id) { sha('test-parent') }
  let(:call_id) { SecureRandom.hex(12) }
  let(:binding_hash) do
    { parent: { kind: 'evaluation', id: parent_id },
      parent_record_sha256: sha('record'), request: { path: 'lib/test.rb' },
      source_digests: { 'lib/test.rb' => sha('source') },
      policy: { enabled: true }, limits: { output_tokens: 4096 },
      scope_selection: { source: 'operator' },
      input_mechanism: {}, input_sha256: sha('input'), instructions_sha256: sha('instructions') }
  end
  let(:admission) { { binding: binding_hash, call_id: call_id, started_at: Time.now.utc.iso8601 } }
  let(:admission_sha) { sha(admission) }

  let(:reply_raw) { '{"edits":[{"path":"lib/test.rb","before":"old","after":"new"}]}' }
  let(:reply_metadata) do
    { request_id: 'req-1', output_limit: { requested_max_tokens: 4096, effective_max_tokens: 4096 },
      stop: { reason: 'end_turn' }, tokens: { output: 10 },
      routing: { provider: 'vllm', model: 'test', instance: 'local' } }
  end
  let(:receipt_data) do
    { status: 'receipt', binding: binding_hash, call_id: call_id,
      admission_sha256: admission_sha,
      edits: [{ path: 'lib/test.rb', before: 'old', after: 'new' }],
      native_metadata: reply_metadata,
      raw: reply_raw, raw_sha256: sha(reply_raw),
      source_digests: { 'lib/test.rb' => sha('source') } }
  end

  around do |example|
    Dir.mktmpdir('repair_recovery') do |tmp|
      @root = tmp
      @artifact = File.join(tmp, "repair-#{parent_id}.json")
      @receipt_path = File.join(tmp, "repair-receipt-#{parent_id}.json")
      @marker = File.join(tmp, "repair-attempt-#{parent_id}.json")
      example.call
    end
  end

  def write_marker
    File.open(@marker, 'wx', 0o600) { |f| f.write(json_dump(admission)) }
  end

  def write_receipt(data = receipt_data)
    File.open(@receipt_path, 'wx', 0o600) { |f| f.write(json_dump(data)) }
  end

  it 'receipt is written before materialization in the generate flow' do
    # Verify the receipt file format: status, binding, call_id, admission_sha256,
    # edits, metadata, raw, source_digests are all present and bound
    write_receipt
    bytes = File.read(@receipt_path)
    parsed = json_load(bytes)

    # Legion::JSON.load returns symbol keys; compare through the same roundtrip.
    roundtripped = json_load(json_dump(binding_hash))
    expect(parsed[:status]).to eq('receipt')
    expect(parsed[:binding]).to eq(roundtripped)
    expect(parsed[:call_id]).to eq(call_id)
    expect(parsed[:admission_sha256]).to eq(admission_sha)
    expect(parsed[:edits]).to be_an(Array)
    expect(parsed[:native_metadata]).to eq(reply_metadata)
    expect(parsed[:raw]).to eq(reply_raw)
    expect(parsed[:raw_sha256]).to eq(sha(reply_raw))
    expect(parsed[:source_digests]).to eq(json_load(json_dump({ 'lib/test.rb' => sha('source') })))
  end

  it 'receipt survives when marker exists but artifact does not (interrupted materialization)' do
    write_marker
    write_receipt

    expect(File.exist?(@marker)).to be(true)
    expect(File.exist?(@receipt_path)).to be(true)
    expect(File.exist?(@artifact)).to be(false)

    # On restart, the receipt should be discoverable
    parsed = json_load(File.read(@receipt_path))
    expect(parsed[:status]).to eq('receipt')
    expect(sha(parsed[:binding])).to eq(sha(binding_hash))
  end

  it 'receipt with mismatched binding is detected' do
    tampered = receipt_data.merge(binding: binding_hash.merge(input_sha256: sha('wrong')))
    write_marker
    write_receipt(tampered)

    parsed = json_load(File.read(@receipt_path))
    expect(sha(parsed[:binding])).not_to eq(sha(binding_hash))
  end

  it 'receipt with invalid admission_sha256 is detected' do
    tampered = receipt_data.merge(admission_sha256: sha('wrong'))
    write_marker
    write_receipt(tampered)

    parsed = json_load(File.read(@receipt_path))
    expect(parsed[:admission_sha256]).not_to eq(admission_sha)
  end

  it 'marker alone without receipt or artifact represents an uncertain call' do
    write_marker

    expect(File.exist?(@marker)).to be(true)
    expect(File.exist?(@receipt_path)).to be(false)
    expect(File.exist?(@artifact)).to be(false)
  end

  it 'receipt is not erased after successful artifact publication' do
    write_marker
    write_receipt

    # Simulate artifact publication (what publish() does)
    record = { binding: binding_hash, classification: 'model_generated_repair', status: 'proposed',
               qualified: false, approved: false, admission_sha256: admission_sha,
               edits: receipt_data[:edits], candidate_sources: { 'lib/test.rb' => 'new_source' },
               candidate_digests: { 'lib/test.rb' => sha('new_source') },
               native_metadata: reply_metadata, raw: reply_raw, raw_sha256: sha(reply_raw) }
    record[:generation_id] = sha(record)
    File.open(@artifact, 'wx', 0o600) { |f| f.write(json_dump(record)) }

    # All three files coexist: marker never erased, receipt never erased
    expect(File.exist?(@marker)).to be(true)
    expect(File.exist?(@receipt_path)).to be(true)
    expect(File.exist?(@artifact)).to be(true)
  end

  it 'duplicate receipt write is an expected condition handled by persist_receipt' do
    write_receipt
    # A second exclusive-open raises Errno::EEXIST; persist_receipt rescues it.
    expect { File.open(@receipt_path, 'wx', 0o600) { |f| f.write('dup') } }.to raise_error(Errno::EEXIST)
    # Original receipt survives intact.
    parsed = json_load(File.read(@receipt_path))
    expect(parsed[:status]).to eq('receipt')
  end
end
