# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/held_decision'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::HeldDecision do
  around do |example|
    Dir.mktmpdir('held-decision-') do |directory|
      @root = directory
      example.run
    end
  end

  let(:held_id) { 'a' * 64 }
  let(:held_sha) { 'b' * 64 }
  let(:held_reference) { { kind: 'verification', id: held_id, record_sha256: held_sha } }

  def write_held_receipt(reference: held_reference, status: 'held', reason: 'continuation_rejected')
    path = File.join(@root, 'successor-a-held.json')
    File.write(path, Legion::JSON.dump({ success: false, status: status, reason: reason, reference: reference }))
    path
  end

  it 'persists the owner decision bound to the exact held verification and rejects a second answer' do
    held_path = write_held_receipt
    held_bytes_before = File.binread(held_path)

    first = described_class.new(root: @root).record(
      reference: held_reference, decision: 'accept_negative', decided_by: 'owner-1'
    )
    expect(first).to include(success: true, status: 'decided', decision: 'accept_negative', decided_by: 'owner-1')
    expect(first[:reference]).to eq(held_reference)

    # The decision is bound to the held verification identity.
    read = described_class.new(root: @root).read(reference: held_reference)
    expect(read).to include(success: true, status: 'decided', decision: 'accept_negative')
    expect(read[:reference]).to eq(held_reference)

    # Dedup: a second decision for the SAME held verification is rejected, and
    # the first decision is retained unchanged.
    second = described_class.new(root: @root).record(
      reference: held_reference, decision: 'source_next_weakness', decided_by: 'owner-2'
    )
    expect(second).to include(success: false, status: :rejected, reason: :decision_already_recorded)
    expect(described_class.new(root: @root).read(reference: held_reference)[:decision]).to eq('accept_negative')

    # Held evidence is preserved: the held receipt is never modified.
    expect(File.binread(held_path)).to eq(held_bytes_before)
  end

  it 'rejects a stale answer bound to a different verification identity' do
    write_held_receipt
    stale = { kind: 'verification', id: 'c' * 64, record_sha256: 'd' * 64 }

    result = described_class.new(root: @root).record(
      reference: stale, decision: 'accept_negative', decided_by: 'owner-1'
    )
    expect(result).to include(success: false, status: :rejected, reason: :stale_answer)
    expect(File.exist?(File.join(@root, 'successor-owner-decision.json'))).to be(false)
  end

  it 'does not record a decision when there is no terminal hold receipt' do
    result = described_class.new(root: @root).record(
      reference: held_reference, decision: 'accept_negative', decided_by: 'owner-1'
    )
    expect(result).to include(success: false, status: :rejected, reason: :no_held_receipt)
  end

  it 'does not record a decision for a non-held receipt' do
    write_held_receipt(status: 'completed', reason: 'none')
    result = described_class.new(root: @root).record(
      reference: held_reference, decision: 'accept_negative', decided_by: 'owner-1'
    )
    expect(result).to include(success: false, status: :rejected, reason: :no_held_receipt)
  end

  it 'rejects an invalid reference, decision, or decider before creating any artifact' do
    write_held_receipt
    decision = described_class.new(root: @root)

    expect(decision.record(reference: { kind: 'evaluation', id: held_id, record_sha256: held_sha },
                           decision: 'accept_negative', decided_by: 'o')).to include(reason: :invalid_reference)
    expect(decision.record(reference: held_reference, decision: 'Not A Value', decided_by: 'o'))
      .to include(reason: :invalid_decision)
    expect(decision.record(reference: held_reference, decision: 'accept_negative', decided_by: '  '))
      .to include(reason: :invalid_decided_by)
    expect(Dir.children(@root)).to eq(['successor-a-held.json'])
  end

  it 'returns nil when reading a decision bound to a stale verification' do
    write_held_receipt
    described_class.new(root: @root).record(reference: held_reference, decision: 'accept_negative', decided_by: 'o')

    stale = { kind: 'verification', id: 'e' * 64, record_sha256: 'f' * 64 }
    expect(described_class.new(root: @root).read(reference: stale)).to be(nil)
  end
end
