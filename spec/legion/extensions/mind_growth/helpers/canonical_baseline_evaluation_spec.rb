# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'legion/extensions/eval'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateVerification, 'canonical baseline enrollment' do
  around do |example|
    Dir.mktmpdir('canonical-baseline') do |directory|
      @root = File.realpath(directory)
      @target = 'lib/canonical_baseline/target.rb'
      @context = 'lib/canonical_baseline/context.rb'
      @marker = 'SCUSTODY_PRIVATE_DEPENDENCY_35_NEVER_PROJECT'
      @source = "require 'canonical_baseline/context'\nmodule CanonicalBaseline\n  def self.value(**) = false\nend\n"
      @readonly = "# #{@marker}\nmodule CanonicalBaseline; READY = true; end\n"
      @source_root = File.join(@root, 'source')
      FileUtils.mkdir_p(File.dirname(File.join(@source_root, @target)))
      File.write(File.join(@source_root, @target), @source)
      source_sha = Digest::SHA256.hexdigest(@source)
      scope = { source: 'operator', asset: { kind: 'behavioral_fixture', id: 'canonical-unit', sha256: source_sha },
                objective: 'Meet the independently pinned behavior.', files: [{ path: @target, sha256: source_sha }] }
      spec = <<~RUBY
        require 'digest/sha2'
        RSpec.describe('canonical baseline') do
          it 'keeps the real source and measures its behavior' do
            expect(CanonicalBaseline::READY).to be(true)
            path = CanonicalBaseline.method(:value).source_location.first
            expect(File.realpath(path)).to eq(File.realpath('lib/canonical_baseline/target.rb'))
            expect(Digest::SHA256.file(path).hexdigest).to eq(#{source_sha.inspect})
            expect(CanonicalBaseline.value).to be(true)
          end
        end
      RUBY
      document = { schema_version: 1, readonly_sources: [{ path: @context, source: @readonly, sha256: Digest::SHA256.hexdigest(@readonly) }] }
      inputs = { scope: Legion::JSON.dump(scope), spec: spec, prelude: "# frozen_string_literal: true\n",
                 verification_dependencies: Legion::JSON.dump(document) }
      @request = { mode: 'baseline', trial_id: 'canonical-unit', run_id: 'first', path: @target,
                   source_root: @source_root, source_layout: 'canonical' }
      inputs.each do |name, bytes|
        path = File.join(@root, "#{name}.json")
        File.write(path, bytes)
        @request[:"#{name}_path"] = path
        @request[:"#{name}_sha256"] = Digest::SHA256.hexdigest(bytes)
      end
      native = './spec/generated_spec.rb[1:1]'
      mapping = { spec_sha256: @request[:spec_sha256], prelude_sha256: @request[:prelude_sha256], source_sha256: source_sha,
                  verifier_sha256: @request[:spec_sha256], case_manifest_sha256: @request[:scope_sha256],
                  required_pending: 0, required_suite_errors: 0, required_example_count: 1,
                  required_checks: [{ check_id: 'canonical.a', native_rspec_id: native,
                                      opaque_example_id: Digest::SHA256.hexdigest(Legion::JSON.dump([@request[:spec_sha256], native])) }] }
      bytes = Legion::JSON.dump(mapping)
      @request[:suite_path] = File.join(@root, 'mapping.json')
      @request[:suite_sha256] = Digest::SHA256.hexdigest(bytes)
      File.write(@request[:suite_path], bytes)
      growth = { enabled: true, autonomous_build: true, base_path: @root, local_verification: { enabled: true, request: @request } }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }, codegen: { self_generate: { validation: { run_specs: true, llm_review: true } } }) do
        example.run
      end
    end
  end

  context 'when the scheduler binds a validated contract' do
    let(:trial) { Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial }
    let(:contract) { { trial_root: @root, trial_id: @request[:trial_id], weakness: { path: @target } } }

    it 'records the real child output and loader that independent parent replay measures' do
      expect(Legion::LLM).not_to receive(:structured)
      result = trial.run_baseline(contract: contract, request: @request)
      expect(result).to include(success: true, assessment_status: :failed, replayed: false, approved: false)
      proof = described_class.new.execution_evidence(kind: 'evaluation', id: result.fetch(:evaluation_id))
      stage = proof.dig(:execution, :stages, :specs)
      expect(stage[:output]).to eq('1 example, 1 failure')
      expect(stage.dig(:evidence, :pid)).not_to eq(Process.pid)
      snapshot = { target_path: @target, readonly_sources: { @context => { source: @readonly, sha256: Digest::SHA256.hexdigest(@readonly) } },
                   setup: { source: File.read(@request[:prelude_path]), sha256: @request[:prelude_sha256] },
                   child_settings: { extensions: { mind_growth: { local_adoption: { enabled: false } } } } }
      runner = Legion::Extensions::Eval::Helpers::SpecRunner.new(evidence: true, source_snapshot: snapshot)
      evaluator = Legion::Extensions::Eval::Client.new(spec_runner: runner, measured_review_context: true)
      actual = evaluator.evaluate_behavior(code: @source, spec_code: File.read(@request[:spec_path]))
      handoff = Legion::Extensions::MindGrowth::Helpers::CanonicalEvalHandoff.new
      expect(handoff.matches_before?(actual: actual, expected: proof[:execution])).to be(true)

      expect(Legion::Extensions::Eval::Client).not_to receive(:new)
      expect(trial.run_baseline(contract: contract, request: @request)).to eq(result.merge(replayed: true))
    end

    it 'refuses a stale evaluation identity without moving the spent dispatch' do
      expect(trial.run_baseline(contract: contract, request: @request)[:success]).to be(true)
      marker = { record_id: 'a' * 64, assessed: true, written_at: 1 }
      marker[:marker_id] = Digest::SHA256.hexdigest(Legion::JSON.dump(marker))
      path = File.join(@root, trial::BASELINE_RECORD)
      File.unlink(path)
      File.write(path, Legion::JSON.dump(marker))
      dispatch = File.join(@root, 'repair-dispatched.json')
      File.write(dispatch, '{}')
      expect(trial.run_baseline(contract: contract, request: @request)).to include(success: false, reason: :stale_validated_baseline)
      expect(File.read(dispatch)).to eq('{}')
      expect(trial.baseline_record_id(root: @root)).to eq(marker[:record_id])
    end

    %w[repair-dispatched.json successor-a-held.json].each do |name|
      it "never starts a new measurement over #{name} when the marker is missing" do
        File.write(File.join(@root, name), '{}')
        expect(Legion::Extensions::Eval::Client).not_to receive(:new)
        expect(trial.run_baseline(contract: contract, request: @request)).to include(success: false, reason: :missing_validated_baseline)
      end
    end

    it 'refuses to cross a trial identity or workspace boundary' do
      [contract.merge(trial_id: 'other'), contract.merge(trial_root: @source_root)].each do |other|
        expect(trial.run_baseline(contract: other, request: @request)).to include(success: false, reason: :invalid_validated_baseline)
      end
    end
  end

  it 'records raw canonical execution while keeping private dependencies out of the record and proposer projection' do
    expect(Legion::LLM).not_to receive(:structured)
    result = described_class.new.verify(request: @request, canary: nil)
    expect(result).to include(success: true, assessment_status: :failed, qualified: false, approved: false, replayed: false)
    record = Legion::JSON.load(File.read(File.join(@root, result[:artifact])))
    expect(record[:input_sources].keys.map(&:to_s)).to eq([@target])
    expect(record[:binding][:source_digests].keys.map(&:to_s)).to eq([@target])
    expect(record.to_s).not_to include(@marker)
    stage = record.dig(:evaluation, :stages, :specs)
    expect(stage[:evidence][:code_sha256]).to eq(Digest::SHA256.hexdigest(@source))
    expect(stage[:evidence][:source_snapshot][:source_digests].keys.map(&:to_s)).to contain_exactly(@target, @context)
    expect(record[:binding][:source_snapshot]).to include(target_path: @target, raw_target_sha256: Digest::SHA256.hexdigest(@source),
                                                          raw_target_bytes: @source.bytesize, setup_sha256: @request[:prelude_sha256])
    proof = described_class.new.execution_evidence(kind: 'evaluation', id: result[:evaluation_id])
    expect(proof[:sources].keys.map(&:to_s)).to eq([@target])
    expect(proof.to_s).not_to include(@marker)
    expect(proof[:execution]).not_to have_key(:verdict)
    expect(described_class.new.verify(request: @request, canary: nil)).to eq(result.merge(replayed: true))
  end

  it 'refuses a canonical selector missing its private manifest identity before any evaluation' do
    expect(Legion::Extensions::Eval::Client).not_to receive(:new)
    result = described_class.new.verify(request: @request.except(:verification_dependencies_sha256), canary: nil)
    expect(result).to include(success: false, reason: :invalid_verification_request)
  end

  it 'invalidates dependency drift without exposing it or reinterpreting it as target source' do
    result = described_class.new.verify(request: @request, canary: nil)
    original = File.binread(File.join(@root, result[:artifact]))
    File.write(@request[:verification_dependencies_path], '{}')
    expect(described_class.new.execution_evidence(kind: 'evaluation', id: result[:evaluation_id])).to be_nil
    expect(File.binread(File.join(@root, result[:artifact]))).to eq(original)
    expect(Legion::Extensions::Eval::Client).not_to receive(:new)
    expect(described_class.new.verify(request: @request, canary: nil)).to include(success: false, reason: :invalid_verification_dependencies)
  end

  it 'does not accept a prefixed wrapper under the approved raw target identity' do
    File.write(File.join(@source_root, @target), "# wrapper\n#{@source}")
    expect(Legion::Extensions::Eval::Client).not_to receive(:new)
    expect(described_class.new.verify(request: @request, canary: nil)).to include(success: false, reason: :invalid_verification_source)
  end

  it 'uses the effective configured limit for an authenticated native cold read' do
    configured = Legion::Settings[:extensions][:mind_growth][:canary_limits][:input_bytes] * 2
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { input_bytes: configured } } }) do
      result = described_class.new.verify(request: @request, canary: nil)
      expect(result[:success]).to be true
      reader = described_class.new
      prior = { input_bytes: 17 }
      reader.instance_variable_set(:@limits, prior)
      allow(reader).to receive(:read).and_call_original
      expect(reader.execution_evidence(kind: 'evaluation', id: result[:evaluation_id])).to include(id: result[:evaluation_id])
      expect(reader).to have_received(:read).with(path: File.join(@root, "evaluation-record-#{result[:evaluation_id]}.json"), limit: configured * 8)
      expect(reader.instance_variable_get(:@limits)).to equal(prior)
    end
  end

  it 'never trusts a record-declared limit above the effective reader cap' do
    result = described_class.new.verify(request: @request, canary: nil)
    expect(result[:success]).to be true
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { input_bytes: 16 } } }) do
      expect(described_class.new.execution_evidence(kind: 'evaluation', id: result[:evaluation_id])).to be_nil
    end
  end

  it 'creates no missing baseline, lock or archive during read-only preview' do
    before = Dir.glob(File.join(@root, '**', '*'))
    expect(Legion::Extensions::Eval::Client).not_to receive(:new)
    result = described_class.new.verify(request: @request, canary: nil, read_only: true)
    expect(result[:success]).to be false
    expect(Dir.glob(File.join(@root, '**', '*'))).to eq(before)
  end

  it 'reads cached baseline and immutable archive without reexecution or publication' do
    result = described_class.new.verify(request: @request, canary: nil)
    expect(result[:success]).to be true
    before = Dir.glob(File.join(@root, '**', '*')).select { |path| File.file?(path) }.to_h { |path| [path, File.binread(path)] }
    reader = described_class.new
    expect(reader).not_to receive(:publish_record)
    expect(Legion::Extensions::Eval::Client).not_to receive(:new)
    expect(reader.verify(request: @request, canary: nil, read_only: true)).to eq(result.merge(replayed: true))
    expect(before.keys.to_h { |path| [path, File.binread(path)] }).to eq(before)
    expect(Dir.glob(File.join(@root, '**', '*')).select { |path| File.file?(path) }.sort).to eq(before.keys.sort)
  end
end
