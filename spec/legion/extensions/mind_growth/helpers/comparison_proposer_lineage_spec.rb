# frozen_string_literal: true

require 'etc'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/check_comparison_attempt'
require 'legion/extensions/mind_growth/helpers/transfer_input'

RSpec.describe 'comparison proposer ancestry' do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:features) { helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v1') }
  let(:context_path) { features.fetch('context').fetch(:path) }
  let(:feedback_path) { features.fetch('feedback').fetch(:path) }
  let(:scopes) { { context: 'a' * 64, feedback: 'b' * 64 } }
  let(:growth) do
    { enabled: true, autonomous_build: true, base_path: @root,
      canary: { objective: 'Preserve independent feedback and available facts.' },
      local_adoption: { enabled: true, mode: 'verified_scope', worker_id: 'lineage-control',
                        feature_set: 'mind_growth_context_v1', source_scopes: scopes,
                        rollback: { enabled: false, expected_generation_id: nil } } }
  end

  around do |example|
    Dir.mktmpdir('comparison-ancestry-', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      @approvals = {}
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end
  end

  before do
    # Independent approval is the upstream fixture boundary. All selection,
    # archive validation, cold loading, input construction and transfer below
    # use production code. These fixtures claim no earned improvement.
    authority = instance_double(helpers::CandidateVerification)
    allow(authority).to receive(:verified) { |verification_id:| @approvals[verification_id] }
    allow(helpers::CandidateVerification).to receive(:new).and_return(authority)
    @adopter = helpers::LocalAdoption.new
  end

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  def select_control(base:, role:, before:, after:)
    path = features.fetch(role).fetch(:path)
    original = base[:sources].fetch(path)
    expect(original.scan(before).size).to eq(1)
    candidate = original.sub(before, after)
    id = sha(candidate)
    request = { path: path, scope_sha256: scopes.fetch(role.to_sym) }
    request[:selected_baseline] = base[:reference] if base[:reference]
    binding = {
      candidate_id: id, request: request,
      source_digests: { path => sha(original) }, candidate_digests: { path => sha(candidate) },
      source_snapshot: { target_path: path, raw_target_sha256: sha(original), raw_target_bytes: original.bytesize,
                         source_digests: base[:source_digests] }
    }
    binding[:selected_baseline] = base.except(:sources) if base[:reference]
    @approvals[id] = { verification_id: id, approved: true, qualified: true, classification: 'generated',
                       candidate_sources: { path => candidate }, binding: binding }
    selected = @adopter.select(verification_id: id)
    expect(selected).to include(success: true, status: :selected)
    @adopter.snapshot(reference: selected.fetch(:reference), current: true)
  end

  def select_three_generations
    initial = @adopter.baseline_snapshot
    first = select_control(base: initial, role: 'context', before: 'input = feedback_input(context: context)',
                           after: 'input = feedback_input(context: context.merge(available_facts: @evidence[:facts].first(1)))')
    retained = select_control(base: first, role: 'feedback',
                              before: 'data[:retained_checks] = @external_feedback[:retained_checks]',
                              after: 'data[:retained_checks] = @external_feedback[:retained_checks].uniq')
    child = select_control(base: retained, role: 'context',
                           before: 'input = feedback_input(context: context.merge(available_facts: @evidence[:facts].first(1)))',
                           after: 'input = feedback_input(context: context.merge(available_facts: @evidence[:facts]))')
    [initial, first, retained, child]
  end

  def cold_input(reference:, role:, activate: false)
    program = <<~'RUBY'
      require 'legion/extensions/mind_growth/helpers/local_adoption'
      require 'legion/extensions/mind_growth/helpers/successor_outcome'
      payload = Legion::JSON.load(STDIN.read)
      approvals = payload.fetch(:approvals)
      authority = Object.new
      authority.define_singleton_method(:verified) { |verification_id:| approvals[verification_id.to_sym] }
      Legion::Extensions::MindGrowth::Helpers::CandidateVerification.define_singleton_method(:new) { authority }
      Legion::Settings.with_overlay(extensions: { mind_growth: payload.fetch(:growth) }) do
        Thread.current[:mind_growth_comparison_parent] = payload[:reference] if payload[:role] == 'g0'
        require 'legion/extensions/mind_growth/helpers/canary'
        helper = Legion::Extensions::MindGrowth::Helpers::Canary.new
        feedback = { failed_checks: ['repair'], retained_checks: %w[guard guard] }
        variables = {
          scope: { objective: 'Preserve independent feedback and available facts.' },
          location: { path: 'source.rb', line: 3 },
          target_statement: { line: 3, text: 'value.strip' },
          sources: { 'source.rb' => "def call(value)\n  value.strip\nend\n" },
          contract: { requirements: { guard: 'Keep both public obligations.' } },
          evidence: { facts: ['preserve whitespace handling', 'preserve unicode'] }, decision: {},
          parent: { failed_checks: ['repair'] }, feedback: feedback, external_feedback: feedback,
          direct_grade: 'c' * 64, limits: { input_bytes: 4096 }
        }
        variables.each { |key, value| helper.instance_variable_set(:"@#{key}", value) }
        invocation = helper.send(:verified_request_invocation)
        raise 'native request invocation was not observed' unless invocation

        input = invocation.fetch(:input)
        loaded = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded
        activation = nil
        if payload[:activate]
          # The comparison admission is an upstream fixture. Invocation bytes,
          # method traces, cold sources, selected role and ledger are native.
          parent = { kind: 'evaluation', id: 'd' * 64, record_sha256: 'e' * 64 }
          binding = { parent: parent, input_sha256: Digest::SHA256.hexdigest(input), input_mechanism: invocation[:calls],
                      comparison_execution: { parent: parent, producer_pid: Process.pid,
                                              loaded: loaded.slice(:reference, :source_set_sha256) } }
          path = File.join(payload[:growth][:base_path], "invocation-#{loaded[:generation_id]}.json")
          File.write(path, Legion::JSON.dump({ binding: binding }))
          activation = Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome.new(root: payload[:growth][:base_path]).record_activation(
            loaded: loaded.merge(transition_role: 'context'), invocation: path
          )
        end
        puts "NATIVE_PARENT=#{Legion::JSON.dump({ input: Legion::JSON.load(input), loaded: loaded, activation: activation })}"
      end
    RUBY
    payload = { approvals: @approvals, growth: growth, reference: reference, role: role, activate: activate }
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', program, stdin_data: Legion::JSON.dump(payload))
    expect(status.success?).to be(true), "#{stdout}\n#{stderr}"
    line = stdout.lines.find { |entry| entry.start_with?('NATIVE_PARENT=') }
    expect(line).not_to be_nil
    Legion::JSON.load(line.delete_prefix('NATIVE_PARENT='))
  end

  it 'cold-invokes the immediate parent and inherited feedback without rewriting the active selection' do
    _, _, retained, child = select_three_generations
    pointer = File.join(@root, 'local-adoption', 'lineage-control', 'selected.json')
    original = File.binread(pointer)
    parent = { request: { selected_baseline: child[:reference] } }
    expect(helpers::CheckComparisonAttempt.new.proposer_baseline(parent: parent)).to eq(retained)

    before = cold_input(reference: child[:reference], role: 'g0')
    after = cold_input(reference: child[:reference], role: 'g1')
    expect(before[:input][:available_facts]).to eq(['preserve whitespace handling'])
    expect(after[:input][:available_facts]).to eq(['preserve whitespace handling', 'preserve unicode'])
    expect(before[:input][:retained_checks]).to eq(['guard'])
    expect(after[:input][:retained_checks]).to eq(['guard'])
    expect(before[:loaded][:reference]).to eq(retained[:reference])
    expect(after[:loaded][:reference]).to eq(child[:reference])
    expect(before[:loaded][:pid]).not_to eq(after[:loaded][:pid])
    expect(before[:loaded][:pid]).not_to eq(Process.pid)
    expect(before[:loaded][:source_digests].transform_keys(&:to_s)).to eq(retained[:source_digests])
    expect(after[:loaded][:source_digests].transform_keys(&:to_s)).to eq(child[:source_digests])
    expect(File.binread(pointer)).to eq(original)

    corrupted = child[:reference].merge(manifest_sha256: 'f' * 64)
    expect(@adopter.parent_snapshot(reference: corrupted, current: false)).to be_nil
    expect(File.binread(pointer)).to eq(original)
  end

  it 'loads installed source only for an authenticated root transition' do
    initial = @adopter.baseline_snapshot
    first = select_control(base: initial, role: 'context', before: 'input = feedback_input(context: context)',
                           after: 'input = feedback_input(context: context.merge(available_facts: @evidence[:facts]))')
    before = cold_input(reference: first[:reference], role: 'g0')
    expect(before[:loaded]).to include(status: 'baseline', loaded: false, reference: nil)
    expect(before[:input]).not_to have_key(:available_facts)
    expect(before[:input][:retained_checks]).to eq(%w[guard guard])
    expect(@adopter.parent_snapshot(reference: first[:reference], current: true)).to eq(initial)
  end

  it 'activates a later context improvement without treating ancestry as a comparison win' do
    _, _, retained, child = select_three_generations
    retained_id = retained[:reference][:generation_id]
    ledger = Legion::Extensions::MindGrowth::Lineage::Ledger.new(path: File.join(@root, 'lineage.jsonl'))
    ledger.append_record(
      generation_id: retained_id, parent_generation_id: nil, base_snapshot_digest: retained[:source_set_sha256],
      selection_ref: File.join(@root, 'local-adoption', 'lineage-control', "generation-#{retained_id}.json"),
      approval_ref: retained[:authorities][feedback_path][:verification_id], restart_proof_ref: 'upstream-control',
      rollback_target: 'original-source', actor: 'upstream-fixture'
    )
    activated = cold_input(reference: child[:reference], role: 'g1', activate: true)
    expect(activated[:activation]).to include(success: true, status: 'activated', generation_id: child[:reference][:generation_id])
    rows = ledger.read
    expect(rows.last).to include(generation_id: child[:reference][:generation_id], parent_generation_id: retained_id)
    expect(ledger.validate!).to eq(:ok)
    original = File.binread(File.join(@root, 'lineage.jsonl'))

    rolled_back = @adopter.rollback(expected_generation_id: child[:reference][:generation_id])
    expect(rolled_back).to include(success: true, generation_id: retained_id)
    # A caller claiming "context" cannot waive the selected feedback role's win.
    rejected = cold_input(reference: rolled_back[:reference], role: 'g1', activate: true)
    expect(rejected[:loaded][:transition_role]).to eq('feedback')
    expect(rejected[:activation]).to include(success: false, reason: 'comparison_not_promotable')
    expect(File.binread(File.join(@root, 'lineage.jsonl'))).to eq(original)
  end

  it 'passes an inherited verified feedback implementation into the real isolated transfer worker' do
    _, _, _, child = select_three_generations
    parent = { request: { selected_baseline: child[:reference] }, selected_baseline: child.except(:sources) }
    practice = helpers::TransferInput.new(root: @root).send(:selected_practice, target: parent, current: true)
    expect(practice).to include(source: child[:sources][context_path])
    source = "module InputControl\n  def self.call(value)\n    value.strip\n  end\nend\n"
    task = { source: source, path: 'source.rb', method: 'call', objective: 'Preserve the public input.',
             id: 'c' * 64, raw_source_sha256: sha(source), counts: { examples: 3, failures: 1 },
             failed_checks: ['repair'], retained_checks: %w[guard guard] }
    worker = helpers::TransferWorker.new(practice: practice, task: task, input_bytes: 16_384)
    implementation = child[:sources][feedback_path]
    result = worker.invoke(source: implementation, implementation_sha256: sha(implementation))
    sandbox = Legion::Extensions::Exec::Helpers::IsolatedRuby.sandbox_available?
    expect(sandbox).to be(true) if RUBY_PLATFORM.include?('darwin')
    unless sandbox
      expect(result).to be_nil
      next
    end
    expect(result).to be_a(Hash)
    input = Legion::JSON.load(result.fetch(:input))
    expect(input[:retained_checks]).to eq(['guard'])
    expect(input.dig(:counterexample, :failed_checks)).to eq(['repair'])
    expect(worker.valid?(mechanism: result[:mechanism], input_sha256: sha(result[:input]), implementation_sha256: sha(implementation))).to be(true)
  end
end
