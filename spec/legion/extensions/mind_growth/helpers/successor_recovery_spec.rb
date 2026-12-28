# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/successor_recovery'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorRecovery do
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:reference) do
    { generation_id: 'c' * 64, selection_id: 'd' * 64, manifest_sha256: 'e' * 64, worker_id: 'worker' }
  end
  let(:feedback_path) { Legion::Extensions::MindGrowth::Helpers::LocalAdoption::FEEDBACK_TARGET }
  let(:proof) do
    { kind: 'evaluation', id: parent[:id], record_sha256: parent[:record_sha256],
      request: { path: feedback_path, selected_baseline: reference },
      scope: { path: feedback_path, source_sha256: 'f' * 64, task: 'Preserve the contract.', statements: [] },
      repair: { enabled: true, scope: { path: feedback_path, source_sha256: 'f' * 64, task: 'Preserve the contract.', statements: [] } },
      selected_baseline: { reference: reference, source_set_sha256: '1' * 64 } }
  end

  around do |example|
    Dir.mktmpdir('successor-recovery-') do |directory|
      @root = directory
      example.run
    end
  end

  it 'returns a terminal held result for an invalid cold worker and replays it unchanged' do
    recovery = described_class.new(root: @root)

    first = recovery.advance(loaded: { loaded: true, pid: Process.pid + 1 })
    second = recovery.advance(loaded: { loaded: true, pid: Process.pid + 2 })

    expect(first).to include(success: false, status: :held, terminal: true, reason: :invalid_cold_worker)
    expect(second).to eq(first)
  end

  it 'rejects a selected successor whose parent generation is not the real B parent' do
    verification = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification)
    attempt = instance_double(Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verification)
    allow(verification).to receive(:execution_evidence).with(kind: parent[:kind], id: parent[:id]).and_return(proof)
    allow(Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt).to receive(:new).and_return(attempt)
    allow(attempt).to receive(:authenticated_parent).with(reference: parent).and_return(proof)
    File.binwrite(File.join(@root, 'recursion-evidence.json'), Legion::JSON.dump(base: { parent: parent }))

    loaded = { loaded: true, pid: Process.pid, generation_id: '2' * 64, parent_generation_id: '3' * 64,
               rollback_target: '3' * 64, verification_id: '4' * 64, candidate_sha256: '5' * 64,
               reference: reference.merge(generation_id: '2' * 64), worker_id: 'worker', source_set_sha256: '6' * 64 }
    result = described_class.new(root: @root).advance(loaded: loaded)

    expect(result).to include(success: false, status: :held, terminal: true, reason: :wrong_successor)
  end

  # ── Fresh episode on recovery ────────────────────────────────────

  let(:terminal_state) do
    { status: 'recovered', terminal: true, reason: 'original_behavior_restored',
      parent: parent,
      original: { pid: 111, behavior: { input_sha256: 'o' * 64 } },
      successor: { reference: reference.merge(generation_id: '2' * 64),
                   verification_id: '4' * 64, source_set_sha256: '6' * 64 },
      rollback: { generation_id: reference[:generation_id],
                  selected_manifest_sha256: 'e' * 64, source_set_sha256: '1' * 64,
                  rolled_back_from: '2' * 64 },
      restoration: { pid: 333, behavior: { input_sha256: 'o' * 64 } } }
  end

  def write_terminal!(state = terminal_state)
    File.write(File.join(@root, 'successor-recovery.json'), Legion::JSON.dump(state))
  end

  it 'starts a fresh episode when a distinct child of the restored parent is loaded (branch a)' do
    write_terminal!
    adoption = instance_double(Legion::Extensions::MindGrowth::Helpers::LocalAdoption)
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:new).and_return(adoption)
    allow(adoption).to receive(:pending_selection).and_return(
      success: true, status: :rolled_back, generation_id: reference[:generation_id]
    )

    new_child = { loaded: true, pid: Process.pid, generation_id: '7' * 64,
                  parent_generation_id: reference[:generation_id],
                  reference: { generation_id: '7' * 64 },
                  verification_id: '8' * 64, source_set_sha256: '9' * 64 }
    result = described_class.new(root: @root).advance(loaded: new_child)

    # New episode started: the state is no longer 'recovered' terminal replay
    expect(result[:status]).not_to eq(:recovered)
    # History was appended
    history = File.join(@root, 'successor-recovery-history.jsonl')
    expect(File).to exist(history)
    lines = File.readlines(history)
    expect(lines.size).to eq(1)
    expect(Legion::JSON.load(lines.first)).to include(status: 'recovered', terminal: true)
  end

  it 'starts a fresh episode when G2 is reselected and a distinct child is loaded (branch b)' do
    write_terminal!
    adoption = instance_double(Legion::Extensions::MindGrowth::Helpers::LocalAdoption)
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:new).and_return(adoption)
    # G2 was reselected via retention activation
    allow(adoption).to receive(:pending_selection).and_return(
      success: true, status: :active, generation_id: '2' * 64
    )

    new_child = { loaded: true, pid: Process.pid, generation_id: 'n' * 64,
                  parent_generation_id: '2' * 64,
                  reference: { generation_id: 'n' * 64 },
                  verification_id: 'q' * 64, source_set_sha256: 'r' * 64 }
    result = described_class.new(root: @root).advance(loaded: new_child)

    expect(result[:status]).not_to eq(:recovered)
    expect(File).to exist(File.join(@root, 'successor-recovery-history.jsonl'))
  end

  it 'blocks replay when the same successor identity is loaded again' do
    write_terminal!
    adoption = instance_double(Legion::Extensions::MindGrowth::Helpers::LocalAdoption)
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:new).and_return(adoption)
    allow(adoption).to receive(:pending_selection).and_return(
      success: true, status: :rolled_back, generation_id: reference[:generation_id]
    )

    # Same successor identity as the drilled one
    replay = { loaded: true, pid: Process.pid, generation_id: '2' * 64,
               parent_generation_id: reference[:generation_id],
               reference: reference.merge(generation_id: '2' * 64),
               verification_id: '4' * 64, source_set_sha256: '6' * 64 }
    result = described_class.new(root: @root).advance(loaded: replay)

    expect(result).to include(status: :recovered, terminal: true)
    expect(File).not_to exist(File.join(@root, 'successor-recovery-history.jsonl'))
  end

  it 'blocks fresh episode when the active selection is unavailable' do
    write_terminal!
    adoption = instance_double(Legion::Extensions::MindGrowth::Helpers::LocalAdoption)
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:new).and_return(adoption)
    allow(adoption).to receive(:pending_selection).and_return(success: false, status: :held)

    new_child = { loaded: true, pid: Process.pid, generation_id: '7' * 64,
                  parent_generation_id: reference[:generation_id],
                  reference: { generation_id: '7' * 64 },
                  verification_id: '8' * 64, source_set_sha256: '9' * 64 }
    result = described_class.new(root: @root).advance(loaded: new_child)

    expect(result).to include(status: :recovered, terminal: true)
  end
end
