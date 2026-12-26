# frozen_string_literal: true

require 'tmpdir'
require 'json'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/successor_probe'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorProbe do
  let(:path) { 'approved/local_context_input.rb' }
  let(:source) do
    <<~RUBY
      module LocalContextInput
        def self.call(input, sink)
          bound = input.value
          sink.call(bound)
        end
      end
    RUBY
  end
  let(:scope) do
    { path: path, source_sha256: Digest::SHA256.hexdigest(source), task: 'Preserve the approved request.',
      statements: [{ method: 'call', line: 4, sha256: Digest::SHA256.hexdigest('sink.call(bound)') }] }
  end
  let(:parent) { { kind: 'evaluation', id: 'a' * 64 } }
  let(:proof) do
    { kind: 'evaluation', id: parent[:id], request: { mode: 'baseline', path: path }, sources: { path => source },
      scope: { objective: scope[:task] }, counts: { examples: 2, failures: 1, pending: 0 },
      execution: { stages: { specs: { evidence: { examples: [{ id: 'b' * 64, status: 'failed' }, { id: 'c' * 64, status: 'passed' }] } } } } }
  end
  let(:loaded_sources) do
    {
      'lib/legion/extensions/mind_growth/helpers/canary_practice.rb'   => source_row(Legion::Extensions::MindGrowth::Helpers::CanaryPractice, :location_input),
      'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb' => source_row(Legion::Extensions::MindGrowth::Helpers::RevisionFeedback, :feedback_input)
    }
  end
  let(:loaded) do
    { loaded: true, pid: Process.pid, generation_id: 'd' * 64, selection_id: 'e' * 64,
      selected_manifest_sha256: 'f' * 64, worker_id: 'worker', source_set_sha256: '1' * 64, loaded_sources: loaded_sources }
  end
  let(:job) do
    { canary: {}, local_verification: { enabled: true, input_action: 'dispatch', request: proof[:request],
                                        repair: { enabled: true, scope: scope }, successor: { arm_id: 'arm' } } }
  end
  let(:reader) { instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification) }

  around do |example|
    Legion::Settings.with_overlay(
      extensions: { mind_growth: { canary_limits:      { input_bytes: 4096 },
                                   local_verification: { enabled: true, successor: { arm_id: 'arm' } } } }
    ) do
      example.run
    end
  end

  before do
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(reader)
    allow(reader).to receive(:execution_evidence).with(**parent).and_return(proof)
  end

  it 'runs the normal builder and persists only observed invocation evidence' do
    Dir.mktmpdir do |root|
      result = described_class.new(root: root).call(loaded: loaded, job: job, parent: parent)
      expect(result).to include(success: true)
      artifact = JSON.parse(File.read(result[:invocation]))
      expect(artifact).to include('pid' => Process.pid, 'source_set_sha256' => loaded[:source_set_sha256])
      expect(artifact['input_sha256']).to match(/\A[0-9a-f]{64}\z/)
      expect(artifact.dig('observed', 'input_sha256')).to eq(artifact['input_sha256'])
      expect(artifact.dig('observed', 'request_sha256')).to eq(artifact['input_sha256'])
      expect(artifact.dig('observed', 'location_sha256')).to eq(artifact['input_sha256'])
      expect(artifact.dig('mechanism', 'location_input', 'path')).to eq(loaded_sources.values.first[:path])
      expect(artifact.dig('mechanism', 'feedback_input', 'path')).to eq(loaded_sources.values.last[:path])
      expect(File.stat(result[:invocation]).mode & 0o777).to eq(0o600)
    end
  end

  it 'does not create an artifact for a process or source binding mismatch' do
    Dir.mktmpdir do |root|
      result = described_class.new(root: root).call(loaded: loaded.merge(pid: Process.pid + 1), job: job, parent: parent)
      expect(result).to include(success: false, reason: :invalid_loaded_state)
      expect(Dir.children(root)).to be_empty
    end
  end

  private

  def source_row(owner, method_name)
    implementation = owner.instance_method(method_name)
    path, line = implementation.source_location
    { owner: owner.name, method: method_name.to_s, path: path, line: line, sha256: Digest::SHA256.file(path).hexdigest }
  end
end
