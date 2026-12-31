# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'open3'
require 'legion/extensions/codegen/helpers/constants'
require 'legion/extensions/codegen/runners/generate'
require 'legion/extensions/codegen/runners/template'
require 'legion/extensions/codegen/runners/validate'
require 'legion/extensions/codegen/runners/from_gap'
require 'legion/extensions/codegen/runners/review_handler'
require 'legion/extensions/codegen/client'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial do
  let(:helper) { described_class }
  let(:gem_root) { File.realpath(File.expand_path('../../../../..', __dir__)) }
  let(:v2_root) { File.join(gem_root, 'spec/support/growth_controls/growth-v2-709fbb0e391b39d4') }
  let(:manifest) { Legion::JSON.load(File.binread(File.join(v2_root, 'manifest.json'))) }
  let(:v2_contract) { helper.registered_contracts(gem_root: gem_root).find { |c| c[:trial_id] == 'growth-v2-709fbb0e391b39d4' } }

  # --- registry ---

  describe '.registered_contracts' do
    it 'discovers the v2 contract from the real growth controls' do
      contracts = helper.registered_contracts(gem_root: gem_root)
      contract = contracts.find { |c| c[:trial_id] == 'growth-v2-709fbb0e391b39d4' }
      expect(contract).not_to be_nil
      expect(contract[:weakness_id]).to eq('709fbb0e391b39d4')
      expect(contract[:feature_set]).to eq('mind_growth_context_v2')
      expect(contract[:trial_id]).to eq('growth-v2-709fbb0e391b39d4')
      expect(contract[:role]).to eq('context')
      expect(contract[:route]).to eq(provider: 'vllm', instance: 'helios-0001', model: 'gemma-4-31b-it')
      expect(contract[:limits][:output_tokens]).to eq(65_536)
      expect(contract[:gem_root]).to eq(gem_root)
    end

    it 'excludes a package with tampered digests' do
      Dir.mktmpdir('tampered-controls-') do |tmp|
        tampered = File.join(tmp, 'growth-v2-709fbb0e391b39d4')
        FileUtils.cp_r(v2_root, tampered)
        # tamper the A spec file
        spec_path = File.join(tampered, 'a/spec.rb')
        File.write(spec_path, "#{File.read(spec_path)}\n# tampered")
        expect(helper.registered_contracts(controls: tmp, gem_root: gem_root)).to be_empty
      end
    end
  end

  # --- parent match ---

  describe '.parent_matches?' do
    it 'matches the real gem source files against the manifest pins' do
      contract = v2_contract
      expect(helper.send(:parent_matches?, contract: contract)).to be(true)
    end

    it 'rejects a stale parent with different bytes' do
      Dir.mktmpdir('stale-parent-') do |tmp|
        contract = v2_contract
        # Build a minimal tampered gem root
        manifest[:input_comparison][:source_files].each do |row|
          target = File.join(tmp, row[:path])
          FileUtils.mkdir_p(File.dirname(target))
          FileUtils.cp(File.join(gem_root, row[:path]), target)
        end
        # Tamper governance.rb
        gov = File.join(tmp, 'lib/legion/extensions/mind_growth/runners/governance.rb')
        File.write(gov, "#{File.read(gov)}\n# stale")

        tampered_contract = contract.merge(gem_root: tmp)
        expect(helper.send(:parent_matches?, contract: tampered_contract)).to be(false)
      end
    end
  end

  # --- validation receipt ---

  describe '.ensure_validation_receipt' do
    around do |example|
      Dir.mktmpdir('receipt-spec-') do |dir|
        @root = File.realpath(dir)
        example.run
      end
    end

    let(:contract) { v2_contract }
    let(:validator) { instance_double(Legion::Extensions::MindGrowth::Contract::Validation) }

    before do
      allow(validator).to receive(:baseline).and_return(status: :reproduced, checks: {}, exit_code: 1)
      allow(validator).to receive(:repair).with(hash_including(control: helper::KNOWN_GOOD_CONTROL))
                                          .and_return(status: :repaired, candidate_sha256: 'c' * 64, checks: {})
      allow(validator).to receive(:repair).with(hash_including(control: helper::WRONG_CONTROL))
                                          .and_return(status: :rejected, checks: {})
    end

    it 'produces and persists a receipt when none exists' do
      result = helper.ensure_validation_receipt(contract: contract, root: @root, validator: validator)
      expect(result[:success]).to be(true)
      expect(result[:existing]).to be(false)
      expect(result[:receipt][:receipt_id]).to be_a(String)
      expect(result[:receipt][:trial_id]).to eq('growth-v2-709fbb0e391b39d4')
      expect(result[:receipt][:control_source_sha256]).to eq(Digest::SHA256.file(File.join(gem_root, helper::VALIDATION_SPEC)).hexdigest)

      path = helper.receipt_path(root: @root, weakness_id: contract[:weakness_id])
      expect(File).to exist(path)
    end

    it 'binds a cross-gem receipt to the consumed controls and preserves an incorrectly attributed spent receipt' do
      package = File.join(gem_root, 'spec/support/growth_controls/growth-factory-2ea672633ead4548')
      manifest_path = File.join(package, 'manifest.json')
      frozen = Legion::JSON.load(File.binread(manifest_path))
      role = frozen.fetch(:context)
      weakness = frozen.fetch(:weakness)
      target = File.join(@root, weakness.fetch(:path))
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(File.join(package, role.dig(:parent_file, :path)), target)
      trial = { package_path: package, manifest_path: manifest_path, manifest: frozen, gem_root: @root,
                role: 'context', weakness: weakness, weakness_id: weakness[:id], trial_id: frozen[:trial_id], feature_set: frozen[:feature_set] }
      bytes = File.binread(File.join(package, role.dig(:controls_file, :path)))
      controls = Legion::JSON.load(bytes)
      allow(validator).to receive(:repair).with(hash_including(control: controls.fetch(:good).slice(:line, :original, :code)))
                                          .and_return(status: :repaired, candidate_sha256: 'a' * 64)
      allow(validator).to receive(:repair).with(hash_including(control: controls.fetch(:wrong).slice(:line, :original, :code)))
                                          .and_return(status: :rejected)
      root = File.join(@root, 'run')
      FileUtils.mkdir_p(root)
      result = helper.ensure_validation_receipt(contract: trial, root: root, validator: validator)
      expect(result.fetch(:receipt)[:control_source_sha256]).to eq(Digest::SHA256.hexdigest(bytes))
      expect(helper.ensure_validation_receipt(contract: trial, root: root, validator: validator)).to include(existing: true)

      stale = result[:receipt].except(:receipt_id).merge(control_source_sha256: Digest::SHA256.file(File.join(gem_root, helper::VALIDATION_SPEC)).hexdigest)
      stale[:receipt_id] = Digest::SHA256.hexdigest(Legion::JSON.dump(stale))
      path = helper.receipt_path(root: root, weakness_id: weakness[:id])
      File.binwrite(path, Legion::JSON.dump(stale))
      trial_root = helper.bind_trial(contract: trial, run_root: root).fetch(:path)
      File.write(File.join(trial_root, 'repair-dispatched.json'), '{}')
      expect(helper.ensure_validation_receipt(contract: trial, root: root, validator: validator))
        .to include(success: false, reason: :validation_receipt_conflict)
      expect(File.binread(path)).to eq(Legion::JSON.dump(stale))
      expect(validator).to have_received(:baseline).once
    end

    it 'returns an existing receipt without calling the validator again' do
      helper.ensure_validation_receipt(contract: contract, root: @root, validator: validator)
      expect(validator).to have_received(:baseline).once

      second = helper.ensure_validation_receipt(contract: contract, root: @root, validator: validator)
      expect(second[:success]).to be(true)
      expect(second[:existing]).to be(true)
      expect(validator).to have_received(:baseline).once # no additional call
    end

    it 'holds malformed manifests but propagates programming errors from receipt validation' do
      helper.ensure_validation_receipt(contract: contract, root: @root, validator: validator)
      expect(helper.validation_receipt(contract: contract.merge(manifest: nil), root: @root)).to be_nil

      allow(helper).to receive(:receipt_binding?).and_raise(NoMethodError, 'receipt reader implementation error')
      expect { helper.validation_receipt(contract: contract, root: @root) }
        .to raise_error(NoMethodError, 'receipt reader implementation error')
    end

    it 'does not persist when the fault is not reproduced' do
      allow(validator).to receive(:baseline).and_return(status: :not_reproduced, checks: {}, exit_code: 0)
      result = helper.ensure_validation_receipt(contract: contract, root: @root, validator: validator)
      expect(result[:success]).to be(false)
      expect(result[:reason]).to eq(:fault_not_reproduced)
      expect(File).not_to exist(helper.receipt_path(root: @root, weakness_id: contract[:weakness_id]))
    end

    it 'does not persist when the wrong control is not rejected' do
      allow(validator).to receive(:repair).with(hash_including(control: helper::WRONG_CONTROL))
                                          .and_return(status: :repaired, candidate_sha256: 'd' * 64, checks: {})
      result = helper.ensure_validation_receipt(contract: contract, root: @root, validator: validator)
      expect(result[:success]).to be(false)
      expect(result[:reason]).to eq(:wrong_control_not_rejected)
    end
  end

  # --- real validation (regression guard for control copy errors) ---

  describe 'real validation receipt production' do
    around do |example|
      Dir.mktmpdir('real-validation-') do |dir|
        @root = File.realpath(dir)
        example.run
      end
    end

    let(:contract) { v2_contract }
    let(:real_validator) { Legion::Extensions::MindGrowth::Contract::Validation.new }

    it 'produces a valid receipt with the real v2 A spec and Codegen editor' do
      result = helper.ensure_validation_receipt(contract: contract, root: @root, validator: real_validator)
      expect(result[:success]).to be(true), "receipt production failed: #{result[:reason]}"
      expect(result[:existing]).to be(false)

      receipt = result[:receipt]
      expect(receipt[:validation][:baseline][:status]).to eq(:reproduced)
      expect(receipt[:validation][:known_good_control][:status]).to eq(:repaired)
      expect(receipt[:validation][:wrong_control][:status]).to eq(:rejected)

      # Receipt self-binds and re-reads cleanly
      path = helper.receipt_path(root: @root, weakness_id: contract[:weakness_id])
      expect(File).to exist(path)
      raw = Legion::JSON.load(File.binread(path))
      expect(Digest::SHA256.hexdigest(Legion::JSON.dump(raw.except(:receipt_id)))).to eq(raw[:receipt_id])
      expect(raw[:package_sha256]).to eq(Digest::SHA256.hexdigest(File.binread(contract[:manifest_path])))
    end
  end

  # --- bind trial ---

  describe '.bind_trial' do
    around do |example|
      Dir.mktmpdir('bind-spec-') do |dir|
        @root = File.join(File.realpath(dir), 'enrolled')
        FileUtils.mkdir_p(@root, mode: 0o700)
        example.run
      end
    end

    let(:contract) { v2_contract }

    it 'creates a trial root and binding file on first call' do
      result = helper.bind_trial(contract: contract, run_root: @root)
      expect(result[:success]).to be(true)
      expect(result[:existing]).to be(false)
      expect(File).to exist(File.join(result[:path], 'trial-binding.json'))
    end

    it 'returns existing on second call without rewriting' do
      first = helper.bind_trial(contract: contract, run_root: @root)
      second = helper.bind_trial(contract: contract, run_root: @root)
      expect(second[:success]).to be(true)
      expect(second[:existing]).to be(true)
      expect(second[:path]).to eq(first[:path])
    end

    it 'rejects a binding that does not match the contract weakness' do
      first = helper.bind_trial(contract: contract, run_root: @root)
      # Tamper the binding file
      path = File.join(first[:path], 'trial-binding.json')
      data = Legion::JSON.load(File.binread(path))
      data[:weakness_id] = 'aaaa' * 4
      data[:binding_id] = Digest::SHA256.hexdigest(Legion::JSON.dump(data.except(:binding_id)))
      File.write(path, Legion::JSON.dump(data))

      second = helper.bind_trial(contract: contract, run_root: @root)
      expect(second[:success]).to be(false)
      expect(second[:reason]).to eq(:trial_binding_mismatch)
    end
  end

  # --- derive job ---

  describe '.derive_job' do
    let(:contract) { v2_contract }

    it 'produces a job with valid baseline request fields' do
      job = helper.derive_job(contract: contract)
      expect(job[:canary]).to be_a(Hash)
      expect(job[:canary][:source]).to eq('operator')
      expect(job[:canary][:repository]).to eq('LegionIO/lex-mind-growth')

      request = job[:local_verification][:request]
      expect(request[:mode]).to eq('baseline')
      expect(request[:source_layout]).to eq('canonical')
      expect(request[:trial_id]).to eq('growth-v2-709fbb0e391b39d4')
      expect(request[:run_id]).to eq('context')
      expect(request[:path]).to eq('lib/legion/extensions/mind_growth/runners/governance.rb')
      expect(request[:source_root]).to eq(gem_root)
      expect(request[:task_context]).to be_a(Hash)
      expect(request[:task_context][:selector][:line]).to eq(169)

      repair = job[:local_verification][:repair]
      expect(repair[:enabled]).to be(true)
      expect(repair[:provider]).to eq('vllm')
      expect(repair[:instance]).to eq('helios-0001')
      expect(repair[:model]).to eq('gemma-4-31b-it')
      expect(repair[:scope][:path]).to eq('lib/legion/extensions/mind_growth/runners/governance.rb')
      expect(repair[:scope][:statements].first[:line]).to eq(169)
    end
  end

  # --- 0.3.87 consumer-path and cross-gem root regressions ---

  describe 'contract source availability' do
    it 'returns control_source_unavailable when a referenced parent file is missing instead of raising' do
      Dir.mktmpdir('missing-parent-') do |tmp|
        missing = v2_contract.merge(gem_root: File.realpath(tmp))
        result = helper.send(
          :produce_validation_receipt,
          contract: missing, validator: instance_double(Legion::Extensions::MindGrowth::Contract::Validation)
        )
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:control_source_unavailable)
      end
    end

    it 'resolves the legacy governance target independently of the controls directory' do
      Dir.mktmpdir('cross-gem-parent-') do |tmp|
        parent_dir = File.join(tmp, 'lib', 'legion', 'extensions', 'mind_growth', 'runners')
        FileUtils.mkdir_p(parent_dir)
        governance = File.join(gem_root, 'lib', 'legion', 'extensions', 'mind_growth', 'runners', 'governance.rb')
        File.binwrite(File.join(parent_dir, 'governance.rb'), File.binread(governance))
        cross = v2_contract.merge(gem_root: File.realpath(tmp))
        expect(helper.send(:validation_inputs_available?, contract: cross)).to be(true)
      end
    end
  end

  describe 'contract source root resolution' do
    let(:factory_manifest) do
      File.join(gem_root, 'spec/support/growth_controls/growth-factory-2ea672633ead4548/manifest.json')
    end

    it 'resolves the contract gem root through the feature-set source root resolver' do
      Dir.mktmpdir('fake-factory-') do |tmp|
        resolved_root = File.realpath(tmp)
        allow(Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet).to receive(:source_root).and_call_original
        allow(Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet).to receive(:source_root)
          .with(feature_set: 'factory_context_v1', fallback: gem_root).and_return(resolved_root)

        contract = helper.send(:registered_contract, manifest_path: factory_manifest, gem_root: gem_root)
        expect(contract[:gem_root]).to eq(resolved_root)
      end
    end

    it 'excludes a package whose source root cannot be resolved' do
      allow(Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet).to receive(:source_root).and_call_original
      allow(Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet).to receive(:source_root)
        .with(feature_set: 'factory_context_v1', fallback: gem_root)
        .and_raise(Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected, 'unresolvable source root')

      contracts = helper.registered_contracts(gem_root: gem_root)
      expect(contracts.map { |c| c[:feature_set] }).not_to include('factory_context_v1')
      expect(contracts.map { |c| c[:trial_id] }).to include('growth-v2-709fbb0e391b39d4')
    end
  end

  # --- 0.3.89 cross-gem target pinning and child bundle environment ---

  describe 'feature-set repository pinning' do
    it 'pins each feature set to the repository that owns its files' do
      source = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet
      expect(source.repository(feature_set: 'mind_growth_context_v1')).to eq('LegionIO/lex-mind-growth')
      expect(source.repository(feature_set: 'mind_growth_context_v2')).to eq('LegionIO/lex-mind-growth')
      expect(source.repository(feature_set: 'mind_growth_context_v3')).to eq('LegionIO/lex-mind-growth')
      expect(source.repository(feature_set: 'factory_context_v1')).to eq('LegionIO/lex-factory')
    end

    it 'accepts a cross-gem scope pinned to its own repository and rejects a mismatched one' do
      Dir.mktmpdir('xgem-suite-') do |tmp|
        tmp = File.realpath(tmp)
        source = "def run_pipeline\n  1\nend\n"
        suite = File.join(tmp, 'mapping.json')
        File.binwrite(suite, Legion::JSON.dump(source_sha256: Digest::SHA256.hexdigest(source),
                                               spec_sha256: 'a' * 64, prelude_sha256: 'b' * 64))
        canary = { source: 'operator', repository: 'LegionIO/lex-factory', base_revision: 'f' * 40,
                   objective: 'fix', files: [{ path:   'lib/legion/extensions/factory/runners/factory.rb',
                                               sha256: Digest::SHA256.hexdigest(source) }] }
        request = { path: 'lib/legion/extensions/factory/runners/factory.rb',
                    spec_sha256: 'a' * 64, prelude_sha256: 'b' * 64, suite_path: suite }

        expect do
          helper.send(:validate_target!, role: 'context', request: request, canary: canary,
                                       source: source, repository: 'LegionIO/lex-factory')
        end.not_to raise_error
        expect do
          helper.send(:validate_target!, role: 'context', request: request, canary: canary,
                                       source: source, repository: 'LegionIO/lex-mind-growth')
        end
          .to raise_error(ArgumentError, /does not pin the active repository target/)
      end
    end

    it 'carries child diagnostics through the gate failure' do
      Dir.mktmpdir('diag-gate-') do |root|
        root = File.realpath(root)
        validator = instance_double(Legion::Extensions::MindGrowth::Contract::Validation)
        allow(validator).to receive(:baseline).and_return(status: :not_reproduced, checks: {}, exit_code: 0,
                                                          diagnostics: 'bundle exec: frozen mode failure')

        result = helper.ensure_validation_receipt(contract: v2_contract, root: root, validator: validator)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:fault_not_reproduced)
        expect(result[:diagnostics]).to eq('bundle exec: frozen mode failure')
      end
    end

    it 'does not leak the daemon bundle environment into the spec child' do
      Dir.mktmpdir('env-probe-') do |tmp|
        tmp = File.realpath(tmp)
        probe_out = File.join(tmp, 'probe.txt')
        spec_src = <<~RUBY
          RSpec.describe 'env probe' do
            it 'records the child bundle environment' do
              File.write(ENV.fetch('GROWTH_ENV_PROBE_OUT'), ENV['BUNDLE_FROZEN'] || 'unset')
            end
          end
        RUBY
        validator = Legion::Extensions::MindGrowth::Contract::Validation.new
        saved_frozen = ENV.fetch('BUNDLE_FROZEN', nil)
        saved_probe = ENV.fetch('GROWTH_ENV_PROBE_OUT', nil)
        ENV['BUNDLE_FROZEN'] = 'true'
        ENV['GROWTH_ENV_PROBE_OUT'] = probe_out
        begin
          validator.send(:run_case_spec, spec: spec_src, candidate_bytes: "# noop\n", gem_root: gem_root,
                               env_name: 'GROWTH_CANDIDATE_A', expect_weakness_fail: false)
        ensure
          ENV['BUNDLE_FROZEN'] = saved_frozen
          ENV['GROWTH_ENV_PROBE_OUT'] = saved_probe
        end

        expect(File.file?(probe_out)).to be(true)
        expect(File.read(probe_out).strip).to eq('unset')
      end
    end
  end
end
