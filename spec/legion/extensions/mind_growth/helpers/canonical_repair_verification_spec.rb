# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/eval'
require 'legion/extensions/mind_growth/helpers/candidate_repair'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateVerification, 'canonical generated regrade' do
  let(:path) { 'lib/canonical_regrade/target.rb' }
  let(:dependency_path) { 'lib/canonical_regrade/private_future.rb' }
  let(:sentinel) { 'FUTURE_TASK_BODY_SENTINEL' }
  let(:dependency) { "module CanonicalRegradeFuture; def self.unseen_policy = '#{sentinel}'; end\n" }
  let(:statement) { 'data = input' }
  let(:source) do
    <<~RUBY
      require 'canonical_regrade/private_future'
      module CanonicalRegradeTarget
        def self.call(input)
          #{statement}
          data
        end
      end
    RUBY
  end
  let(:changed) { source.sub(statement, 'data = input.to_s') }
  let(:objective) { 'Normalize the supplied value while preserving its public entry point.' }
  let(:review_recommendation) { 'revise' }
  let(:policy) do
    line = source.lines.find_index { |text| text.strip == statement } + 1
    { enabled: true, provider: nil, instance: nil, model: nil, seed: nil, temperature: nil, top_p: nil,
      scope: { path: path, source_sha256: sha(source), task: objective,
               statements: [{ method: 'call', line: line, sha256: sha(statement) }] } }
  end
  let(:suite) do
    <<~RUBY
      RSpec.describe CanonicalRegradeTarget do
        it('SEALED_SUITE_SENTINEL') do
          input = File.exist?(#{@flag.inspect}) ? '' : nil
          expect(described_class.call(input)).to eq('')
        end
        it('retains valid input') { expect(described_class.call('ready')).to eq('ready') }
        it('uses the canonical implementation') do
          expect(described_class.method(:call).parameters).to eq([[:req, :input]])
          expect(described_class.method(:call).source_location.first).to eq(File.expand_path(#{path.inspect}))
        end
      end
    RUBY
  end

  around do |example|
    Dir.mktmpdir('canonical-regrade', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      @flag = File.join(@root, 'changed-independent-input')
      @request = baseline_request
      @calls = []
      growth = { enabled: true, autonomous_build: true, base_path: @root, canary: nil, canary_limits: { max_revisions: 1, output_tokens: 2048 },
                 local_verification: { enabled: true, request: @request, repair: policy } }
      validation = { syntax_check: true, run_specs: true, llm_review: true, quality_gate: { enabled: false } }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }, codegen: { self_generate: { validation: validation } }) { example.run }
    end
  end

  before do
    stub_const('Legion::Extensions::Codegen::Client', Class.new { include Legion::Extensions::Codegen::Helpers::StatementEditor })
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |**arguments|
      @calls << arguments
      if arguments.dig(:caller, :operation).to_s == 'local_verification_repair'
        edits = { edits: [{ path: path, before: statement, after: generation_statement }] }
        { valid: true, data: edits, raw: Legion::JSON.dump(edits), metadata: {
          request_id: "unit-native-generation-#{@calls.size}", routing: { provider: 'unit-provider', model: 'unit-model' },
          stop: { reason: 'end_turn' }, tokens: { output: 32 }
        } }
      else
        review_response
      end
    end
  end

  def sha(value) = Digest::SHA256.hexdigest(value)
  def generation_statement = 'data = input.to_s'
  def example_count = 3

  def review_response
    body = { recommendation: review_recommendation, confidence: 1.0, issues: [], explanation: 'Independent review is retained.' }
    Legion::LLM::Inference::Response.build(
      request_id: "unit-native-review-#{@calls.size}", conversation_id: "unit-native-conversation-#{@calls.size}",
      message: { content: Legion::JSON.dump(body) },
      routing: { provider: 'unit-provider', instance: 'unit-instance', model: 'unit-model' },
      tokens: { output: 32 }, stop: { reason: 'end_turn' }
    )
  end

  def repair_request
    @calls.reverse.find { |call| call.dig(:caller, :operation).to_s == 'local_verification_repair' }
  end

  def pin(request, name, bytes)
    location = File.join(@root, "#{name}.json")
    File.write(location, bytes)
    request[:"#{name}_path"] = location
    request[:"#{name}_sha256"] = sha(bytes)
  end

  def baseline_request
    source_root = File.join(@root, 'source')
    FileUtils.mkdir_p(File.dirname(File.join(source_root, path)))
    File.write(File.join(source_root, path), source)
    scope = { source: 'operator', repository: 'example/canonical-regrade', base_revision: 'a' * 40, objective: objective,
              files: [{ path: path, sha256: sha(source) }] }
    request = { mode: 'baseline', trial_id: 'canonical-regrade', run_id: 'first', source_root: source_root, path: path, source_layout: 'canonical' }
    pin(request, :scope, Legion::JSON.dump(scope))
    pin(request, :prelude, "# separately executed setup\n")
    pin(request, :spec, suite)
    pin(request, :verification_dependencies, Legion::JSON.dump({ schema_version:   1,
                                                                 readonly_sources: [{ path: dependency_path, source: dependency, sha256: sha(dependency) }] }))
    checks = Array.new(example_count) do |index|
      id = "./spec/generated_spec.rb[1:#{index + 1}]"
      { check_id: "public.#{index}", native_rspec_id: id, opaque_example_id: sha(Legion::JSON.dump([request[:spec_sha256], id])) }
    end
    mapping = { source_sha256: sha(source), spec_sha256: request[:spec_sha256], prelude_sha256: request[:prelude_sha256],
                verifier_sha256: request[:spec_sha256], case_manifest_sha256: request[:scope_sha256],
                required_example_count: example_count, required_pending: 0, required_suite_errors: 0, required_checks: checks }
    pin(request, :suite, Legion::JSON.dump(mapping))
    request
  end

  def generated_child
    baseline = described_class.new.verify(request: @request, canary: nil)
    expect(baseline).to include(success: true, assessment_status: :failed)
    parent = { kind: 'evaluation', id: baseline.fetch(:evaluation_id) }
    child = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.advance(parent: parent)
    expect(child).to include(success: true, status: :revision_generated, approved: false)
    [parent, child]
  end

  def verify_child(parent, child)
    described_class.new.verify_repair(parent: parent, generation_id: child.fetch(:generation_id))
  end

  def cold_read(verification_id:)
    profile = File.join(@root, 'cold-reader-profile.json')
    output = File.join(@root, 'cold-reader-result.json')
    home = File.join(@root, 'cold-reader-home')
    FileUtils.mkdir_p(home, mode: 0o700)
    config = { extensions: { mind_growth: Legion::Settings.dig(:extensions, :mind_growth) },
               codegen:    { self_generate: { validation: Legion::Settings.dig(:codegen, :self_generate, :validation) } } }
    File.write(profile, Legion::JSON.dump(config))
    environment = { 'HOME' => home, 'TMPDIR' => home, 'LEGION_DNS_BOOTSTRAP' => 'false',
                    'PATH' => [File.dirname(RbConfig.ruby), '/usr/bin', '/bin'].join(File::PATH_SEPARATOR),
                    'GEM_HOME' => Gem.dir, 'GEM_PATH' => Gem.path.join(File::PATH_SEPARATOR),
                    'BUNDLE_GEMFILE' => File.expand_path('Gemfile') }
    _, error, status = Open3.capture3(environment, RbConfig.ruby, '-Ilib', '-Ispec', 'spec/support/cold_candidate_reader.rb',
                                      profile, verification_id, output, unsetenv_others: true, close_others: true)
    expect(status).to be_success, error
    Legion::JSON.load(File.binread(output))
  end

  it 'runs independent raw arms with unchanged setup and retains the full candidate review policy' do
    parent, child = generated_child
    result = verify_child(parent, child)
    expect(result).to include(qualified: true, approved: false)
    record = Legion::JSON.load(File.read(File.join(@root, result.fetch(:artifact))))
    before = record.dig(:baseline, :stages, :specs, :evidence)
    after = record.dig(:candidate, :stages, :specs, :evidence)
    expect(before[:code_sha256]).to eq(sha(source))
    expect(after[:code_sha256]).to eq(sha(changed))
    expect(before[:pid]).not_to eq(after[:pid])
    expect(after[:spec_sha256]).to eq(before[:spec_sha256])
    expect(after[:source_snapshot][:setup_sha256]).to eq(before[:source_snapshot][:setup_sha256])
    expect(after[:source_snapshot][:source_digests][dependency_path.to_sym]).to eq(sha(dependency))
    expect(record[:execution_custody]).to include(passed: true)
    expect(record.dig(:candidate, :verdict)).to eq('revise')
    expect(@calls.size).to eq(2)
    expect(Legion::JSON.dump(@calls)).not_to include(sentinel, 'unseen_policy', 'SEALED_SUITE_SENTINEL', 'wrapper_sha256')
    expect(described_class.new.verified(verification_id: result[:verification_id])).to be_nil
    refused = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.advance(parent: { kind: 'verification', id: result[:verification_id] })
    expect(refused).to include(success: false, reason: :invalid_parent_verification)
    expect(@calls.size).to eq(2)
  end

  it 'does not propose a repair from an authentic passing baseline' do
    File.write(@flag, 'independent requirement already satisfied')
    baseline = described_class.new.verify(request: @request, canary: nil)
    expect(baseline).to include(success: true, assessment_status: :passed)
    refused = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.advance(parent: { kind: 'evaluation', id: baseline[:evaluation_id] })
    expect(refused).to include(success: false, reason: :invalid_parent_verification)
    expect(@calls).to be_empty
  end

  it 'records an immutable refusal and spends no review when the before arm unexpectedly passes' do
    parent, child = generated_child
    parent_path = File.join(@root, "evaluation-record-#{parent[:id]}.json")
    original = File.binread(parent_path)
    File.write(@flag, 'independent input changed')
    result = verify_child(parent, child)
    expect(result).to include(success: false, reason: :canonical_baseline_mismatch, approved: false, candidate_evaluated: false)
    refusal = Legion::JSON.load(File.read(File.join(@root, result.fetch(:artifact))))
    expect(refusal).to include(parent: parent, qualified: false, approved: false)
    expect(refusal.dig(:actual_before, :stages, :specs)).to include(passed: true)
    expect(refusal).not_to have_key(:verification_id)
    expect(verify_child(parent, child)).to include(refusal_id: result[:refusal_id], replayed: true)

    # The enrolled verifier persists the binding digest in its exclusive
    # review lock. A fresh worker must consume a refusal even after source drift.
    lock = File.join(@root, "repair-verification-#{child[:generation_id]}.json.lock")
    File.write(lock, refusal[:binding_sha256])
    File.write(File.join(@request[:source_root], path), changed)
    identity = { root: @root, parent: parent, generation_id: child[:generation_id], parent_record_sha256: sha(original) }
    expect(described_class.new.dispatched_refusal(**identity)).to include(
      success: false, approved: false, candidate_evaluated: false, refusal_id: result[:refusal_id], replayed: true
    )
    File.write(lock, 'a' * 64)
    expect(described_class.new.dispatched_refusal(**identity)).to include(success: false, reason: :stale_canonical_before_refusal)
    expect(File.binread(parent_path)).to eq(original)
    expect(@calls.size).to eq(1)
  end

  context 'with an approving transport claim but unbound native evidence' do
    let(:review_recommendation) { 'approve' }

    %i[code_sha256 examples].each do |field|
      it "refuses first-publication qualification when native #{field} no longer binds the actual candidate" do
        parent, child = generated_child
        allow(Legion::Extensions::Eval::Client).to receive(:new).and_wrap_original do |constructor, **options|
          client = constructor.call(**options)
          allow(client).to receive(:review_generated).and_wrap_original do |review, **arguments|
            result = review.call(**arguments)
            evidence = result.dig(:stages, :specs, :evidence)
            if field == :examples
              evidence[:examples].first[:id] = sha('unrelated requirement')
            else
              evidence[:code_sha256] = sha('different raw candidate')
            end
            evidence[:evidence_sha256] = sha(Legion::JSON.dump(evidence.except(:evidence_sha256)))
            result
          end
          client
        end
        result = verify_child(parent, child)
        expect(result).to include(qualified: false, approved: false)
        record = Legion::JSON.load(File.read(File.join(@root, result.fetch(:artifact))))
        expect(record[:execution_custody]).to include(passed: false)
        expect(record.dig(:qualification, :passed)).to be(false)
        expect(record.dig(:candidate, :verdict)).to eq('approve')
        expect(record.dig(:approval, :passed)).to be(false)
        expect(described_class.new.verified(verification_id: result[:verification_id])).to be_nil
      end
    end
  end

  context 'with a positive native policy decision from the final transport double' do
    let(:review_recommendation) { 'approve' }

    it 'cold-authenticates the unchanged chain and refuses independently rehashed outer policy drift' do
      parent, child = generated_child
      result = verify_child(parent, child)
      expect(result).to include(qualified: true, approved: true)
      record = Legion::JSON.load(File.read(File.join(@root, result.fetch(:artifact))))
      Legion::Settings.with_overlay(codegen: { self_generate: { validation: { llm_review: false } } }) do
        expect(described_class.new.verified(verification_id: result[:verification_id])).not_to be_nil
      end
      %i[request limits repair policy].each do |field|
        changed_record = Legion::JSON.load(Legion::JSON.dump(record))
        alter_policy(changed_record[:binding], field)
        changed_record[:verification_id] = sha(Legion::JSON.dump(changed_record.except(:verification_id)))
        location = File.join(@root, "verification-record-#{changed_record[:verification_id]}.json")
        File.open(location, 'wx', 0o400) { |file| file.write(Legion::JSON.dump(changed_record)) }
        expect(described_class.new.verified(verification_id: changed_record[:verification_id])).to be_nil
      end
      expect(@calls.size).to eq(2)
    end
  end

  context 'with one authenticated rejection from a separate episode' do
    let(:review_recommendation) { 'approve' }
    let(:suite) do
      super().sub("  it('uses the canonical implementation')",
                  "  it('normalizes false') { expect(described_class.call(false)).to eq('false') }\n  it('uses the canonical implementation')")
    end

    def example_count = 4
    def generation_statement = @request.key?(:rejected_history) ? 'data = input.to_s' : "data = input || ''"

    it 'binds factual final input and cold consumption to fresh authority and refuses a rehashed history claim' do
      old_parent, old_child = generated_child
      rejected = verify_child(old_parent, old_child)
      expect(rejected).to include(qualified: false, approved: false)
      archive = File.join(@root, "verification-record-#{rejected[:verification_id]}.json")
      original_bytes = File.binread(archive)
      reference = { kind: 'verification', id: rejected[:verification_id], record_sha256: sha(original_bytes) }
      @request = @request.merge(run_id: 'later-episode', trial_id: 'later-history-trial', rejected_history: reference)
      Legion::Settings.with_overlay(extensions: { mind_growth: { local_verification: { request: @request } } }) do
        baseline = described_class.new.verify(request: @request, canary: nil)
        expect(baseline).to include(success: true, assessment_status: :failed)
        parent = { kind: 'evaluation', id: baseline.fetch(:evaluation_id) }
        preview = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.advance(parent: parent, inspect_only: true)
        expect(preview).to include(success: true, status: :input_prepared)
        child = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.advance(parent: parent)
        expect(child).to include(success: true, status: :revision_generated)
        proposal = Legion::JSON.load(File.read(File.join(@root, child.fetch(:artifact))))
        metadata = proposal.dig(:binding, :rejected_history)
        expect(metadata).to eq(preview[:rejected_history])
        expect(metadata.except(:projection_sha256)).to eq(reference)
        expect(proposal.dig(:binding, :input_mechanism, :rejected_history)).to eq(metadata)
        prompt = repair_request.fetch(:message)
        projection = Legion::JSON.load(prompt).dig(:evidence, :rejected_history)
        expect(projection).to include(source: 'independent_rejected_repair', reference: reference)
        expect(projection.dig(:outcome, :stage)).to eq('specs')
        expect(sha(Legion::JSON.dump(projection))).to eq(metadata[:projection_sha256])
        expect(sha(prompt)).to eq(preview[:input_sha256])
        expect(Legion::JSON.dump(@calls)).not_to include(sentinel, 'unseen_policy', 'SEALED_SUITE_SENTINEL')
        result = verify_child(parent, child)
        expect(result).to include(qualified: true, approved: true)
        expect(described_class.new.verified(verification_id: result[:verification_id])).not_to be_nil
        current = Legion::JSON.load(File.read(File.join(@root, result.fetch(:artifact))))
        expect(current[:rejected_history_custody]).to include(passed: true)
        current[:binding][:rejected_history][:projection_sha256] = sha('untrusted projected facts')
        current[:verification_id] = sha(Legion::JSON.dump(current.except(:verification_id)))
        location = File.join(@root, "verification-record-#{current[:verification_id]}.json")
        File.open(location, 'wx', 0o400) { |file| file.write(Legion::JSON.dump(current)) }
        expect(described_class.new.verified(verification_id: current[:verification_id])).to be_nil
      end
      expect(File.binread(archive)).to eq(original_bytes)
      expect(described_class.new.verified(verification_id: rejected[:verification_id])).to be_nil
      expect(@calls.size).to eq(3)
    end
  end

  context 'with approved original engineering method context' do
    let(:review_recommendation) { 'approve' }

    def baseline_request
      request = super
      request.merge(task_context: { path: path, source_sha256: sha(source), selector: policy[:scope][:statements].first,
                                    span: { first_line: 3, last_line: 6 }, excerpt_sha256: sha(source.lines[2..5].join.chomp) })
    end

    it 'binds final context and preview to the original grant through native verification and cold consumption' do
      parent, child = generated_child
      preview = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.advance(parent: parent, inspect_only: true)
      proposal = Legion::JSON.load(File.read(File.join(@root, child.fetch(:artifact))))
      metadata = proposal.dig(:binding, :task_context)
      expect(metadata.except(:projection_sha256)).to eq(@request[:task_context])
      expect(preview[:task_context]).to eq(metadata)
      expect(proposal.dig(:binding, :input_mechanism, :task_context)).to eq(metadata)
      projection = Legion::JSON.load(repair_request.fetch(:message)).dig(:evidence, :task_context)
      expect(projection[:excerpt]).to eq(source.lines[2..5].join.chomp)
      expect(sha(Legion::JSON.dump(projection))).to eq(metadata[:projection_sha256])
      expect(Legion::JSON.dump(@calls)).not_to include(sentinel, 'unseen_policy', 'SEALED_SUITE_SENTINEL')
      result = verify_child(parent, child)
      expect(result).to include(qualified: true, approved: true)
      current = Legion::JSON.load(File.read(File.join(@root, result.fetch(:artifact))))
      expect(current[:task_context_custody]).to include(passed: true)
      expect(described_class.new.verified(verification_id: result[:verification_id])).not_to be_nil
      original_receipt = File.binread(File.join(@root, result[:artifact]))
      expect(cold_read(verification_id: result[:verification_id])).to eq(
        codegen_loaded_before: false, codegen_loaded_after: true, verification_id: result[:verification_id]
      )
      expect(File.binread(File.join(@root, result[:artifact]))).to eq(original_receipt)
      current[:binding][:task_context][:projection_sha256] = sha('claimant supplied context')
      current[:verification_id] = sha(Legion::JSON.dump(current.except(:verification_id)))
      location = File.join(@root, "verification-record-#{current[:verification_id]}.json")
      File.open(location, 'wx', 0o400) { |file| file.write(Legion::JSON.dump(current)) }
      expect(described_class.new.verified(verification_id: current[:verification_id])).to be_nil
      expect(@calls.size).to eq(2)
    end
  end

  context 'when Exec also exposes unrelated remote and MCP operations' do
    let(:review_recommendation) { 'approve' }

    before do
      stub_const('Legion::Extensions::Exec', Module.new do
        def self.remote_invocable? = true
        def self.mcp_tools? = true
      end)
    end

    it 'runs the granted operation with actual spec services and refuses another request under the same exposure' do
      services = []
      allow(Legion::Extensions::Eval::Client).to receive(:new).and_wrap_original do |constructor, **options|
        expect(options[:spec_runner]).to be_a(Legion::Extensions::Eval::Helpers::SpecRunner)
        expect(options).not_to have_key(:trusted_specs)
        services << options[:spec_runner]
        constructor.call(**options)
      end
      parent, child = generated_child
      result = verify_child(parent, child)
      expect(result).to include(qualified: true, approved: true)
      expect(described_class.new.verified(verification_id: result[:verification_id])).not_to be_nil
      expect(services.map(&:object_id).uniq.size).to eq(services.size)
      expect(Legion::Extensions::Exec.remote_invocable?).to be(true)
      expect(Legion::Extensions::Exec.mcp_tools?).to be(true)
      refused = described_class.new.verify(request: @request.merge(run_id: 'not-operator-approved'), canary: nil)
      expect(refused).to include(success: false, reason: :unapproved_verification_request)
      expect(@calls.size).to eq(2)
    end
  end

  def alter_policy(binding, field)
    case field
    when :request then binding[:request][:run_id] = 'different-parent-request'
    when :limits then binding[:limits][:output_tokens] = 1024
    when :repair then binding[:repair][:temperature] = 1.0
    when :policy then binding[:policy][:validation][:llm_review] = false
    end
  end
end
