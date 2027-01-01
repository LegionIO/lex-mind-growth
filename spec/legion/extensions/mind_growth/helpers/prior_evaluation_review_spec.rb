# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'legion/extensions/codegen/helpers/proposal'
require 'legion/extensions/eval'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateVerification do
  let(:source) { "module PriorReviewExample\n  def self.value = :old\nend\n" }
  let(:candidate) { source.sub(':old', ':new') }
  let(:prelude) { "# frozen_string_literal: true\n" }
  let(:prior_spec) do
    <<~RUBY
      RSpec.describe 'supplemental oracle suite' do
        it('checks the result') { expect(PriorReviewExample.value).to eq(:new) }
        it('keeps the value type') { expect(PriorReviewExample.value).to be_a(Symbol) }
        it('keeps the public entry point') { expect(PriorReviewExample).to respond_to(:value) }
      end
    RUBY
  end
  let(:main_spec) do
    <<~RUBY
      RSpec.describe 'seven independent parent checks' do
        it('returns the requested value') { expect(PriorReviewExample.value).to eq(:new) }
        it('keeps its text projection') { expect(PriorReviewExample.value.to_s).to eq('new') }
        it('keeps its inspected projection') { expect(PriorReviewExample.value.inspect).to eq(':new') }
        it('keeps its collection projection') { expect([PriorReviewExample.value]).to include(:new) }
        it('keeps the value type') { expect(PriorReviewExample.value).to be_a(Symbol) }
        it('keeps the public entry point') { expect(PriorReviewExample).to respond_to(:value) }
        it('keeps its signature') { expect(PriorReviewExample.method(:value).parameters).to eq([]) }
      end
    RUBY
  end

  around do |example|
    Dir.mktmpdir('prior-evaluation-review', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      @review_contexts = []
      example.run
    end
  end

  before do
    stub_const('Legion::Extensions::Codegen::Client', Class.new { include Legion::Extensions::Codegen::Helpers::Proposal })
    expect(Legion::LLM).not_to receive(:structured)
    allow(Legion::Extensions::Eval::Runners::AgenticReview).to receive(:review_output) do |**arguments|
      @review_contexts << arguments.fetch(:input)
      { recommendation: 'revise', confidence: 1.0, issues: ['Independent review still requires a decision.'], explanation: 'No approval supplied.' }
    end
  end

  def sha(bytes)
    Digest::SHA256.hexdigest(bytes)
  end

  def pin(request, name, bytes, prefix)
    location = File.join(@root, "#{prefix}-#{name}.txt")
    File.write(location, bytes)
    request[:"#{name}_path"] = location
    request[:"#{name}_sha256"] = sha(bytes)
  end

  def admitted(request, &)
    growth = { enabled: true, autonomous_build: true, base_path: @root, canary: nil, canary_limits: { output_tokens: 2048 },
               local_verification: { enabled: true, request: request } }
    validation = { syntax_check: true, run_specs: true, llm_review: true, quality_gate: { enabled: false } }
    Legion::Settings.with_overlay(extensions: { mind_growth: growth }, codegen: { self_generate: { validation: validation } }, &)
  end

  def request_for(bytes:, path:, name:, mode:, specs:)
    source_root = File.join(@root, "#{name}-source")
    FileUtils.mkdir_p(File.dirname(File.join(source_root, path)))
    File.write(File.join(source_root, path), bytes)
    scope = { source: 'operator', objective: 'Return the requested public value while preserving the entry point.',
              files: [{ path: path, sha256: sha(bytes) }] }
    if mode == 'baseline'
      scope[:asset] = { kind: 'qualification_fixture', id: name, sha256: sha(bytes) }
    else
      scope[:repository] = 'example/review'
      scope[:base_revision] = 'a' * 40
    end
    request = { mode: mode, trial_id: 'prior-evaluation-integration', run_id: name, source_root: source_root, path: path }
    { scope: Legion::JSON.dump(scope), prelude: prelude, spec: specs }.each { |key, value| pin(request, key, value, name) }
    request
  end

  def prior_evaluation(bytes: candidate, name: 'supplemental')
    request = request_for(bytes: bytes, path: 'executed.rb', name: name, mode: 'baseline', specs: prior_spec)
    checks = Array.new(3) do |index|
      id = "./spec/generated_spec.rb[1:#{index + 1}]"
      { check_id: "supplemental.#{index}", native_rspec_id: id, opaque_example_id: sha(Legion::JSON.dump([request[:spec_sha256], id])) }
    end
    mapping = { source_sha256: sha(bytes), spec_sha256: request[:spec_sha256], prelude_sha256: request[:prelude_sha256],
                verifier_sha256: request[:spec_sha256], case_manifest_sha256: request[:scope_sha256],
                required_example_count: 3, required_pending: 0, required_suite_errors: 0, required_checks: checks }
    pin(request, :suite, Legion::JSON.dump(mapping), name)
    result = admitted(request) { described_class.new.verify(request: request, canary: nil) }
    expect(result).to include(success: true, status: :baseline_recorded, qualified: false, approved: false)
    expect(@review_contexts).to be_empty
    [result.fetch(:evaluation_id), request]
  end

  def verify_with(prior_id)
    request = request_for(bytes: source, path: 'lib/repair.rb', name: 'seven-check-parent', mode: 'operator_control', specs: main_spec)
    proposal = { edits: [{ path: request[:path], before: ':old', after: ':new' }] }
    pin(request, :proposal, Legion::JSON.dump(proposal), 'seven-check-parent')
    request[:prior_evaluation_ids] = [prior_id]
    result = admitted(request) { described_class.new.verify(request: request, canary: nil) }
    record = Legion::JSON.load(File.read(File.join(@root, result.fetch(:artifact))))
    [result, record, request]
  end

  it 'assembles authentic separately executed diagnostics for the exact source before the native review boundary' do
    id, prior = prior_evaluation
    result, record, parent = verify_with(id)

    expect(result).to include(qualified: true, approved: false)
    expect(record.dig(:binding, :limits, :output_tokens)).to eq(2048)
    expect(record.dig(:qualification, :baseline_counts)).to include(examples: 7, failures: 4)
    expect(record.dig(:qualification, :candidate_counts)).to include(examples: 7, failures: 0)
    expect(@review_contexts.size).to eq(1)
    context = @review_contexts.first
    expect(context.dig(:source_change, :target)).to eq('lib/repair.rb')
    expect(context.dig(:evaluation_assembly, :wrapper_sha256)).to eq(sha("#{prelude}\n#{candidate}"))
    expect(context.dig(:native_measured_stages, :specs, :evidence, :counts)).to include(examples: 7, failures: 0)
    expect(context[:prior_diagnostics]).to contain_exactly(include(
                                                             id: id, target: 'executed.rb', source_side: 'after', source_sha256: sha(candidate),
                                                             spec_sha256: prior[:spec_sha256], suite_sha256: prior[:suite_sha256],
                                                             counts: include(examples: 3, failures: 0)
                                                           ))
    expect(prior[:spec_sha256]).not_to eq(parent[:spec_sha256])
    expect(Legion::JSON.dump(context)).not_to include('supplemental oracle suite', prior_spec, 'No approval supplied.')
    expect(record.dig(:candidate, :verdict)).to eq('revise')
    expect(record[:approved]).to be(false)
  end

  it 'rejects an unknown prior evaluation identity before any model review' do
    prior_evaluation
    result, record = verify_with('f' * 64)

    expect(result).to include(success: false, approved: false)
    expect(record[:candidate]).to include(reason: 'invalid_supplemental_diagnostics')
    expect(@review_contexts).to be_empty
  end

  it 'rejects an authentic evaluation of different executed source before any model review' do
    id, = prior_evaluation(bytes: candidate.sub(':new', ':foreign'), name: 'foreign-source')
    result, record = verify_with(id)

    expect(result).to include(success: false, approved: false)
    expect(record[:candidate]).to include(reason: 'invalid_supplemental_diagnostics')
    expect(@review_contexts).to be_empty
  end
end
