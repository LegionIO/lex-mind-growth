# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/eval'
require 'legion/extensions/mind_growth/helpers/candidate_repair'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateRepair, 'canonical proposer input custody' do
  let(:path) { 'lib/canonical_proposer/target.rb' }
  let(:dependency_path) { 'lib/canonical_proposer/private_future.rb' }
  let(:sentinel) { 'SEALED_EXECUTION_ONLY_FUTURE_BODY_SENTINEL' }
  let(:dependency) { "module CanonicalPrivateFuture\n  def self.unseen_policy = '#{sentinel}'\nend\n" }
  let(:statement) { 'data = input' }
  let(:source) do
    <<~RUBY
      require 'canonical_proposer/private_future'
      module CanonicalProposerTarget
        def self.call(input)
          #{statement}
          data
        end
      end
    RUBY
  end
  let(:objective) { 'Normalize the supplied value while preserving its public entry point.' }
  let(:policy) do
    line = source.lines.find_index { |text| text.strip == statement } + 1
    scope = { path: path, source_sha256: sha(source), task: objective,
              statements: [{ method: 'call', line: line, sha256: sha(statement) }] }
    { enabled: true, scope: scope, provider: nil, instance: nil, model: nil, seed: nil, temperature: nil, top_p: nil }
  end
  let(:suite) do
    <<~RUBY
      RSpec.describe CanonicalProposerTarget do
        it('normalizes empty input') { expect(described_class.call(nil)).to eq('') }
        it('keeps valid input') { expect(described_class.call('ready')).to eq('ready') }
        it('keeps the entry point') { expect(described_class.method(:call).parameters).to eq([[:req, :input]]) }
      end
    RUBY
  end

  around do |example|
    Dir.mktmpdir('canonical-proposer-input', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      @request = baseline_request
      @submitted = []
      growth = { enabled: true, autonomous_build: true, base_path: @root, canary: nil,
                 canary_limits: { max_revisions: 1, output_tokens: 2048 },
                 local_verification: { enabled: true, request: @request, repair: policy } }
      validation = { syntax_check: true, run_specs: true, llm_review: true, quality_gate: { enabled: false } }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }, codegen: { self_generate: { validation: validation } }) { example.run }
    end
  end

  before do
    stub_const('Legion::Extensions::Codegen::Client', Class.new { include Legion::Extensions::Codegen::Helpers::StatementEditor })
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |**arguments|
      @submitted << arguments
      { valid: false, raw: '{}', data: {}, metadata: {} }
    end
  end

  def sha(bytes)
    Digest::SHA256.hexdigest(bytes)
  end

  def pin(request, name, bytes)
    filename = File.join(@root, "#{name}.json")
    File.write(filename, bytes)
    request[:"#{name}_path"] = filename
    request[:"#{name}_sha256"] = sha(bytes)
  end

  def baseline_request
    source_root = File.join(@root, 'source')
    FileUtils.mkdir_p(File.dirname(File.join(source_root, path)))
    File.write(File.join(source_root, path), source)
    scope = { source: 'operator', asset: { kind: 'qualification_fixture', id: 'canonical-proposer-sentinel', sha256: sha(source) },
              objective: objective, files: [{ path: path, sha256: sha(source) }] }
    request = { mode: 'baseline', trial_id: 'canonical-proposer-sentinel', run_id: 'first', source_root: source_root, path: path,
                source_layout: 'canonical' }
    pin(request, :scope, Legion::JSON.dump(scope))
    pin(request, :prelude, "# frozen_string_literal: true\n")
    pin(request, :spec, suite)
    dependencies = { schema_version: 1, readonly_sources: [{ path: dependency_path, source: dependency, sha256: sha(dependency) }] }
    pin(request, :verification_dependencies, Legion::JSON.dump(dependencies))
    pin(request, :suite, Legion::JSON.dump(suite_mapping(request)))
    request
  end

  def suite_mapping(request)
    checks = Array.new(3) do |index|
      id = "./spec/generated_spec.rb[1:#{index + 1}]"
      { check_id: "public.#{index}", native_rspec_id: id, opaque_example_id: sha(Legion::JSON.dump([request[:spec_sha256], id])) }
    end
    { source_sha256: sha(source), spec_sha256: request[:spec_sha256], prelude_sha256: request[:prelude_sha256],
      verifier_sha256: request[:spec_sha256], case_manifest_sha256: request[:scope_sha256],
      required_example_count: 3, required_pending: 0, required_suite_errors: 0, required_checks: checks }
  end

  it 'keeps private execution dependency bodies out of the final native structured request' do
    result = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verify(request: @request, canary: nil)
    expect(result).to include(success: true, status: :baseline_recorded, assessment_status: :failed)
    expect(@submitted).to be_empty
    record = Legion::JSON.load(File.read(File.join(@root, result.fetch(:artifact))))
    evidence = record.dig(:evaluation, :stages, :specs, :evidence)
    expect(evidence).to include(code_sha256: sha(source), counts: include(examples: 3, failures: 1, pending: 0, errors: 0))
    expect(evidence.dig(:source_snapshot, :source_digests)).to include(dependency_path.to_sym => sha(dependency))
    expect(record[:input_sources].transform_keys(&:to_s)).to eq(path => source)
    expect(Legion::JSON.dump(record)).not_to include(sentinel, 'unseen_policy')

    generated = described_class.new.advance(parent: { kind: 'evaluation', id: result.fetch(:evaluation_id) })

    expect(@submitted.size).to eq(1)
    final_request = @submitted.first
    expect(final_request[:messages].last[:content]).to include(statement)
    expect(Legion::JSON.dump(final_request)).not_to include(sentinel, 'unseen_policy')
    payload = Legion::JSON.load(final_request[:messages].last[:content])
    expect(payload[:caller_context]).to be_nil
    expect(generated).to include(success: false, approved: false, reason: :invalid_native_receipt)
  end
end
