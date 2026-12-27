# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/mind_growth/lineage'

RSpec.describe 'Ledger rollback-aware chain' do
  let(:path) { File.join(Dir.tmpdir, "gaia-lineage-rollback-#{Process.pid}-#{object_id}.jsonl") }
  let(:ledger) { Legion::Extensions::MindGrowth::Lineage::Ledger.new(path: path) }
  let(:digest) { 'a' * 64 }
  let(:common) do
    { base_snapshot_digest: digest, selection_ref: 'selection://g', approval_ref: 'approval://g',
      restart_proof_ref: 'restart://g', rollback_target: 'snapshot://g0', actor: 'test' }
  end

  after { FileUtils.rm_f(path) }

  def append(generation_id:, parent_generation_id: nil, event: nil, **overrides)
    ledger.append_record(**common, **overrides, generation_id: generation_id,
                                                parent_generation_id: parent_generation_id,
                                                event: event, now: Time.utc(2026, 12, 26, 12))
  end

  it 'allows a generation after a rollback event to parent to the restored generation' do
    append(generation_id: 'G1', rollback_target: 'G1')
    append(generation_id: 'G2', parent_generation_id: 'G1', rollback_target: 'G1')
    append(generation_id: 'EV', parent_generation_id: 'G2', rollback_target: 'G1', event: 'rollback')
    append(generation_id: 'G2b', parent_generation_id: 'G1', rollback_target: 'G1')

    expect(ledger.validate!).to eq(:ok)
    expect(ledger.read.map { |r| r[:generation_id] }).to eq(%w[G1 G2 EV G2b])
  end

  it 'allows a reselection event after a rollback and a generation parented to the reselected generation' do
    append(generation_id: 'G1', rollback_target: 'G1')
    append(generation_id: 'G2', parent_generation_id: 'G1', rollback_target: 'G1')
    append(generation_id: 'EV1', parent_generation_id: 'G2', rollback_target: 'G1', event: 'rollback')
    append(generation_id: 'EV2', parent_generation_id: 'EV1', rollback_target: 'G2', event: 'reselection')
    append(generation_id: 'G3', parent_generation_id: 'G2', rollback_target: 'G2')

    expect(ledger.validate!).to eq(:ok)
    expect(ledger.read.map { |r| r[:generation_id] }).to eq(%w[G1 G2 EV1 EV2 G3])
  end

  it 'rejects an event whose target is not in the chain' do
    append(generation_id: 'G1', rollback_target: 'G1')

    expect do
      append(generation_id: 'EV', parent_generation_id: 'G1', rollback_target: 'G99', event: 'rollback')
    end.to raise_error(Legion::Extensions::MindGrowth::Lineage::Record::RecordError, /event target must exist/)
  end

  it 'rejects a generation with the wrong parent after a rollback event' do
    append(generation_id: 'G1', rollback_target: 'G1')
    append(generation_id: 'G2', parent_generation_id: 'G1', rollback_target: 'G1')
    append(generation_id: 'EV', parent_generation_id: 'G2', rollback_target: 'G1', event: 'rollback')

    expect do
      append(generation_id: 'G3', parent_generation_id: 'G2', rollback_target: 'G2')
    end.to raise_error(Legion::Extensions::MindGrowth::Lineage::Record::RecordError, /parent_generation_id/)
  end

  it 'preserves the existing linear chain behavior when no events are present' do
    append(generation_id: 'G0', rollback_target: 'G0')
    append(generation_id: 'G1', parent_generation_id: 'G0', rollback_target: 'G0')
    append(generation_id: 'G2', parent_generation_id: 'G1', rollback_target: 'G1')

    expect(ledger.validate!).to eq(:ok)
    expect(ledger.read.map { |r| r[:generation_id] }).to eq(%w[G0 G1 G2])
  end

  it 'still rejects a parent mismatch without events' do
    append(generation_id: 'G0', rollback_target: 'G0')

    expect do
      append(generation_id: 'G2', parent_generation_id: 'G1', rollback_target: 'G1')
    end.to raise_error(Legion::Extensions::MindGrowth::Lineage::Record::RecordError, /parent_generation_id/)
  end
end
