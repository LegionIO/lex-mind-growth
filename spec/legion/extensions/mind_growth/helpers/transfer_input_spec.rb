# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/transfer_input'
require 'legion/extensions/mind_growth/helpers/transfer_worker'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::TransferInput do
  let(:context_role) do
    Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v1').fetch('context')
  end
  let(:practice) { File.read(context_role[:path]) }
  let(:feedback) { File.read(described_worker::B_PATH) }
  let(:source) { "module Fixture\n  def self.call(value)\n    value.strip\n  end\nend\n" }
  let(:worker) do
    described_worker.new(
      practice: { source: practice, sha256: Digest::SHA256.hexdigest(practice),
                  a_path: context_role[:path], a_owner: context_role[:owner], a_method: context_role[:method] },
      task: { source: source, path: 'source.rb', method: 'call', objective: 'Keep the method.',
              id: 'a' * 64, raw_source_sha256: Digest::SHA256.hexdigest(source),
              counts: { examples: 3, failures: 1 }, failed_checks: ['c.a'], retained_checks: ['c.b', 'c.c'] }, input_bytes: 4096
    )
  end
  let(:described_worker) { Legion::Extensions::MindGrowth::Helpers::TransferWorker }

  shared_examples 'a grade-bound native transfer request' do
    it 'accepts only a bound real invocation mechanism' do
      digest = Digest::SHA256.hexdigest(feedback)
      child_result = nil
      child_errors = +''
      isolation = Legion::Extensions::Exec::Helpers::IsolatedRuby.new
      allow(Legion::Extensions::Exec::Helpers::IsolatedRuby).to receive(:new).and_return(isolation)
      allow(isolation).to receive(:drain).and_wrap_original do |method, **args|
        allow(args[:stderr]).to receive(:read_nonblock).and_wrap_original do |read, *values, **options|
          data = read.call(*values, **options)
          child_errors << data if data.is_a?(String) && child_errors.bytesize < 16_384
          data
        end
        method.call(**args)
      end
      allow(worker).to receive(:launch).and_wrap_original do |method, **args|
        child_result = method.call(**args)
      end
      invocation = worker.invoke(source: feedback, implementation_sha256: digest)
      isolation_available = Legion::Extensions::Exec::Helpers::IsolatedRuby.sandbox_available?
      expect(isolation_available).to be(true) if RUBY_PLATFORM.include?('darwin')
      unless isolation_available
        expect(invocation).to be_nil
        next
      end

      expect(invocation).to be_a(Hash), "native transfer failed: #{child_result.inspect}\n#{child_errors}"
      input = Legion::JSON.load(invocation.fetch(:input))
      expect(input[:retained_checks]).to eq(%w[c.b c.c])
      expect(input[:counterexample]).to include(failed_checks: ['c.a'], parent: { kind: 'comparison_baseline', id: 'a' * 64 })
      mechanism = invocation.fetch(:mechanism)
      expect(mechanism[:pid]).not_to eq(Process.pid)
      input_digest = Digest::SHA256.hexdigest(invocation[:input])
      expect(worker.valid?(mechanism: mechanism, input_sha256: input_digest, implementation_sha256: digest)).to be(true)
      if context_role[:method] == 'prepare_verification_input'
        expect(mechanism[:schema_version]).to eq(2)
        expect(mechanism[:prepare_verification_input][:output_sha256]).not_to eq(input_digest)
        expect(mechanism[:location_input][:output_sha256]).to eq(input_digest)
        expect(mechanism[:source_snapshot][:source_digests][described_worker::A_PATH])
          .to eq(Digest::SHA256.file(described_worker::A_PATH).hexdigest)
        substituted = Marshal.load(Marshal.dump(mechanism))
        substituted[:prepare_verification_input][:output_sha256] = input_digest
        expect(worker.valid?(mechanism: substituted, input_sha256: input_digest, implementation_sha256: digest)).to be(false)
      end
      mechanism[:feedback_input][:direct_grade] = 'e' * 64
      expect(worker.valid?(mechanism: mechanism, input_sha256: input_digest, implementation_sha256: digest)).to be(false)
    end
  end

  describe Legion::Extensions::MindGrowth::Helpers::TransferWorker do
    it_behaves_like 'a grade-bound native transfer request'

    context 'with the verification preparation contract' do
      let(:context_role) do
        Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v3').fetch('context')
      end

      it_behaves_like 'a grade-bound native transfer request'
    end

    it 'does not launch a child for bytes whose implementation digest is stale' do
      expect(worker).not_to receive(:launch)
      expect(worker.invoke(source: 'not the implementation', implementation_sha256: 'f' * 64)).to be_nil
    end
  end

  describe 'cross-gem Factory feature set' do
    let(:helper) { described_class }
    let(:input) { helper.new(root: Dir.tmpdir) }

    it 'resolves factory_context_v1 contract targets from ApprovedSourceSet' do
      targets = input.send(:contract_targets, feature_set: 'factory_context_v1')
      expect(targets).to be_a(Array)
      expect(targets.size).to eq(2)
      expect(targets[0][:path]).to eq('lib/legion/extensions/factory/runners/factory.rb')
      expect(targets[0][:method]).to eq('run_pipeline')
      expect(targets[1][:path]).to eq('lib/legion/extensions/factory/helpers/quality_gate.rb')
      expect(targets[1][:method]).to eq('measure')
    end

    it 'resolves the factory feature set from the contract package manifest' do
      result = input.send(:contract_feature_set, 'growth-factory-2ea672633ead4548')
      expect(result).to eq('factory_context_v1')
    end

    it 'falls back to v1 for a missing or nil trial_id' do
      expect(input.send(:contract_feature_set, nil)).to eq('mind_growth_context_v1')
      expect(input.send(:contract_feature_set, '')).to eq('mind_growth_context_v1')
      expect(input.send(:contract_feature_set, 'nonexistent-trial')).to eq('mind_growth_context_v1')
    end

    it 'requires a supported complete role pair rather than a feedback method name' do
      expect(helper.transfer_compatible?(feature_set: 'factory_context_v1')).to be(false)
      expect(helper.transfer_compatible?(feature_set: 'mind_growth_context_v1')).to be(true)
      expect(helper.transfer_compatible?(feature_set: 'mind_growth_context_v3')).to be(true)
      expect(helper.transfer_compatible?(feature_set: 'mind_growth_context_v2')).to be(false)
    end
  end

  describe 'factory TransferWorker path validation' do
    let(:factory_features) do
      Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'factory_context_v1')
    end
    let(:factory_worker) do
      ctx = factory_features['context']
      fb = factory_features['feedback']
      described_worker.new(
        practice:    { source: 'module F; end', sha256: Digest::SHA256.hexdigest('module F; end'),
                    a_path: ctx[:path], a_owner: ctx[:owner], a_method: ctx[:method],
                    b_path: fb[:path], b_owner: fb[:owner], b_method: fb[:method] },
        task:        { source: source, path: 'source.rb', method: 'call', objective: 'Keep the method.',
                id: 'a' * 64, raw_source_sha256: Digest::SHA256.hexdigest(source),
                counts: { examples: 3, failures: 1 }, failed_checks: ['c.a'], retained_checks: ['c.b'] },
        input_bytes: 4096
      )
    end

    it 'rejects a relabeled mechanism without a native Factory transfer protocol' do
      fb = factory_features['feedback']
      mechanism = {
        pid: 999, implementation_sha256: Digest::SHA256.hexdigest(feedback),
        input_sha256: 'b' * 64,
        run_pipeline: {
          owner: factory_features['context'][:owner], method: 'run_pipeline',
          path: "/staged/#{factory_features['context'][:path]}", sha256: Digest::SHA256.hexdigest('module F; end'),
          output_sha256: 'b' * 64
        },
        measure: {
          owner: fb[:owner], method: 'measure',
          path: "/staged/#{fb[:path]}", sha256: Digest::SHA256.hexdigest(feedback),
          output_sha256: 'c' * 64,
          feedback_digest: 'a' * 64, direct_grade: 'a' * 64,
          feedback: { source: 'independent_execution', parent: { kind: 'comparison_baseline', id: 'a' * 64 },
                      counts: { examples: 3, failures: 1 }, failed_checks: ['c.a'], retained_checks: ['c.b'] },
          external_feedback: { source: 'independent_execution', parent: { kind: 'comparison_baseline', id: 'a' * 64 },
                               counts: { examples: 3, failures: 1 }, failed_checks: ['c.a'], retained_checks: ['c.b'] },
          parent: { comparison_baseline: 'a' * 64, failed_checks: ['c.a'] },
          scope: { objective: 'Keep the method.', location: { path: 'source.rb' } }
        }
      }
      expect(factory_worker.valid?(mechanism: mechanism, input_sha256: 'b' * 64,
                                   implementation_sha256: Digest::SHA256.hexdigest(feedback))).to be(false)
      expect(factory_worker).not_to receive(:launch)
      expect(factory_worker.invoke(source: feedback, implementation_sha256: Digest::SHA256.hexdigest(feedback))).to be_nil
    end
  end
end
