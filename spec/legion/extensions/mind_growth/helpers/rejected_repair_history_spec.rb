# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/eval'
require 'legion/extensions/mind_growth/helpers/candidate_repair'
require 'legion/extensions/mind_growth/helpers/rejected_repair_history'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::RejectedRepairHistory do
  let(:path) { 'lib/rejected_history/target.rb' }
  let(:dependency_path) { 'lib/rejected_history/private_future.rb' }
  let(:dependency) { "module PrivateHistoryFuture; VALUE = 'PRIVATE_EXECUTION_BODY_SENTINEL'; end\n" }
  let(:statement) { 'data = input' }
  let(:replacement) { 'data = input.to_s' }
  let(:source) do
    <<~RUBY
      require 'rejected_history/private_future'
      module RejectedHistoryTarget
        def self.call(input)
          #{statement}
          data
        end
      end
    RUBY
  end
  let(:scope) do
    { path: path, source_sha256: sha(source), task: 'Preserve the public entry point and satisfy its independent requirements.',
      statements: [{ method: 'call', line: 4, sha256: sha(statement) }] }
  end
  let(:policy) { { enabled: true, scope: scope, provider: nil, instance: nil, model: nil, seed: nil, temperature: nil, top_p: nil } }
  let(:suite) do
    <<~RUBY
      RSpec.describe RejectedHistoryTarget do
        it('SEALED_SUITE_SENTINEL') { expect(described_class.call(nil)).to eq('') }
        it('preserves numeric input') { expect(described_class.call(7)).to eq(7) }
        it('preserves text input') { expect(described_class.call('ready')).to eq('ready') }
      end
    RUBY
  end

  around do |example|
    Dir.mktmpdir('rejected-repair-history', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      @request = baseline_request
      growth = { enabled: true, autonomous_build: true, base_path: @root, canary: nil,
                 canary_limits: { max_revisions: 1, output_tokens: 8192 },
                 local_verification: { enabled: true, request: @request, repair: policy } }
      validation = { syntax_check: true, run_specs: true, llm_review: true, quality_gate: { enabled: false } }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }, codegen: { self_generate: { validation: validation } }) { example.run }
    end
  end

  before do
    stub_const('Legion::Extensions::Codegen::Client', Class.new { include Legion::Extensions::Codegen::Helpers::StatementEditor })
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |**arguments|
      expect(arguments.dig(:caller, :operation)).to eq('local_verification_repair')
      edits = { edits: [{ path: path, before: statement, after: replacement }] }
      { valid: true, data: edits, raw: Legion::JSON.dump(edits), metadata: {
        request_id: 'native-unit-history-attempt', routing: { provider: 'unit-provider', model: 'unit-model' },
        stop: { reason: 'end_turn' }, tokens: { output: 32 }, output_limit: { requested_max_tokens: 8192, effective_max_tokens: 8192 }
      } }
    end
  end

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  def pin(request, name, bytes)
    file = File.join(@root, "#{name}.json")
    File.write(file, bytes)
    request[:"#{name}_path"] = file
    request[:"#{name}_sha256"] = sha(bytes)
  end

  def baseline_request
    source_root = File.join(@root, 'source')
    FileUtils.mkdir_p(File.dirname(File.join(source_root, path)))
    File.write(File.join(source_root, path), source)
    operator_scope = { source: 'operator', repository: 'example/rejected-history', base_revision: 'a' * 40, objective: scope[:task],
                       files: [{ path: path, sha256: sha(source) }] }
    request = { mode: 'baseline', trial_id: 'history-unit', run_id: 'first', path: path, source_root: source_root, source_layout: 'canonical' }
    pin(request, :scope, Legion::JSON.dump(operator_scope))
    pin(request, :prelude, "# separately executed setup\n")
    pin(request, :spec, suite)
    pin(request, :verification_dependencies, Legion::JSON.dump({ schema_version:   1,
                                                                 readonly_sources: [{ path: dependency_path, source: dependency, sha256: sha(dependency) }] }))
    checks = Array.new(3) do |index|
      native = "./spec/generated_spec.rb[1:#{index + 1}]"
      { check_id: "public.#{index}", native_rspec_id: native, opaque_example_id: sha(Legion::JSON.dump([request[:spec_sha256], native])) }
    end
    mapping = { source_sha256: sha(source), spec_sha256: request[:spec_sha256], prelude_sha256: request[:prelude_sha256],
                verifier_sha256: request[:spec_sha256], case_manifest_sha256: request[:scope_sha256],
                required_example_count: 3, required_pending: 0, required_suite_errors: 0, required_checks: checks }
    pin(request, :suite, Legion::JSON.dump(mapping))
    request
  end

  def rejected_episode
    verifier = Legion::Extensions::MindGrowth::Helpers::CandidateVerification
    baseline = verifier.new.verify(request: @request, canary: nil)
    expect(baseline).to include(success: true, assessment_status: :failed)
    original = { kind: 'evaluation', id: baseline.fetch(:evaluation_id) }
    generated = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.advance(parent: original)
    expect(generated).to include(success: true, status: :revision_generated)
    result = verifier.new.verify_repair(parent: original, generation_id: generated.fetch(:generation_id))
    expect(result).to include(qualified: false, approved: false)
    file = File.join(@root, "verification-record-#{result.fetch(:verification_id)}.json")
    [{ kind: 'verification', id: result[:verification_id], record_sha256: sha(File.binread(file)) }, original]
  end

  def fresh_episode(reference:, run_id: 'second', limits: {})
    request = @request.merge(run_id: run_id, rejected_history: reference)
    growth = { local_verification: { request: request }, canary_limits: limits }
    Legion::Settings.with_overlay(extensions: { mind_growth: growth }) do
      result = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verify(request: request, canary: nil)
      expect(result).to include(success: true, assessment_status: :failed)
      yield({ kind: 'evaluation', id: result.fetch(:evaluation_id) })
    end
  end

  it 'restores real native rejection facts without transferring parent authority or private verification bodies' do
    reference, original = rejected_episode
    before = Dir.glob(File.join(@root, '*.json')).to_h { |file| [file, sha(File.binread(file))] }
    fresh_episode(reference: reference) do |parent|
      facts = described_class.new.read(reference: reference, parent: parent)
      expect(facts).to include(source: 'independent_rejected_repair', reference: reference)
      expect(facts[:original_parent]).to include(original)
      expect(facts[:generation]).to include(request_id: 'native-unit-history-attempt')
      expect(facts[:edits]).to eq([{ path: path, method: 'call', line: 4, before_sha256: sha(statement), before: statement, after: replacement }])
      expect(facts[:outcome]).to include(stage: 'specs', verdict: 'revise', model_reviewed: false, qualified: false, approved: false)
      expect(facts[:outcome][:checks].count { |row| row[:before_status] != row[:after_status] }).to eq(2)
      expect(facts.dig(:outcome, :after_counts)).to include(examples: 3, passed: 2, failures: 1, pending: 0, errors: 0)
      expect(facts).to be_frozen
      expect(facts[:edits].first[:after]).to be_frozen
      expect { facts[:outcome][:checks].first[:after_status].replace('passed') }.to raise_error(FrozenError)
      expect(Legion::JSON.dump(facts)).not_to include('PRIVATE_EXECUTION_BODY_SENTINEL', 'SEALED_SUITE_SENTINEL', 'spec_code', 'issues', source)
      before.each { |file, checksum| expect(sha(File.binread(file))).to eq(checksum) }
    end
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'requires a fresh independent evaluation identity instead of granting another attempt to the original parent' do
    reference, original = rejected_episode
    expect(described_class.new.read(reference: reference, parent: original)).to be_nil
    expect(described_class.new.read(reference: reference, parent: reference.slice(:kind, :id))).to be_nil
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'refuses the same run even when a new history field produced a distinct evaluation record' do
    reference, = rejected_episode
    fresh_episode(reference: reference, run_id: 'first') do |parent|
      expect(described_class.new.read(reference: reference, parent: parent)).to be_nil
    end
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'refuses changed controls without weakening the original evidence or spending another call' do
    reference, = rejected_episode
    fresh_episode(reference: reference, limits: { output_tokens: 4096 }) do |parent|
      expect(described_class.new.read(reference: reference, parent: parent)).to be_nil
    end
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'refuses a raw receipt digest mismatch and an untrusted caller-supplied parent body' do
    reference, = rejected_episode
    fresh_episode(reference: reference) do |parent|
      expect(described_class.new.read(reference: reference.merge(record_sha256: '0' * 64), parent: parent)).to be_nil
      expect(described_class.new.read(reference: reference, parent: parent.merge(sources: { path => source }))).to be_nil
    end
  end

  it 'refuses mutated immutable receipt bytes through the real cold reader' do
    reference, = rejected_episode
    fresh_episode(reference: reference) do |parent|
      file = File.join(@root, "verification-record-#{reference[:id]}.json")
      File.chmod(0o600, file)
      File.open(file, 'a') { |stream| stream.write(' ') }
      expect(described_class.new.read(reference: reference, parent: parent)).to be_nil
    end
  end

  it 'refuses a noncanonical archive file with a second hard link' do
    reference, = rejected_episode
    fresh_episode(reference: reference) do |parent|
      file = File.join(@root, "verification-record-#{reference[:id]}.json")
      File.link(file, File.join(@root, 'extra-link.json'))
      expect(described_class.new.read(reference: reference, parent: parent)).to be_nil
    end
  end

  it 'does not recursively import a later episode that already consumed history' do
    reference, = rejected_episode
    nested = nil
    fresh_episode(reference: reference) do |parent|
      generated = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.advance(parent: parent)
      expect(generated).to include(status: :revision_generated)
      result = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verify_repair(
        parent: parent, generation_id: generated.fetch(:generation_id)
      )
      expect(result).to include(qualified: false, approved: false)
      file = File.join(@root, "verification-record-#{result.fetch(:verification_id)}.json")
      nested = { kind: 'verification', id: result[:verification_id], record_sha256: sha(File.binread(file)) }
    end
    fresh_episode(reference: nested, run_id: 'third') do |parent|
      expect(described_class.new.read(reference: nested, parent: parent)).to be_nil
    end
    expect(Legion::LLM).to have_received(:structured).twice
  end
end
