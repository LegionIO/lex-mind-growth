# frozen_string_literal: true

require 'legion/extensions/mind_growth/lineage'

RSpec.describe Legion::Extensions::MindGrowth::Lineage::Ledger do
  let(:path) { File.join(Dir.tmpdir, "gaia-lineage-#{Process.pid}-#{object_id}.jsonl") }
  let(:ledger) { described_class.new(path:) }
  let(:digest) { 'a' * 64 }
  let(:common) do
    {
      base_snapshot_digest: digest,
      selection_ref:        'selection://g',
      approval_ref:         'approval://g',
      restart_proof_ref:    'restart://g',
      rollback_target:      'snapshot://g0',
      actor:                'growth-outcome-handler'
    }
  end

  after { FileUtils.rm_f(path) }

  def append(generation_id:, parent_generation_id: nil, **overrides)
    arguments = common.merge(overrides)
    arguments[:generation_id] = generation_id
    arguments[:parent_generation_id] = parent_generation_id
    ledger.append_record(**arguments, now: Time.utc(2026, 12, 25, 12))
  end

  it 'appends without mutating bytes already written' do
    append(generation_id: 'G0')
    first_line = File.readlines(path, chomp: true).first

    append(generation_id: 'G1', parent_generation_id: 'G0')

    expect(File.readlines(path, chomp: true).first).to eq(first_line)
    expect(File.readlines(path).length).to eq(2)
  end

  it 'preserves the original sorted Ruby JSON byte representation' do
    bytes = Legion::Extensions::MindGrowth::Lineage::Record.canonical_bytes({ z: "line\n/", a: nil })
    expect(bytes).to eq('{"a":null,"z":"line\n/"}')
  end

  it 'validates a G0 to G1 to G2 chain with matching parent and hash links' do
    append(generation_id: 'G0')
    append(generation_id: 'G1', parent_generation_id: 'G0')
    append(generation_id: 'G2', parent_generation_id: 'G1')

    expect(ledger.validate!).to eq(:ok)
    expect(ledger.read.map { |record| record[:generation_id] }).to eq(%w[G0 G1 G2])
  end

  it 'rejects a parent that does not match the previous generation' do
    append(generation_id: 'G0')

    expect do
      append(generation_id: 'G2', parent_generation_id: 'G1')
    end.to raise_error(
      Legion::Extensions::MindGrowth::Lineage::Record::RecordError,
      /parent_generation_id/
    )
  end

  it 'rejects a tampered record hash' do
    append(generation_id: 'G0')
    line = Legion::JSON.load(File.read(path))
    line[:actor] = 'tampered'
    File.write(path, "#{Legion::JSON.dump(line)}\n")

    error = catch_chain_error { ledger.validate! }
    expect(error.reason).to eq(:hash_mismatch)
  end

  it 'rejects a broken previous-record hash link' do
    append(generation_id: 'G0')
    append(generation_id: 'G1', parent_generation_id: 'G0')
    lines = File.readlines(path)
    second = Legion::JSON.load(lines.fetch(1))
    second[:prev_record_hash] = 'b' * 64
    second[:record_hash] = Legion::Extensions::MindGrowth::Lineage::Record.compute_hash(second)
    lines[1] = "#{Legion::JSON.dump(second)}\n"
    File.write(path, lines.join)

    error = catch_chain_error { ledger.validate! }
    expect(error.reason).to eq(:hash_link_mismatch)
  end

  it 'rejects duplicate generation IDs' do
    append(generation_id: 'G0')
    append(generation_id: 'G1', parent_generation_id: 'G0')
    lines = File.readlines(path)
    duplicate = Legion::JSON.load(lines.fetch(1))
    duplicate[:generation_id] = 'G0'
    duplicate[:parent_generation_id] = 'G0'
    duplicate[:record_hash] = Legion::Extensions::MindGrowth::Lineage::Record.compute_hash(duplicate)
    lines << "#{Legion::JSON.dump(duplicate)}\n"
    File.write(path, lines.join)

    error = catch_chain_error { ledger.validate! }
    expect(error.reason).to eq(:duplicate_generation)
  end

  it 'rejects malformed JSON' do
    File.write(path, "not-json\n")

    error = catch_chain_error { ledger.validate! }
    expect(error.reason).to eq(:malformed_record)
  end

  def catch_chain_error
    yield
    raise 'expected ChainIntegrityError'
  rescue Legion::Extensions::MindGrowth::Lineage::ChainIntegrityError => e
    e
  end
end
