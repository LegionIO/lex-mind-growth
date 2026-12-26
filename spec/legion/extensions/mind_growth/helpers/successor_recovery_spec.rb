# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/successor_recovery'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorRecovery do
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:reference) do
    { generation_id: 'c' * 64, selection_id: 'd' * 64, manifest_sha256: 'e' * 64, worker_id: 'worker' }
  end
  let(:proof) do
    { kind: 'evaluation', id: parent[:id], record_sha256: parent[:record_sha256],
      request: { path: described_class::TARGET, selected_baseline: reference },
      scope: { path: described_class::TARGET, source_sha256: 'f' * 64, task: 'Preserve the contract.', statements: [] },
      repair: { enabled: true, scope: { path: described_class::TARGET, source_sha256: 'f' * 64, task: 'Preserve the contract.', statements: [] } },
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
end
