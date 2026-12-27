# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/transfer_input'
require 'legion/extensions/mind_growth/helpers/transfer_worker'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::TransferInput do
  let(:practice) { File.read(described_worker::A_PATH) }
  let(:feedback) { File.read(described_worker::B_PATH) }
  let(:source) { "module Fixture\n  def self.call(value)\n    value.strip\n  end\nend\n" }
  let(:worker) do
    described_worker.new(
      practice: { source: practice, sha256: Digest::SHA256.hexdigest(practice) },
      task: { source: source, path: 'source.rb', method: 'call', objective: 'Keep the method.',
              id: 'a' * 64, raw_source_sha256: Digest::SHA256.hexdigest(source),
              counts: { examples: 3, failures: 1 }, failed_checks: ['c.a'], retained_checks: ['c.b', 'c.c'] }, input_bytes: 4096
    )
  end
  let(:described_worker) { Legion::Extensions::MindGrowth::Helpers::TransferWorker }

  describe Legion::Extensions::MindGrowth::Helpers::TransferWorker do
    it 'accepts only a bound real invocation mechanism' do
      digest = Digest::SHA256.hexdigest(feedback)
      invocation = worker.invoke(source: feedback, implementation_sha256: digest)
      isolation_available = Legion::Extensions::Exec::Helpers::IsolatedRuby.sandbox_available?
      expect(isolation_available).to be(true) if RUBY_PLATFORM.include?('darwin')
      unless isolation_available
        expect(invocation).to be_nil
        next
      end

      input = Legion::JSON.load(invocation.fetch(:input))
      expect(input[:retained_checks]).to eq(%w[c.b c.c])
      expect(input[:counterexample]).to include(failed_checks: ['c.a'], parent: { kind: 'comparison_baseline', id: 'a' * 64 })
      mechanism = invocation.fetch(:mechanism)
      expect(mechanism[:pid]).not_to eq(Process.pid)
      input_digest = Digest::SHA256.hexdigest(invocation[:input])
      expect(worker.valid?(mechanism: mechanism, input_sha256: input_digest, implementation_sha256: digest)).to be(true)
      mechanism[:feedback_input][:direct_grade] = 'e' * 64
      expect(worker.valid?(mechanism: mechanism, input_sha256: input_digest, implementation_sha256: digest)).to be(false)
    end

    it 'refuses a valid implementation without launching a process when native isolation is unavailable' do
      allow(Legion::Extensions::Exec::Helpers::IsolatedRuby).to receive(:sandbox_available?).and_return(false)
      expect(Process).not_to receive(:spawn)

      expect(worker.invoke(source: feedback, implementation_sha256: Digest::SHA256.hexdigest(feedback))).to be_nil
    end

    it 'does not launch a child for bytes whose implementation digest is stale' do
      expect(Legion::Extensions::Exec::Helpers::IsolatedRuby).not_to receive(:available?)
      expect(worker.invoke(source: 'not the implementation', implementation_sha256: 'f' * 64)).to be_nil
    end
  end
end
