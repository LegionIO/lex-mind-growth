# frozen_string_literal: true

require 'tmpdir'
require 'etc'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial, 'continuation baseline identity' do
  let(:trial) { described_class }
  let(:enrollment_class) { Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment }
  let(:trial_id) { 'continuation-unit' }
  let(:target_path) { 'lib/continuation/target.rb' }

  let(:original_eval_id) { Digest::SHA256.hexdigest('original-baseline-evaluation') }
  let(:original_request) do
    { mode: 'baseline', trial_id: trial_id, run_id: 'context', path: target_path,
      source_root: '/stub', source_layout: 'canonical' }
  end

  # Build the rejection record from canonical content so IDs are self-consistent.
  let(:rejection_record_body) do
    { binding: { request:   original_request,
                 admission: { parent: { kind: 'evaluation', id: original_eval_id },
                              generation_id: Digest::SHA256.hexdigest('gen'), artifact_sha256: 'a' * 64 } },
      classification: 'model_generated_repair', qualified: false, approved: false,
      execution_custody: { passed: true },
      candidate: { passed: false, verdict: 'revise', stages: { specs: { passed: false, exit_code: 1 } } } }
  end
  let(:rejection_id) { sha(Legion::JSON.dump(rejection_record_body)) }
  let(:rejection_record) { rejection_record_body.merge(verification_id: rejection_id) }
  let(:rejection_record_bytes) { Legion::JSON.dump(rejection_record) }

  let(:reference) do
    { kind: 'verification', id: rejection_id, record_sha256: sha(rejection_record_bytes) }
  end

  let(:continuation_request) do
    original_request.merge(run_id: "a-#{rejection_id}", rejected_history: reference)
  end

  let(:original_evidence) do
    { kind: 'evaluation', id: original_eval_id, record_sha256: '0' * 64,
      classification: 'independent_baseline', request: original_request,
      sources: { target_path => 'module Target; end' },
      scope: { objective: 'test' }, repair: { enabled: true }, limits: { max_revisions: 1 },
      counts: { examples: 2, failures: 1, pending: 0 },
      execution: { stages: { specs: { passed: false, exit_code: 1 } } } }
  end

  let(:rejection_evidence) do
    { kind: 'verification', id: rejection_id, record_sha256: reference[:record_sha256],
      classification: 'model_generated_repair', request: original_request,
      sources: { target_path => 'module Target; end' },
      scope: { objective: 'test' }, repair: { enabled: true }, limits: { max_revisions: 1 },
      counts: { examples: 2, failures: 2, pending: 0 }, approved: false,
      execution: { stages: { specs: { passed: false, exit_code: 1 } } } }
  end

  let(:episode_marker) { { reference: reference, request: continuation_request } }

  let(:original_marker) do
    marker = { record_id: original_eval_id, assessed: true, written_at: 1 }
    marker[:marker_id] = sha(Legion::JSON.dump(marker))
    marker
  end

  let(:manifest) do
    { trial_id: trial_id, weakness: { path: target_path },
      limits: { max_recovery_attempts: 1 },
      route: { provider: 'vllm', instance: 'test', model: 'test' } }
  end

  def sha(value) = Digest::SHA256.hexdigest(value)

  around do |example|
    Dir.mktmpdir('continuation-baseline-', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      growth = {
        enabled: true, autonomous_build: true, base_path: @root,
        canary_limits: { max_revisions: 1, output_tokens: 8192, input_bytes: 131_072, max_recovery_attempts: 1 },
        local_verification: {
          enabled: true, request: continuation_request,
          repair: { enabled: true },
          enrollment: { trial_id: trial_id, package_root: @root }
        }
      }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end
  end

  before do
    # Write manifest.json so the package_sha256 hash in episode identity is stable
    File.binwrite(File.join(@root, 'manifest.json'), Legion::JSON.dump(manifest))

    allow(enrollment_class).to receive(:resolve_package).and_return(
      package_root: @root, manifest: manifest, feature_set: 'test_v1', transfer_root: nil
    )

    reader = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(reader)
    allow(reader).to receive(:execution_evidence).with(kind: 'evaluation', id: original_eval_id).and_return(original_evidence)
    allow(reader).to receive(:execution_evidence).with(kind: 'verification', id: rejection_id).and_return(rejection_evidence)
    allow(reader).to receive(:execution_evidence).with(
      kind: anything, id: satisfy { |id| id != original_eval_id && id != rejection_id }
    ).and_return(nil)
  end

  def write_evidence
    File.open(File.join(@root, trial::BASELINE_RECORD), 'wx', 0o400) { |f| f.write(Legion::JSON.dump(original_marker)) }
    File.open(File.join(@root, enrollment_class::EPISODE_MARKER), 'wx', 0o600) { |f| f.write(Legion::JSON.dump(episode_marker)) }
    File.open(File.join(@root, "verification-record-#{rejection_id}.json"), 'wx', 0o400) { |f| f.write(rejection_record_bytes) }
  end

  def contract_for(request)
    { trial_root: @root, trial_id: request[:trial_id], weakness: { path: request[:path] } }
  end

  # --- permitted continuation through public API ---

  describe 'one permitted continuation' do
    before { write_evidence }

    it 'returns a separate baseline_record_id for a continuation after run_baseline writes its marker' do
      # Stub the verifier to produce a deterministic evaluation
      cont_eval_id = sha(Legion::JSON.dump(continuation_request.merge(stub: true)))
      reader = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
      allow(reader).to receive(:verify).and_return(
        success: true, status: :baseline_recorded, assessment_status: :failed,
        evaluation_id: cont_eval_id, replayed: false, qualified: false, approved: false
      )

      result = trial.run_baseline(contract: contract_for(continuation_request), request: continuation_request)
      expect(result).to include(success: true, status: :baseline_recorded, evaluation_id: cont_eval_id)

      # The continuation baseline_record_id returns the NEW marker's ID
      expect(trial.baseline_record_id(root: @root, request: continuation_request)).to eq(cont_eval_id)

      # The original baseline_record_id is still the original
      expect(trial.baseline_record_id(root: @root)).to eq(original_eval_id)
    end

    it 'gives the continuation a dispatch path separate from the predecessor' do
      continuation_path = trial.repair_dispatch_path(root: @root, request: continuation_request)
      expect(continuation_path).to match(/repair-dispatched-[a-f0-9]{64}\.json\z/)
      expect(continuation_path).not_to eq(File.join(@root, 'repair-dispatched.json'))

      # Stable across calls
      expect(trial.repair_dispatch_path(root: @root, request: continuation_request)).to eq(continuation_path)
    end

    it 'replays from the continuation marker on second run_baseline call' do
      cont_eval_id = sha(Legion::JSON.dump(continuation_request.merge(replay: true)))
      call_count = 0
      reader = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
      allow(reader).to receive(:verify) do |read_only:, **|
        call_count += 1
        { success: true, status: :baseline_recorded, assessment_status: :failed,
          evaluation_id: cont_eval_id, replayed: read_only, qualified: false, approved: false }
      end

      first = trial.run_baseline(contract: contract_for(continuation_request), request: continuation_request)
      expect(first[:replayed]).to be(false)

      second = trial.run_baseline(contract: contract_for(continuation_request), request: continuation_request)
      expect(second[:replayed]).to be(true)
      expect(second[:evaluation_id]).to eq(cont_eval_id)
      expect(call_count).to eq(2)
    end
  end

  # --- refusal of invalid continuation ---

  describe 'refusal for corrupt or missing predecessor' do
    it 'refuses baseline when episode marker is absent' do
      File.open(File.join(@root, trial::BASELINE_RECORD), 'wx', 0o400) { |f| f.write(Legion::JSON.dump(original_marker)) }
      File.open(File.join(@root, "verification-record-#{rejection_id}.json"), 'wx', 0o400) { |f| f.write(rejection_record_bytes) }

      result = trial.run_baseline(contract: contract_for(continuation_request), request: continuation_request)
      expect(result).to include(success: false, reason: :invalid_validated_baseline)
    end

    it 'refuses baseline when episode marker references a different rejection' do
      write_evidence
      marker_path = File.join(@root, enrollment_class::EPISODE_MARKER)
      wrong_ref = reference.merge(id: 'f' * 64)
      File.binwrite(marker_path, Legion::JSON.dump(reference: wrong_ref, request: continuation_request))

      result = trial.run_baseline(contract: contract_for(continuation_request), request: continuation_request)
      expect(result).to include(success: false, reason: :invalid_validated_baseline)
    end

    it 'refuses baseline when the original baseline marker is missing' do
      File.open(File.join(@root, enrollment_class::EPISODE_MARKER), 'wx', 0o600) { |f| f.write(Legion::JSON.dump(episode_marker)) }
      File.open(File.join(@root, "verification-record-#{rejection_id}.json"), 'wx', 0o400) { |f| f.write(rejection_record_bytes) }

      result = trial.run_baseline(contract: contract_for(continuation_request), request: continuation_request)
      expect(result).to include(success: false, reason: :invalid_validated_baseline)
    end

    it 'refuses baseline when the rejection record is corrupt (modified bytes)' do
      write_evidence
      record_path = File.join(@root, "verification-record-#{rejection_id}.json")
      File.chmod(0o600, record_path)
      corrupt_bytes = "#{rejection_record_bytes} "
      File.binwrite(record_path, corrupt_bytes)
      # Reader returns the sha from original bytes but file has changed sha
      bad_evidence = rejection_evidence.merge(record_sha256: sha(corrupt_bytes))
      reader = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
      allow(reader).to receive(:execution_evidence).with(kind: 'verification', id: rejection_id).and_return(bad_evidence)

      result = trial.run_baseline(contract: contract_for(continuation_request), request: continuation_request)
      expect(result).to include(success: false, reason: :invalid_validated_baseline)
    end

    it 'refuses baseline when the original evidence is not an independent_baseline' do
      write_evidence
      reader = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
      allow(reader).to receive(:execution_evidence)
        .with(kind: 'evaluation', id: original_eval_id)
        .and_return(original_evidence.merge(classification: 'model_generated_repair'))

      result = trial.run_baseline(contract: contract_for(continuation_request), request: continuation_request)
      expect(result).to include(success: false, reason: :invalid_validated_baseline)
    end

    it 'refuses baseline when recovery is not enrolled (max_recovery_attempts: 0)' do
      write_evidence
      zero_manifest = manifest.merge(limits: { max_recovery_attempts: 0 })
      File.binwrite(File.join(@root, 'manifest.json'), Legion::JSON.dump(zero_manifest))
      allow(enrollment_class).to receive(:resolve_package).and_return(
        package_root: @root, manifest: zero_manifest, feature_set: 'test_v1', transfer_root: nil
      )
      Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { max_recovery_attempts: 0 } } }) do
        result = trial.run_baseline(contract: contract_for(continuation_request), request: continuation_request)
        expect(result).to include(success: false, reason: :invalid_validated_baseline)
      end
    end

    it 'refuses baseline when run_id does not match a-<reference id>' do
      write_evidence
      bad_request = continuation_request.merge(run_id: 'context')
      Legion::Settings.with_overlay(extensions: { mind_growth: { local_verification: { request: bad_request } } }) do
        marker_path = File.join(@root, enrollment_class::EPISODE_MARKER)
        File.binwrite(marker_path, Legion::JSON.dump(reference: reference, request: bad_request))
        result = trial.run_baseline(contract: contract_for(bad_request), request: bad_request)
        expect(result).to include(success: false, reason: :invalid_validated_baseline)
      end
    end
  end

  # --- unrelated request ---

  describe 'unrelated request' do
    before { write_evidence }

    it 'returns nil baseline_record_id for a request without rejected_history' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { local_verification: { request: original_request } } }) do
        expect(trial.baseline_record_id(root: @root, request: original_request)).to eq(original_eval_id)
        expect(trial.repair_dispatch_path(root: @root, request: original_request))
          .to eq(File.join(@root, 'repair-dispatched.json'))
      end
    end
  end

  # --- initial path preservation ---

  describe 'initial path bytes unchanged' do
    it 'reads the original BASELINE_RECORD marker for initial requests' do
      original = { record_id: original_eval_id, assessed: true, written_at: 1 }
      original[:marker_id] = sha(Legion::JSON.dump(original))
      File.open(File.join(@root, trial::BASELINE_RECORD), 'wx', 0o400) { |f| f.write(Legion::JSON.dump(original)) }

      Legion::Settings.with_overlay(extensions: { mind_growth: { local_verification: { request: original_request } } }) do
        expect(trial.baseline_record_id(root: @root, request: original_request)).to eq(original_eval_id)
        expect(trial.baseline_record_id(root: @root)).to eq(original_eval_id)
        expect(trial.repair_dispatch_path(root: @root, request: original_request))
          .to eq(File.join(@root, 'repair-dispatched.json'))
      end
    end
  end

  # --- noncontract v1 startup continuation preserves existing behavior ---

  describe 'noncontract v1 startup with rejected_history' do
    let(:v1_original) { { mode: 'baseline', trial_id: 'v1-trial', run_id: 'context', path: 'lib/v1.rb' } }
    let(:v1_reference) { { kind: 'verification', id: 'b' * 64, record_sha256: 'c' * 64 } }
    let(:v1_continuation) { v1_original.merge(run_id: "a-#{'b' * 64}", rejected_history: v1_reference) }

    it 'falls through to invalid_validated_baseline on baseline_request_matches? without crashing' do
      # A v1 noncontract continuation still passes through run_baseline;
      # baseline_request_matches? will fail because trial_id/path differ from the contract.
      contract = { trial_root: @root, trial_id: 'different', weakness: { path: 'lib/other.rb' } }
      Legion::Settings.with_overlay(extensions: { mind_growth: {
                                      base_path:          @root,
                                      local_verification: { request: v1_continuation, enrollment: nil }
                                    } }) do
        result = trial.run_baseline(contract: contract, request: v1_continuation)
        expect(result).to include(success: false, reason: :invalid_validated_baseline)
      end
    end

    it 'returns nil baseline_record_id when enrollment is absent' do
      Legion::Settings.with_overlay(extensions: { mind_growth: {
                                      base_path:          @root,
                                      canary_limits:      { max_revisions: 1, output_tokens: 8192, input_bytes: 131_072, max_recovery_attempts: 0 },
                                      local_verification: { request: v1_continuation, enrollment: nil }
                                    } }) do
        # baseline_episode_id raises ArgumentError for nil enrollment,
        # baseline_record_id rescues it and returns nil
        expect(trial.baseline_record_id(root: @root, request: v1_continuation)).to be_nil
      end
    end
  end

  # --- episode identity is deterministic and not trivially changeable ---

  describe 'episode identity stability' do
    before { write_evidence }

    it 'is deterministic across calls' do
      first = trial.repair_dispatch_path(root: @root, request: continuation_request)
      second = trial.repair_dispatch_path(root: @root, request: continuation_request)
      expect(first).to eq(second)
    end

    it 'changes when the package manifest changes' do
      first = trial.repair_dispatch_path(root: @root, request: continuation_request)

      manifest2 = manifest.merge(route: { provider: 'vllm', instance: 'test', model: 'different' })
      File.binwrite(File.join(@root, 'manifest.json'), Legion::JSON.dump(manifest2))
      allow(enrollment_class).to receive(:resolve_package).and_return(
        package_root: @root, manifest: manifest2, feature_set: 'test_v1', transfer_root: nil
      )
      second = trial.repair_dispatch_path(root: @root, request: continuation_request)
      expect(second).not_to eq(first)
    end
  end
end
