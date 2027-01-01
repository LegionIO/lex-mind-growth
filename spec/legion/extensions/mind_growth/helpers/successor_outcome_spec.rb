# frozen_string_literal: true

require 'digest/sha2'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/successor_outcome'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome do
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }

  around do |example|
    Dir.mktmpdir('successor-outcome-') do |directory|
      @root = directory
      example.run
    end
  end

  it 'retains missing evidence as one terminal outcome and replays it unchanged' do
    outcome = described_class.new(root: @root)
    first = outcome.record(comparison: { success: false, status: 'unassessed' }, proposals: {}, parent: parent)
    second = outcome.record(comparison: { success: true, status: 'win' }, proposals: {}, parent: parent)

    expect(first).to include(success: false, status: :missing, promotable: false, reason: :missing_evidence)
    expect(second).to eq(first)
    expect(Dir.glob(File.join(@root, 'successor-outcome-*.json')).size).to eq(1)
  end

  it 'refuses to credit an earlier worker invocation to a restarted process' do
    root = File.realpath(@root)
    path = File.join(root, 'invocation.json')
    loaded = { loaded: true, pid: Process.pid, generation_id: 'c' * 64, reference: { generation_id: 'c' * 64 },
               source_set_sha256: 'd' * 64, loaded_sources: {}, selection_path: File.join(root, 'selection.json'),
               selected_manifest_path: File.join(root, 'manifest.json'), verification_id: 'e' * 64 }
    context = { parent: parent, producer_pid: Process.pid + 1, loaded: loaded.slice(:reference, :source_set_sha256) }
    File.write(path, Legion::JSON.dump({ binding: { comparison_execution: context, input_sha256: 'f' * 64, input_mechanism: {} } }))

    result = described_class.new(root: root).record_activation(loaded: loaded, invocation: path)
    expect(result).to include(success: false, promotable: false, reason: :activation_mismatch)
    expect(File.exist?(File.join(root, 'lineage.jsonl'))).to be(false)
  end

  it 'rejects a non-evaluation parent before creating an artifact' do
    result = described_class.new(root: @root).record(
      comparison: { success: true, status: 'win' }, proposals: {}, parent: { kind: 'verification', id: 'a' * 64, record_sha256: 'b' * 64 }
    )

    expect(result).to include(success: false, status: :invalid, reason: :invalid_parent, promotable: false)
    expect(Dir.children(@root)).to be_empty
  end

  it 'rejects a comparison result whose supplied identities do not match native records' do
    outcome = described_class.new(root: @root)
    plan = { id: 'plan' }
    scorecard = { id: 'scorecard', record_sha256: 'c' * 64, payload: { status: 'scored' } }
    decision = { id: 'decision', record_sha256: 'd' * 64, payload: { status: 'win', reason: nil } }
    descriptor = {
      plan_id: plan[:id], scorecard_id: scorecard[:id], decision_id: decision[:id],
      base: { parent: parent, source_sha256: 'e' * 64 }
    }
    input = {
      parent: parent, status: 'win',
      decision: { plan_id: plan[:id], decision_id: decision[:id], record_sha256: 'f' * 64, status: 'win', reason: nil },
      scorecard: { plan_id: plan[:id], scorecard_id: scorecard[:id], record_sha256: 'g' * 64, status: 'scored' }
    }

    expect do
      outcome.send(
        :validate_descriptor!, descriptor: descriptor, input: input, plan: plan, scorecard: scorecard, decision: decision
      )
    end.to raise_error(described_class::InvalidEvidence, 'comparison result identity mismatch')
  end
end
