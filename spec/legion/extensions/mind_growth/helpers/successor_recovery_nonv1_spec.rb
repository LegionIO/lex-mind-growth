# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/successor_recovery'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorRecovery, 'non-v1 target resolution' do
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:reference) do
    { generation_id: 'c' * 64, selection_id: 'd' * 64, manifest_sha256: 'e' * 64, worker_id: 'worker' }
  end

  let(:v1_feedback_path) { Legion::Extensions::MindGrowth::Helpers::LocalAdoption::FEEDBACK_TARGET }
  let(:v2_features) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v2') }
  let(:v2_feedback_path) { v2_features.fetch('feedback')[:path] }

  around do |example|
    Dir.mktmpdir('successor-recovery-nonv1-') do |directory|
      @root = File.realpath(directory)
      example.run
    end
  end

  def write_evidence!(parent:)
    File.binwrite(File.join(@root, 'recursion-evidence.json'), Legion::JSON.dump(base: { parent: parent }))
  end

  # ── Non-v1 proof target resolution ──────────────────────────────

  it 'rejects recovery when proof request path does not match the v2 feedback target' do
    verification = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification)
    attempt = instance_double(Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verification)
    allow(Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt).to receive(:new).and_return(attempt)

    # Proof uses v1 feedback path, but loaded says v2
    proof = { kind: 'evaluation', id: parent[:id], record_sha256: parent[:record_sha256],
              request: { path: v1_feedback_path, selected_baseline: reference },
              scope: {}, repair: {} }
    allow(verification).to receive(:execution_evidence).with(kind: parent[:kind], id: parent[:id]).and_return(proof)
    allow(attempt).to receive(:authenticated_parent).with(reference: parent).and_return(proof)
    write_evidence!(parent: parent)

    loaded = { loaded: true, pid: Process.pid, generation_id: '2' * 64, parent_generation_id: reference[:generation_id],
               rollback_target: reference[:generation_id], verification_id: '4' * 64,
               reference: reference.merge(generation_id: '2' * 64), worker_id: 'worker', source_set_sha256: '6' * 64,
               feature_set: 'mind_growth_context_v2' }
    result = described_class.new(root: @root).advance(loaded: loaded)

    expect(result).to include(success: false, status: :held, terminal: true, reason: :invalid_recovery_parent)
  end

  it 'accepts recovery proof when request path matches the v2 feedback target' do
    verification = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification)
    attempt = instance_double(Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verification)
    allow(Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt).to receive(:new).and_return(attempt)

    proof = { kind: 'evaluation', id: parent[:id], record_sha256: parent[:record_sha256],
              request: { path: v2_feedback_path, selected_baseline: reference },
              scope: {}, repair: {},
              selected_baseline: { reference: reference, source_set_sha256: '1' * 64 } }
    allow(verification).to receive(:execution_evidence).with(kind: parent[:kind], id: parent[:id]).and_return(proof)
    allow(verification).to receive(:verified).and_return(nil)
    allow(attempt).to receive(:authenticated_parent).with(reference: parent).and_return(proof)
    write_evidence!(parent: parent)

    loaded = { loaded: true, pid: Process.pid, generation_id: '2' * 64, parent_generation_id: reference[:generation_id],
               rollback_target: reference[:generation_id], verification_id: '4' * 64,
               reference: reference.merge(generation_id: '2' * 64), worker_id: 'worker', source_set_sha256: '6' * 64,
               feature_set: 'mind_growth_context_v2' }
    result = described_class.new(root: @root).advance(loaded: loaded)

    # Proof accepted — continues past recovery_proof to successor check, which holds
    expect(result[:reason]).not_to eq(:invalid_recovery_parent)
    expect(result).to include(success: false, status: :held, terminal: true)
  end

  # ── Wrong identity: fail closed ──────────────────────────────────

  it 'fails closed when loaded feature_set is v1 but proof targets v2 feedback file' do
    verification = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification)
    attempt = instance_double(Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verification)
    allow(Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt).to receive(:new).and_return(attempt)

    # Proof uses v2 path, loaded says v1 (or nil — defaults to v1)
    proof = { kind: 'evaluation', id: parent[:id], record_sha256: parent[:record_sha256],
              request: { path: v2_feedback_path, selected_baseline: reference },
              scope: {}, repair: {},
              selected_baseline: { reference: reference, source_set_sha256: '1' * 64 } }
    allow(verification).to receive(:execution_evidence).with(kind: parent[:kind], id: parent[:id]).and_return(proof)
    allow(attempt).to receive(:authenticated_parent).with(reference: parent).and_return(proof)
    write_evidence!(parent: parent)

    loaded = { loaded: true, pid: Process.pid, generation_id: '2' * 64, parent_generation_id: reference[:generation_id],
               rollback_target: reference[:generation_id], verification_id: '4' * 64,
               reference: reference.merge(generation_id: '2' * 64), worker_id: 'worker', source_set_sha256: '6' * 64 }
    # feature_set nil => defaults to v1
    result = described_class.new(root: @root).advance(loaded: loaded)

    expect(result).to include(success: false, status: :held, terminal: true, reason: :invalid_recovery_parent)
  end

  # ── Probe artifact feature_set mismatch ──────────────────────────

  it 'rejects a probe artifact whose feature_set differs from the loaded worker' do
    recovery = described_class.new(root: @root)
    recovery.instance_variable_set(:@feature_set, 'mind_growth_context_v2')

    artifact_data = { pid: Process.pid, reference: reference, feature_set: 'mind_growth_context_v1',
                      source_set_sha256: '1' * 64, input_sha256: 'f' * 64,
                      mechanism: { request_input:  { output_sha256: 'f' * 64 },
                                   location_input: { output_sha256: 'f' * 64 } } }
    bytes = Legion::JSON.dump(artifact_data)
    digest = Digest::SHA256.hexdigest(bytes)
    path = File.join(@root, "successor-invocation-#{digest}.json")
    File.binwrite(path, bytes)

    probe_double = instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorProbe)
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorProbe).to receive(:new).and_return(probe_double)
    allow(probe_double).to receive(:call).and_return(success: true, invocation: File.realpath(path))

    loaded = { pid: Process.pid, reference: reference, source_set_sha256: '1' * 64 }
    observation = recovery.send(:probe, loaded: loaded)
    expect(observation).to be_nil
  end
end
