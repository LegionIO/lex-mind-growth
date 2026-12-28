# frozen_string_literal: true

require 'digest/sha2'
require 'tmpdir'
require 'fileutils'
require 'legion/extensions/mind_growth/helpers/transfer_input'
require 'legion/extensions/mind_growth/helpers/transfer_worker'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

RSpec.describe 'non-v1 transfer regression' do
  let(:source_set) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet }

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  # -- TransferVerifier non-v1 package roots --

  describe Legion::Extensions::MindGrowth::Helpers::TransferVerifier do
    it 'loads v3 package transfer cases from the package transfer root' do
      root = File.join(described_class::ROOT, '..', 'growth-v3-e9e0f4fc71247d6d', 'transfer')

      verifier = described_class.new(root: root)
      inputs = verifier.case_inputs(case_id: 'c77')
      expect(inputs[:case_id]).to eq('c77')
      expect(inputs[:module_name]).to eq('C77')
      expect(inputs[:required_checks]).to include('c77.a', 'c77.b', 'c77.c')
      expect(inputs[:required_vectors]).to be >= 3
    end

    it 'loads factory package transfer cases from the package transfer root' do
      root = File.join(described_class::ROOT, '..', 'growth-factory-2ea672633ead4548', 'transfer')

      verifier = described_class.new(root: root)
      inputs = verifier.case_inputs(case_id: 'c29')
      expect(inputs[:case_id]).to eq('c29')
      expect(inputs[:module_name]).to eq('C29')
      expect(inputs[:required_checks]).to include('c29.a', 'c29.b', 'c29.c')
    end

    it 'rejects an unknown case in a non-v1 package' do
      root = File.join(described_class::ROOT, '..', 'growth-v3-e9e0f4fc71247d6d', 'transfer')

      verifier = described_class.new(root: root)
      expect { verifier.case_inputs(case_id: 'c07') }.to raise_error(ArgumentError, 'unknown transfer case')
    end

    it 'rejects a sealed verification from the host process (not a distinct child)' do
      executor = Class.new do
        def call(**)
          { success: true, observations: [],
            execution: { boundary: :seatbelt, pid: Process.pid, source_sha256: '0' * 64,
                         protected_paths: [] } }
        end
      end.new
      verifier = described_class.new(executor: executor)
      result = verifier.verify(case_id: 'c07', source: 'module C07; end', source_sha256: sha('module C07; end'),
                               sealed_data_path: '/missing.json', sealed_data_sha256: '0' * 64)
      expect(result[:status]).to eq('unassessed')
    end
  end

  # -- TransferWorker non-v1 method identity --

  describe Legion::Extensions::MindGrowth::Helpers::TransferWorker do
    let(:v3_features) { source_set.features(feature_set: 'mind_growth_context_v3') }
    let(:factory_features) { source_set.features(feature_set: 'factory_context_v1') }
    let(:task) do
      { source: "module T; end\n", path: 'source.rb', method: 'call', objective: 'Keep the method.',
        id: 'a' * 64, raw_source_sha256: sha("module T; end\n"),
        counts: { examples: 3, failures: 1 }, failed_checks: ['c.a'], retained_checks: ['c.b'] }
    end

    context 'with factory practice (run_pipeline/measure)' do
      let(:factory_worker) do
        ctx = factory_features['context']
        fb = factory_features['feedback']
        described_class.new(
          practice: { source: 'module F; end', sha256: sha('module F; end'),
                      a_path: ctx[:path], a_owner: ctx[:owner], a_method: ctx[:method],
                      b_path: fb[:path], b_owner: fb[:owner], b_method: fb[:method] },
          task: task, input_bytes: 4096
        )
      end

      it 'rejects a mechanism that uses v1 method keys instead of factory method keys' do
        mechanism = {
          pid: 999, implementation_sha256: sha('impl'), input_sha256: sha('input'),
          location_input: { owner: 'Wrong', method: 'location_input', path: '/staged/wrong.rb',
                            sha256: sha('module F; end'), output_sha256: sha('input') },
          feedback_input: { owner: 'Wrong', method: 'feedback_input', path: '/staged/wrong.rb',
                            sha256: sha('impl'), output_sha256: sha('out'),
                            feedback_digest: 'a' * 64, direct_grade: 'a' * 64 }
        }
        expect(factory_worker.valid?(mechanism: mechanism, input_sha256: sha('input'),
                                     implementation_sha256: sha('impl'))).to be(false)
      end

      it 'holds an unsupported role pair before child execution' do
        expect(factory_worker).not_to receive(:launch)
        expect(factory_worker.invoke(source: 'module F; end', implementation_sha256: sha('module F; end'))).to be_nil
      end
    end

    context 'with v3 practice (prepare_verification_input/feedback_input)' do
      let(:v3_worker) do
        ctx = v3_features['context']
        fb = v3_features['feedback']
        described_class.new(
          practice: { source: "# v3\n", sha256: sha("# v3\n"),
                      a_path: ctx[:path], a_owner: ctx[:owner], a_method: ctx[:method],
                      b_path: fb[:path], b_owner: fb[:owner], b_method: fb[:method] },
          task: task, input_bytes: 4096
        )
      end

      it 'rejects a mechanism that claims v1 method identity on a v3 contract' do
        mechanism = {
          pid: 999, implementation_sha256: sha('impl'), input_sha256: sha('input'),
          location_input: { owner: 'Legion::Extensions::MindGrowth::Helpers::CanaryPractice',
                            method: 'location_input', path: '/staged/canary_practice.rb',
                            sha256: sha("# v3\n"), output_sha256: sha('input') },
          feedback_input: { owner: 'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback',
                            method: 'feedback_input', path: '/staged/revision_feedback.rb',
                            sha256: sha('impl'), output_sha256: sha('out'),
                            feedback_digest: 'a' * 64, direct_grade: 'a' * 64 }
        }
        expect(v3_worker.valid?(mechanism: mechanism, input_sha256: sha('input'),
                                implementation_sha256: sha('impl'))).to be(false)
      end
    end
  end

  # -- TransferInput feature set resolution via SuccessorEnrollment.resolve_package --

  describe Legion::Extensions::MindGrowth::Helpers::TransferInput do
    it 'resolves v3 feature set from a prepared package root with matching sha256' do
      Dir.mktmpdir('prepared-package') do |dir|
        manifest = { trial_id: 'growth-v3-e9e0f4fc71247d6d', feature_set: 'mind_growth_context_v3', schema_version: 1 }
        manifest_bytes = Legion::JSON.dump(manifest)
        manifest_path = File.join(dir, 'manifest.json')
        File.binwrite(manifest_path, manifest_bytes)
        package_sha = Digest::SHA256.file(manifest_path).hexdigest

        Legion::Settings.with_overlay(extensions: { mind_growth: {
                                        local_verification: { enrollment: { trial_id: 'growth-v3-e9e0f4fc71247d6d',
                                                                            package_root: File.realpath(dir), package_sha256: package_sha } }
                                      } }) do
          input = described_class.new(root: Dir.tmpdir)
          result = input.send(:contract_feature_set, 'growth-v3-e9e0f4fc71247d6d')
          expect(result).to eq('mind_growth_context_v3')
        end
      end
    end

    it 'holds when prepared package trial_id does not match — never falls back' do
      Dir.mktmpdir('wrong-package') do |dir|
        manifest = { trial_id: 'other-trial', feature_set: 'factory_context_v1', schema_version: 1 }
        manifest_path = File.join(dir, 'manifest.json')
        File.binwrite(manifest_path, Legion::JSON.dump(manifest))
        package_sha = Digest::SHA256.file(manifest_path).hexdigest

        Legion::Settings.with_overlay(extensions: { mind_growth: {
                                        local_verification: { enrollment: { trial_id: 'other-trial',
                                                                            package_root: File.realpath(dir), package_sha256: package_sha } }
                                      } }) do
          input = described_class.new(root: Dir.tmpdir)
          # Prepared package is authoritative: trial mismatch → nil (hold), not v1 fallback
          result = input.send(:contract_feature_set, 'growth-v3-e9e0f4fc71247d6d')
          expect(result).to be_nil
        end
      end
    end

    it 'falls back to controls directory when no prepared package root is configured' do
      Legion::Settings.with_overlay(extensions: { mind_growth: {
                                      local_verification: { enrollment: {} }
                                    } }) do
        input = described_class.new(root: Dir.tmpdir)
        result = input.send(:contract_feature_set, 'growth-factory-2ea672633ead4548')
        expect(result).to eq('factory_context_v1')
      end
    end

    it 'derives transfer compatibility from feedback method, not a fixed feature set list' do
      # v1: feedback_input → compatible
      expect(described_class.transfer_compatible?(feature_set: 'mind_growth_context_v1')).to be(true)
      # v3: feedback_input → compatible
      expect(described_class.transfer_compatible?(feature_set: 'mind_growth_context_v3')).to be(true)
      # factory: measure → incompatible invocation (resolve_package succeeds, but child holds)
      expect(described_class.transfer_compatible?(feature_set: 'factory_context_v1')).to be(false)
      # v2: stats → incompatible
      expect(described_class.transfer_compatible?(feature_set: 'mind_growth_context_v2')).to be(false)
      # unknown → incompatible
      expect(described_class.transfer_compatible?(feature_set: 'nonexistent')).to be(false)
    end
  end
end
