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

  it 'releases the state claim during observation and holds an uncertain original invocation' do
    recovery = described_class.new(root: @root)
    loaded = { pid: Process.pid, reference: reference }
    allow(recovery).to receive(:advance_locked) do
      File.open(File.join(@root, 'successor-recovery.json.lock'), File::RDONLY | File::NOFOLLOW) do |file|
        expect(file.flock(File::LOCK_EX | File::LOCK_NB)).to be_truthy
      end
      expect(described_class.new(root: @root).advance(loaded: loaded)).to include(reason: :recovery_return_unavailable, terminal: false)
      raise SystemExit, 1
    end

    expect { recovery.advance(loaded: loaded) }.to raise_error(SystemExit)
    expect(described_class.new(root: @root).advance(loaded: loaded)).to include(reason: :recovery_return_unavailable, terminal: false)
    expect(recovery).to have_received(:advance_locked).once
  end

  [true, false].each do |complete|
    it "#{complete ? 'reconciles final' : 'preserves intermediate'} state written before claim completion" do
      attempt = 'e' * 24
      state = { status: 'restart_required', terminal: false, reason: 'activation_recorded',
                recovery_claim: { attempt_id: attempt, complete: complete } }
      path = File.join(@root, 'successor-recovery.json')
      bytes = Legion::JSON.dump(state)
      File.binwrite(path, bytes)
      File.binwrite("#{path}.lock", Legion::JSON.dump({ schema_version: 1, attempt_id: attempt, state_sha256: 'a' * 64 }))
      result = described_class.new(root: @root).advance(loaded: { loaded: false })
      expect(result).to include(reason: complete ? :invalid_cold_worker : :recovery_return_unavailable, terminal: complete)
      expect(File.binread(path)).to eq(bytes) unless complete
    end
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

  # Completed drills remain evidence of their original trial.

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

  it 'preserves the completed trial when a later child arrives with stale selection evidence' do
    write_terminal!
    path = File.join(@root, 'successor-recovery.json')
    original = File.binread(path)
    adoption = instance_double(Legion::Extensions::MindGrowth::Helpers::LocalAdoption)
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:new).and_return(adoption)
    allow(adoption).to receive(:pending_selection).and_return(
      success: true, status: :active, generation_id: reference[:generation_id]
    )

    new_child = { loaded: true, pid: Process.pid, generation_id: '7' * 64,
                  parent_generation_id: reference[:generation_id],
                  reference: { generation_id: '7' * 64 },
                  verification_id: '8' * 64, source_set_sha256: '9' * 64 }
    result = described_class.new(root: @root).advance(loaded: new_child)

    expect(result).to include(success: true, status: :recovered, terminal: true)
    expect(File.binread(path)).to eq(original)
    expect(File).not_to exist(File.join(@root, 'successor-recovery-history.jsonl'))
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
