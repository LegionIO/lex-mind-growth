# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/legacy_fixture_comparison_v1'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::Canary do
  let(:client) { Legion::Extensions::MindGrowth::Client.new }
  let(:editor) { double('local Codegen editor') }
  let(:path) { 'example_spec.rb' }
  let(:source) { "expect(2 + 2).to eq(5)\n" }
  let(:revised) { "expect(2 + 2).to eq(4)\n" }
  let(:edits) { [{ path: path, before: 'eq(5)', after: 'eq(4)' }] }
  let(:response) { { valid: true, data: { edits: edits }, metadata: { stop: { reason: :end_turn } } } }
  let(:manifest) { [{ path: path, sha256: Digest::SHA256.hexdigest(source) }] }
  let(:scope) do
    { repository: 'example/project', source: 'operator', base_revision: 'b' * 40,
      objective: 'Correct the failed expectation.', files: manifest }
  end
  let(:growth) do
    { autonomous_build: true, base_path: @root, canary: scope,
      canary_limits: { max_files: 6, max_edits: 16, input_bytes: 131_072, output_bytes: 65_536,
                       output_tokens: 65_536, max_revisions: 1, max_recovery_attempts: 1 } }
  end

  around do |example|
    Dir.mktmpdir('growth-canary', Etc.systmpdir) do |dir|
      @root = File.realpath(dir)
      Dir.mkdir(File.join(@root, 'source'))
      @source = File.join(@root, 'source', path)
      File.write(@source, source)
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end
  end

  before do
    stub_const('Legion::Extensions::Codegen::Client', Class.new)
    allow(Legion::Extensions::Codegen::Client).to receive(:new).and_return(editor)
    allow(editor).to receive(:apply_proposal).with(sources: { path => source }, edits: edits).and_return(success: true, sources: { path => revised })
    allow(Legion::LLM).to receive_messages(started?: true, chat: response)
  end

  it 'uses the normal route, writes one inert proposal, and leaves the original untouched' do
    report = client.run_growth_cycle(canary: {}, base_path: 'other', force: true, reference: { path => 'independent reference' })
    expect(report).to include(success: true, canary: include(generated: true, activated: false, verified: false, status: :proposed))
    candidate = report.fetch(:canary)
    metadata = Legion::JSON.load(File.read(File.join(@root, candidate.fetch(:artifact))))
    expect(metadata).to include(edits: edits, candidate_id: candidate[:candidate_id])
    expect(Dir.glob('**/*.rb', base: @root)).to eq(["source/#{path}"])
    expect(File.read(@source)).to eq(source)
    expect(report.inspect).not_to include('eq(4)')
    expect(described_class.new.run).to include(candidate_id: candidate[:candidate_id], generated: false)
    expect(client.run_growth_cycle).to include(status: 'task.skipped', canary: include(generated: false))
    expect(client.growth_status[:canary]).to include(generated: false, verified: false)
    expect(Legion::LLM).to have_received(:chat).once do |**options|
      expect(options).to include(thinking: { enabled: false })
      expect(options).not_to have_key(:tools)
      expect(options).not_to have_key(:tool_choice)
      expect(options).not_to have_key(:max_tokens)
      expect(options.keys & %i[model provider]).to be_empty
      expect(options.dig(:schema, :schema, :properties, :edits, :maxItems)).to eq(16)
      expect(options.dig(:schema, :schema, :properties, :edits, :items, :properties, :path, :enum)).to eq([path])
      expect(options.fetch(:message)).not_to include('independent reference')
      expect(options.fetch(:message)).to include(scope[:objective])
    end
  end

  it 'invokes an independent local comparison only after the candidate has been saved' do
    evaluator = double('local static comparator')
    hide_const('Legion::Extensions::Eval::Client') if defined?(Legion::Extensions::Eval::Client)
    allow(Legion::Extensions::MindGrowth::Helpers::LegacyFixtureComparisonV1).to receive(:new).and_return(evaluator)
    expect(client.compare_candidate(reference: {})).to include(success: false, reason: :not_started)
    expect(Legion::LLM).not_to have_received(:chat)
    client.run_growth_cycle
    reference = { path => "expect(4).to eq(4)\n" }
    expect(evaluator).to receive(:compare).with(before: { path => source }, candidate: { path => revised }, reference: reference)
                                          .and_return(success: true, verified: true)
    measured = client.compare_candidate(reference: reference)
    expect(measured).to include(assessment: { success: true, verified: true }, activated: false, verified: false)
    expect(Legion::LLM).to have_received(:chat).once
  end

  it 'keeps unattended inventory, swarm and quorum builds out of an approved canary' do
    expect(Legion::Extensions::MindGrowth::Runners::Builder).not_to receive(:build_extension)
    result = Legion::Extensions::MindGrowth::Runners::Orchestrator.build_autonomous_proposals(proposal_ids: ['elsewhere'], force: true)
    expect(result).to include(success: false, error: :canary_only, builds: [])
    expect(Legion::LLM).not_to have_received(:chat)
  end

  it 'keeps a recorded native project job out of legacy construction even when business keywords are omitted' do
    # Host verification and Catalog are boundary doubles here, not business
    # evidence; the assertion is that this branch cannot start another effect.
    binding = { scope_kind: 'project', scope_ref: 'guarded-scope', root_function_id: 71, chain_id: 1,
                chain_name: 'developer.construct.v1', tenant_id: 'guarded-tenant', graph_revision: 'a' * 64,
                invocation_ref: 81, invocation_digest: 'b' * 64, request_revision: 1, request_digest: 'b' * 64 }
    context = { task_id: 91, function_id: 92, tenant_id: 'guarded-tenant', chain_id: 1, entry_binding: binding }
    context_reader = Module.new
    context_reader.define_singleton_method(:current_task_context) { context }
    host_status = Module.new
    host_status.define_singleton_method(:verified_entry_binding) { |task_context:| task_context[:entry_binding] }
    registry = Module.new
    snapshot = { operations: [{ function_id: 71, availability: { registered: true }, native_destination: { verified: true },
                               entry_binding: { origin_resolver: { owner: 'Legion::Extensions::Developer::Helpers::ProjectRequest' } } }] }
    registry.define_singleton_method(:operation_snapshot) { |**| snapshot }
    stub_const('Legion::Context', context_reader)
    stub_const('Legion::Runner', Module.new)
    stub_const('Legion::Runner::Status', host_status)
    stub_const('Legion::Extensions::Catalog', Module.new)
    stub_const('Legion::Extensions::Catalog::Registry', registry)

    expect(described_class.new.run(managed: false)).to include(success: false, reason: :shared_construction_required)
    snapshot[:operations] = []
    expect(described_class.new.run).to include(success: false, reason: :project_origin_unavailable)
    expect(Legion::LLM).not_to have_received(:chat)
    expect(File.read(@source)).to eq(source)
  end

  it 'leaves the admission available when the host is draining' do
    Legion::Settings.with_overlay(client: { shutting_down: true }) do
      expect(client.run_growth_cycle).to include(status: 'task.skipped', error: :shutting_down)
    end
    expect(Dir.glob('attempt-*.json', base: @root)).to be_empty
    expect(Legion::LLM).not_to have_received(:chat)
    expect(client.run_growth_cycle).to include(success: true)
  end

  it 'abstains after a revoked approval, a changed source or an older Codegen install' do
    growth[:autonomous_build] = false
    expect(client.run_growth_cycle).to include(error: :autonomous_build_disabled)
    growth[:autonomous_build] = true
    File.write(@source, "new input\n")
    expect(client.run_growth_cycle).to include(error: :invalid_snapshot)
    File.write(@source, source)
    allow(Legion::Extensions::Codegen::Client).to receive(:new).and_return(Object.new)
    expect(client.run_growth_cycle).to include(error: :codegen_unavailable)
    expect(Legion::LLM).not_to have_received(:chat)
  end

  it 'rejects duplicate input files, traversal, unapproved revisions, and symlinks before inference' do
    allowed = manifest.first
    [[], [allowed, allowed], [allowed.merge(path: '../other.rb')], [allowed.merge(sha256: nil)]].each do |bad|
      scope[:files] = bad
      expect(client.run_growth_cycle(force: true)).to include(error: :invalid_scope)
    end
    File.symlink(@source, File.join(@root, 'source', 'link.rb'))
    scope[:files] = [allowed.merge(path: 'link.rb')]
    expect(client.run_growth_cycle).to include(error: :invalid_snapshot)
    expect(Legion::LLM).not_to have_received(:chat)
  end

  it 'withholds the proposal if its source changes during the request' do
    allow(Legion::LLM).to receive(:chat) do
      File.write(@source, "operator changed this file\n")
      response
    end
    expect(client.run_growth_cycle).to include(error: :stale_scope)
    expect(Dir.glob('candidate-*.json', base: @root)).to be_empty
  end

  it 'rejects unrelated model edits without repeated generation' do
    allow(editor).to receive(:apply_proposal).and_return(success: false, reason: :outside_scope)
    expect(client.run_growth_cycle).to include(error: :outside_scope)
    expect(client.run_growth_cycle).to include(error: :already_attempted)
    expect(Legion::LLM).to have_received(:chat).once
    expect(Dir.glob('candidate-*.json', base: @root)).to be_empty
  end

  it 'rejects oversized inputs and replies before retaining any candidate' do
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { input_bytes: source.bytesize } } }) do
      expect(client.run_growth_cycle).to include(error: :input_too_large)
    end
    expect(Legion::LLM).not_to have_received(:chat)
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { output_bytes: 12 } } }) do
      expect(client.run_growth_cycle).to include(error: :output_too_large)
    end
    expect(editor).not_to have_received(:apply_proposal)
  end

  it 'requires an exact Synapse delivery and drops a result if a recovery arrived while preparing it' do
    scope.merge!(source: 'synapse', relationship_id: 8, task_ids: [7, 11])
    monitor = Legion::Extensions::MindGrowth::Runners::Monitor
    row = { relationship_id: 8, task_ids: [7, 11], runner_class: 'Example', function: 'build', failures: 2 }
    allow(monitor).to receive(:review_workflow).and_return({ checks: [row.merge(relationship_id: 9)] }, { checks: [row] }, { checks: [] })
    expect(client.run_growth_cycle(relationship_id: 9)).to include(error: :no_matching_evidence)
    expect(client.run_growth_cycle).to include(error: :stale_scope)
    expect(Legion::LLM).to have_received(:chat).once
    expect(Dir.glob('candidate-*.json', base: @root)).to be_empty
  end

  it 'requires a screened source on the current GitHub read without changing the identity of a prior admission' do
    scope.merge!(source: 'github', evidence_id: 'exact')
    row = { repository: scope[:repository], number: 12, kind: 'open_issue', evidence_id: 'exact', source_id: 'issue-12',
            task_id: 4, verified: false, score: nil, origin_status: 'screened' }
    reader = double('technical findings')
    stub_const('Legion::Extensions::Eval::Client', Class.new)
    allow(Legion::Extensions::Eval::Client).to receive(:new).and_return(reader)
    allow(reader).to receive(:technical_findings).and_return(success: true, findings: [row.except(:origin_status)])
    expect(client.run_growth_cycle).to include(error: :no_matching_evidence)
    expect(Legion::LLM).not_to have_received(:chat)
    allow(reader).to receive(:technical_findings).and_return(success: true, findings: [row])
    result = client.run_growth_cycle.fetch(:canary)
    expect(result[:generated]).to be(true)
    allow(reader).to receive(:technical_findings).and_return(success: true, findings: [row.merge(origin_status: 'unverified')])
    expect(client.run_growth_cycle).to include(error: :no_matching_evidence)
    allow(reader).to receive(:technical_findings).and_return(success: true, findings: [row])
    expect(client.run_growth_cycle[:canary]).to include(candidate_id: result[:candidate_id], generated: false)
    expect(Legion::LLM).to have_received(:chat).once
  end

  it 'limits a repository canary to its configured receipt and excludes caller-supplied text' do
    scope.merge!(source: 'github', evidence_id: 'exact')
    row = { repository: scope[:repository], evidence_id: 'exact', number: 12, kind: 'open_issue', title: 'untrusted label' }
    allow(Legion::Extensions::MindGrowth::Runners::Monitor).to receive(:review_changes).and_return(
      { checks: [row.merge(repository: 'other/source')] }, { checks: [row] }
    )
    expect(client.run_growth_cycle).to include(error: :no_matching_evidence)
    expect(client.run_growth_cycle).to include(success: true)
    expect(Legion::LLM).to have_received(:chat).once do |**options|
      expect(options.fetch(:message)).to include('exact')
      expect(options.fetch(:message)).not_to include('untrusted label')
    end
  end

  [true, false].each do |recurring|
    it "restores the admitted GitHub evidence when recurrence changes from #{recurring}" do
      scope.merge!(source: 'github', evidence_id: 'verified')
      row = { kind: 'merged_pull_request', repository: scope[:repository], head_sha: scope[:base_revision], evidence_id: 'verified' }
      advisory = { checks: [{ workflow_id: 'ci', check_name: 'untrusted check name', conclusion: 'FAILURE' }],
                   case_ids: %w[a b], evidence_ids: %w[verified earlier], task_ids: [3, 1], head_shas: [scope[:base_revision], 'c' * 40] }
      prior = recurring ? row.merge(recurring_checks: advisory) : row
      current = recurring ? row : row.merge(recurring_checks: advisory)
      monitor = Legion::Extensions::MindGrowth::Runners::Monitor
      allow(monitor).to receive(:review_changes).and_return(checks: [prior])
      first = client.run_growth_cycle.fetch(:canary)
      allow(monitor).to receive(:review_changes).and_return(checks: [current])
      restored = client.run_growth_cycle.fetch(:canary)
      expect(restored).to include(generated: false, candidate_id: first[:candidate_id])
      expect(restored.dig(:decision, :recurring_checks)).to eq(prior[:recurring_checks])
      expect(Legion::LLM).to have_received(:chat).once do |system:, message:, **|
        expect(system).not_to include('untrusted check name')
        data = Legion::JSON.load(message)
        expect(data.dig(:evidence, :recurring_checks)).to eq(prior[:recurring_checks])
      end

      file = File.join(@root, first.fetch(:artifact))
      saved = Legion::JSON.load(File.read(file))
      if recurring
        saved.delete(:decision)
      else
        saved[:decision] = { recurring_checks: advisory }
      end
      File.write(file, Legion::JSON.dump(saved))
      expect(client.run_growth_cycle).to include(error: :stale_decision)
    end
  end

  it 'only sends the failed revision and checks for an independently linked historical case' do
    scope.merge!(source: 'github', evidence_id: 'pr-withheld-sha')
    key = scope[:evidence_id]
    link = { repository: scope[:repository], eligible_reference: true, change_evidence_id: key }
    episode = { failed_revisions: [scope[:base_revision]], check_name: 'unit', recovered_revision: 'withheld-repair' }
    sample = { repository: scope[:repository], evidence_id: key, head_sha: 'withheld-head', episodes: [episode] }
    report = { references: [link], historical_checks: [sample], checks: [] }
    allow(Legion::Extensions::MindGrowth::Runners::Monitor).to receive(:review_changes).and_return(
      report.merge(references: []), report.merge(historical_checks: []), report
    )
    2.times { expect(client.run_growth_cycle).to include(error: :no_matching_evidence) }
    expect(client.run_growth_cycle).to include(success: true)
    expect(Legion::LLM).to have_received(:chat).once do |**options|
      expect(options.fetch(:message)).to include('unit', scope[:base_revision])
      expect(options.fetch(:message)).not_to include('withheld')
    end
  end

  context 'with a single authorized revision' do
    let(:reference) { { path => "sealed independent control\n" } }
    let(:evaluator) { double('independent static comparison') }
    let(:second) { "expect(2 + 2).to eq(2 * 2)\n" }
    let(:repair_edits) { [{ path: path, before: 'eq(5)', after: 'eq(2 * 2)' }] }
    let(:repair) { response.merge(data: { edits: repair_edits }) }

    around do |example|
      Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { max_revisions: 1, max_recovery_attempts: 0 } } }) { example.run }
    end

    before do
      hide_const('Legion::Extensions::Eval::Client') if defined?(Legion::Extensions::Eval::Client)
      allow(Legion::Extensions::MindGrowth::Helpers::LegacyFixtureComparisonV1).to receive(:new).and_return(evaluator)
      allow(editor).to receive(:apply_proposal).with(sources: { path => source }, edits: repair_edits)
                                               .and_return(success: true, sources: { path => second })
      allow(Legion::LLM).to receive(:chat).and_return(response, repair)
    end

    def measured(text:, failed:)
      checks = %i[scope syntax examples_preserved inert_actors isolated_settings].to_h { |name| [name, !failed.include?(name)] }
      { status: failed.empty? ? :passed : :failed, passed: failed.empty?, checks: checks, source_digests: { path => Digest::SHA256.hexdigest(text) } }
    end

    def compare(text:, failed:, **attributes)
      measurement = measured(text: text, failed: failed)
      report = {
        before: measured(text: source, failed: [:inert_actors]), candidate: measurement,
        reference: measured(text: reference.fetch(path), failed: []),
        verified: true, executed: false, method: 'static_fixture_checks',
        status: measurement[:status], success: measurement[:passed]
      }
      allow(evaluator).to receive(:compare).and_return(report.merge(attributes))
      client.compare_candidate(reference: reference)
    end

    it 'reads a legacy proposal and assessment without requiring or creating an admission' do
      id = Digest::SHA256.hexdigest(Legion::JSON.dump(scope.values_at(:repository, :base_revision, :objective, :files) + [{ source: 'operator' }]))
      candidate = Digest::SHA256.hexdigest(Legion::JSON.dump([id, { path => revised }]))
      record = { case_id: id, candidate_id: candidate, edits: edits, status: 'proposed', activated: false, verified: false }
      assessment = { case_id: id, candidate_id: candidate, method: 'static_fixture_checks', assessment_status: 'failed',
                     executed: false, failed_checks: %w[isolated_settings] }
      file = File.join(@root, "candidate-#{id}.json")
      File.write(file, Legion::JSON.dump(record))
      File.write(File.join(@root, "assessment-#{candidate}.json"), Legion::JSON.dump(assessment))
      expected = { candidate_id: candidate, generated: false, assessment_status: :failed, revision_status: :ready }
      expect(client.growth_status[:canary]).to include(expected)
      expect(client.run_growth_cycle[:canary]).to include(expected)
      expect(Dir.glob('*attempt*.json', base: @root)).to be_empty
      File.write(file, Legion::JSON.dump(record.merge(decision: {})))
      expect(client.growth_status.dig(:canary, :reason)).to eq(:stale_decision)
      expect(Legion::LLM).not_to have_received(:chat)
    end

    it 'persists the same two candidate IDs and the measured improvement without exposing the reference' do
      first = client.run_growth_cycle.fetch(:canary)
      original = File.read(File.join(@root, first[:artifact]))
      rejection = compare(text: revised, failed: %i[inert_actors isolated_settings])
      expect(rejection).to include(success: false, assessment_status: :failed)
      expect(client.growth_status[:canary]).to include(revision_status: :ready)
      expect(Legion::LLM).to have_received(:chat).once

      next_proposal = described_class.new.run
      expect(next_proposal).to include(original_candidate_id: first[:candidate_id], generated: true, verified: false, activated: false)
      expect(next_proposal[:candidate_id]).not_to eq(first[:candidate_id])
      expect(File.read(File.join(@root, first[:artifact]))).to eq(original)
      expect(Legion::LLM).to have_received(:chat).twice do |**opts|
        expect(opts.fetch(:message)).not_to include('sealed independent control', Digest::SHA256.hexdigest(reference.fetch(path)))
        input = Legion::JSON.load(opts.fetch(:message))
        next unless input[:previous]

        expect(input[:previous]).to eq(edits: edits, failed_checks: %w[inert_actors isolated_settings])
      end

      success = compare(text: second, failed: [])
      expect(success).to include(success: true, effect: :resolved, resolved_checks: %i[inert_actors isolated_settings], verified: false)
      expect(described_class.new.run).to include(effect: :resolved, candidate_id: next_proposal[:candidate_id], generated: false)
      Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { max_revisions: 0 } } }) do
        expect(described_class.new.run).to include(effect: :resolved, candidate_id: next_proposal[:candidate_id], generated: false)
      end
      expect(client.review_changes).not_to have_key(:canary_question)
      expect(Legion::LLM).to have_received(:chat).twice
    end

    it 'withholds revisions after unassessed controls, unexpected execution, or a mismatched candidate digest' do
      client.run_growth_cycle
      expect(compare(text: revised, failed: [:syntax], verified: false)).to include(assessment_status: :unassessed)
      expect(compare(text: revised, failed: [:syntax], executed: true)).to include(assessment_status: :unassessed)
      expect(compare(text: 'different source', failed: [:syntax])).to include(assessment_status: :unassessed)
      expect(described_class.new.run).to include(assessment_status: :unassessed, assessment_reason: :invalid_measurement, generated: false)
      expect(Legion::LLM).to have_received(:chat).once
    end

    it 'keeps a failed revision visible without a third generation' do
      client.run_growth_cycle
      compare(text: revised, failed: %i[inert_actors isolated_settings])
      client.run_growth_cycle
      grade = compare(text: second, failed: %i[isolated_settings examples_preserved])
      expect(grade).to include(effect: :mixed, resolved_checks: [:inert_actors], regressed_checks: [:examples_preserved],
                               unresolved_checks: [:isolated_settings])
      expect(described_class.new.run).to include(effect: :mixed, generated: false, assessment_status: :failed)
      question = client.review_changes.fetch(:canary_question)
      expect(question).to include(candidate_id: grade[:candidate_id], question: a_string_including('populated defaults'))
      expect(client.growth_status.dig(:canary, :technical_question)).to eq(question)
      expect(Legion::Extensions::MindGrowth::Runners::Monitor.review_changes).not_to have_key(:canary_question)
      expect(client.run_growth_cycle.inspect).not_to include(question[:question])
      expect(client.dream_agenda_items.inspect).not_to include(grade[:candidate_id])
      expect(Legion::LLM).to have_received(:chat).twice
    end

    it 'does not count an identical proposal as a revision' do
      allow(Legion::LLM).to receive(:chat).and_return(response)
      client.run_growth_cycle
      compare(text: revised, failed: [:isolated_settings])
      expect(client.run_growth_cycle).to include(success: false, error: :unchanged_candidate)
      expect(client.growth_status[:canary]).to include(attempt_reason: 'unchanged_candidate', effect: :unassessed)
      expect(described_class.new.run).to include(reason: :already_attempted)
      expect(Legion::LLM).to have_received(:chat).twice
    end

    it 'allows one explicit recovery of an empty revision and leaves both prior admissions immutable' do
      empty = { valid: false, raw: '', metadata: { stop: { reason: :end_turn }, tokens: { input: 100, output: 0 } } }
      allow(Legion::LLM).to receive(:chat).and_return(response, empty, repair)
      first = client.run_growth_cycle.fetch(:canary)
      compare(text: revised, failed: [:isolated_settings])
      expect(client.run_growth_cycle).to include(error: :empty_response)
      expect(described_class.new.run).to include(reason: :already_attempted)
      expect(Legion::LLM).to have_received(:chat).twice
      previous = Dir.glob(File.join(@root, '*.json')).to_h { |file| [file, File.read(file)] }

      Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { max_recovery_attempts: 1 } } }) do
        expect(client.growth_status[:canary]).to include(revision_status: :recovery_ready)
        recovered = described_class.new.run
        expect(recovered).to include(original_candidate_id: first[:candidate_id], generated: true, recovery: true,
                                     effect: :unassessed, verified: false, activated: false)
        expect(described_class.new.run).to include(recovery: true, candidate_id: recovered[:candidate_id], generated: false)
        previous.each { |file, bytes| expect(File.read(file)).to eq(bytes) }
      end
      expect(Legion::LLM).to have_received(:chat).exactly(3).times
    end

    it 'rejects complete-looking JSON from a truncated run and cannot retry a failed recovery' do
      cut = repair.merge(metadata: { stop: { reason: :max_tokens }, tokens: { input: 100, output: 8192 } })
      allow(Legion::LLM).to receive(:chat).and_return(response, cut)
      client.run_growth_cycle
      compare(text: revised, failed: [:isolated_settings])
      expect(client.run_growth_cycle).to include(error: :truncated)
      Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { max_recovery_attempts: 1 } } }) do
        expect(client.run_growth_cycle).to include(error: :truncated)
        expect(client.run_growth_cycle).to include(error: :already_attempted)
      end
      expect(Legion::LLM).to have_received(:chat).exactly(3).times
      expect(Dir.glob('revision-*.json', base: @root).grep(/\Arevision-[0-9a-f]{64}\.json\z/)).to be_empty
    end

    context 'with a scoped diagnostic and independent operator measurements' do
      let(:readings) { [{ observed_count: 0 }, { observed_count: 1 }] }
      let(:operator) { Legion::Extensions::MindGrowth::Client.new(fixture_measurements: readings) }
      let(:context_text) { "def caller_behavior = :ambient\n" }
      let(:observation) do
        { source: 'trusted_host_control', measured: true, criterion: 'isolated_settings', control: 'isolated_default',
          observed_input: { configured_directory: nil, definitions: 1 }, baseline_count: 0, observed_count: 1, expected_count: 0,
          evidence_id: 'verified:1', note: 'unapproved explanation' }
      end
      let(:intervention) { [{ path: path, before: 'eq(2 * 2)', after: 'eq(1 + 3)' }] }
      let(:third) { "expect(2 + 2).to eq(1 + 3)\n" }

      before do
        @first = client.run_growth_cycle.fetch(:canary)
        compare(text: revised, failed: [:isolated_settings])
        @revision = client.run_growth_cycle.fetch(:canary)
        compare(text: second, failed: [:isolated_settings], counterexample: observation)
        Dir.mkdir(File.join(@root, 'context'))
        File.write(File.join(@root, 'context', 'caller.rb'), context_text)
        scope[:diagnostic] = {
          candidate_id: @revision.fetch(:candidate_id), editable: [path],
          context: [{ path: 'caller.rb', sha256: Digest::SHA256.hexdigest(context_text) }]
        }
        allow(editor).to receive(:apply_proposal).with(sources: { path => second }, edits: intervention)
                                                 .and_return(success: true, sources: { path => third })
        allow(Legion::LLM).to receive(:chat).and_return(response.merge(data: { edits: intervention }))
      end

      it 'keeps the caller read-only and measures one intervention without retaining evaluation text' do
        old = Dir.glob(File.join(@root, '*.json')).to_h { |name| [name, File.read(name)] }
        expect(client.compare_candidate(reference: reference, fixture_measurements: readings)).to include(diagnostic_status: :awaiting_measurement)
        expect(client.run_growth_cycle).to include(status: 'task.skipped')
        ready = operator.compare_candidate(reference: reference)
        expect(ready).to include(success: false, diagnostic_status: :ready)
        expect(Legion::Extensions::MindGrowth::Helpers::LegacyFixtureComparisonV1).to have_received(:new).with(measurements: readings).once
        expect(operator.compare_candidate(reference: reference)[:counterexample_id]).to eq(ready[:counterexample_id])
        expect(Legion::LLM).to have_received(:chat).twice
        result = client.run_growth_cycle.fetch(:canary)
        expect(result).to include(generated: true, activated: false, verified: false, files: [path],
                                  original_candidate_id: @first[:candidate_id], revision_candidate_id: @revision[:candidate_id])
        expect(Legion::LLM).to have_received(:chat).exactly(3).times do |**opts|
          prompt = opts[:message]
          data = Legion::JSON.load(prompt)
          next unless data[:counterexample]

          expect(data[:files]).to eq(path.to_sym => second)
          expect(data[:caller_context]).to eq('caller.rb': context_text)
          expect(data[:counterexample]).to eq(observation.except(:evidence_id, :source, :measured, :note))
          expect(opts.dig(:schema, :schema, :properties, :edits, :items, :properties, :path, :enum)).to eq([path])
          expect(prompt).not_to include('unapproved explanation', 'sealed independent control')
        end
        old.each { |name, bytes| expect(File.read(name)).to eq(bytes) }
        expect(compare(text: third, failed: [])).to include(effect: :resolved, success: true, activated: false)
        expect(client.run_growth_cycle).to include(status: 'task.skipped')
        expect(client.review_changes).not_to have_key(:canary_question)
        expect(Legion::LLM).to have_received(:chat).exactly(3).times
      end

      it 'rejects an unmatched selector or a drifted context before a new request' do
        operator.compare_candidate(reference: reference)
        scope[:diagnostic][:candidate_id] = @first.fetch(:candidate_id)
        expect(client.run_growth_cycle).to include(error: :invalid_diagnostic)
        scope[:diagnostic][:candidate_id] = @revision.fetch(:candidate_id)
        scope[:diagnostic][:editable] = ['caller.rb']
        expect(client.run_growth_cycle).to include(error: :invalid_diagnostic)
        scope[:diagnostic][:editable] = [path]
        File.write(File.join(@root, 'context', 'caller.rb'), "changed\n")
        expect(client.run_growth_cycle).to include(error: :invalid_context)
        expect(Legion::LLM).to have_received(:chat).twice
      end

      it 'requires the failed criterion and a measured discrepancy' do
        [{ measured: false }, { criterion: 'inert_actors' }, { observed_count: 0 },
         { baseline_count: 4 }, { observed_input: { extra: 'review text' } }].each do |invalid|
          compare(text: second, failed: [:isolated_settings], counterexample: observation.merge(invalid))
          expect(operator.compare_candidate(reference: reference)).to include(diagnostic_status: :awaiting_measurement)
        end
        expect(client.run_growth_cycle).to include(status: 'task.skipped')
        expect(Legion::LLM).to have_received(:chat).twice
      end

      it 'does not publish an intervention when its reviewed predecessor changes during inference' do
        operator.compare_candidate(reference: reference)
        allow(Legion::LLM).to receive(:chat) do
          File.write(File.join(@root, @revision[:artifact]), '{}')
          response.merge(data: { edits: intervention })
        end
        expect(client.run_growth_cycle).to include(error: :stale_scope)
        expect(Dir.glob('intervention-*.json', base: @root)).to contain_exactly(a_string_starting_with('intervention-attempt-'))
      end

      context 'when the measured intervention failed on one duplicate anchor' do
        let(:declaration) { "module Reader\n  class << self\n" }
        let(:first_hook) { "def populated\n  read\nend" }
        let(:last_hook) { "def empty\n  read\nend" }
        let(:second) { "#{first_hook}\n#{last_hook}\n" }
        let(:submitted) { [{ path: path, before: '  read', after: '  unrelated_guess' }] }
        let(:replacement) { "def empty\n  read_isolated\nend" }
        let(:selected) { { path: path, region_id: 'region_2', after: replacement } }
        let(:expanded) { [{ path: path, before: last_hook, after: replacement }] }
        let(:third) { "#{first_hook}\n#{replacement}\n" }
        let(:regions) do
          [{ id: 'region_1', path: path, first_line: 1, last_line: 3, match_line: 2, before: first_hook },
           { id: 'region_2', path: path, first_line: 4, last_line: 6, match_line: 5, before: last_hook }]
        end
        let(:choices) { { success: true, reason: :ambiguous_edit, match_count: 2, regions: regions } }

        before do
          @key = operator.compare_candidate(reference: reference).fetch(:counterexample_id)
          allow(Legion::LLM).to receive(:chat).and_return(response.merge(data: { edits: submitted }))
          allow(editor).to receive(:apply_proposal).with(sources: { path => second }, edits: submitted)
                                                   .and_return(success: false, reason: :ambiguous_edit)
          expect(client.run_growth_cycle).to include(error: :ambiguous_edit)
          expect(client.growth_status[:canary]).to include(attempt_reason: 'ambiguous_edit')
          Dir.mkdir(File.join(@root, 'failures'))
          Dir.mkdir(File.join(@root, 'declarations'))
          @denied = File.join(@root, 'failures', "#{@key}.json")
          @header = File.join(@root, 'declarations', 'caller.rb')
          File.write(@denied, Legion::JSON.dump({ edits: submitted }))
          File.write(@header, declaration)
          scope[:correction] = {
            counterexample_id: @key, failed_edit_sha256: Digest::SHA256.file(@denied).hexdigest,
            declarations: [{ path: 'caller.rb', sha256: Digest::SHA256.hexdigest(declaration) }]
          }
          allow(editor).to receive(:edit_regions).with(sources: { path => second }, edits: submitted, limit: 16).and_return(choices)
          allow(editor).to receive(:apply_proposal).with(sources: { path => second }, edits: expanded)
                                                   .and_return(success: true, sources: { path => third })
          allow(Legion::LLM).to receive(:chat).and_return(response.merge(data: { edits: [selected] }))
        end

        it 'offers every exact alternative and expands only the selected region after one admission' do
          old = Dir.glob(File.join(@root, '**/*.json')).to_h { |name| [name, File.read(name)] }
          ready = client.growth_status[:canary]
          expect(ready).to include(correction_status: :ready, attempt_reason: 'ambiguous_edit')
          expect(Legion::LLM).to have_received(:chat).exactly(3).times

          correction = client.run_growth_cycle.fetch(:canary)
          failure = { reason: 'ambiguous_edit', failed_edit_sha256: scope[:correction][:failed_edit_sha256], match_count: 2, match_lines: [2, 5] }
          lineage = { original_candidate_id: @first[:candidate_id], revision_candidate_id: @revision[:candidate_id], counterexample_id: @key,
                      correction: true, declarations: scope[:correction][:declarations], editor_failure: failure }
          expect(correction).to include(lineage.merge(status: :proposed, generated: true, activated: false, verified: false,
                                                      correction_status: :proposed, region: regions.last.except(:before)))
          expect(Legion::JSON.load(File.read(File.join(@root, "correction-attempt-#{@key}.json")))).to include(lineage)
          saved = Legion::JSON.load(File.read(File.join(@root, "correction-#{@key}.json")))
          expect(saved).to include(lineage.merge(edits: expanded, region: regions.last.except(:before)))
          expect(Legion::LLM).to have_received(:chat).exactly(4).times do |**opts|
            input = opts[:message]
            data = Legion::JSON.load(input)
            next unless data[:regions]

            expect(data).to include(regions: regions, editor_failure: failure.except(:failed_edit_sha256))
            expect(data[:caller_context]).to eq('caller.rb': "#{declaration}\n#{context_text}")
            expect(input).not_to include('unrelated_guess', 'sealed independent control', 'unapproved explanation')
            schema = opts.dig(:schema, :schema, :properties, :edits)
            expect(schema).to include(minItems: 1, maxItems: 1)
            expect(schema.dig(:items, :properties, :region_id, :enum)).to eq(%w[region_1 region_2])
            expect(schema.dig(:items, :required)).to contain_exactly('path', 'region_id', 'after')
          end
          expect(compare(text: third, failed: [])).to include(success: true, effect: :resolved, resolved_checks: [:isolated_settings])
          expect(described_class.new.run).to include(generated: false, effect: :resolved, candidate_id: correction[:candidate_id])
          expect(Legion::LLM).to have_received(:chat).exactly(4).times
          old.each { |name, bytes| expect(File.read(name)).to eq(bytes) }
        end

        it 'requires the original measured case, failed contents and authenticated declaration' do
          current = scope[:correction]
          scope[:correction] = current.merge(counterexample_id: '0' * 64)
          expect(client.run_growth_cycle).to include(error: :invalid_correction)
          scope[:correction] = current.merge(declarations: manifest)
          expect(client.run_growth_cycle).to include(error: :invalid_correction)
          scope[:correction] = current.merge(failed_edit_sha256: 'e' * 64)
          expect(client.run_growth_cycle).to include(error: :invalid_submission)
          scope[:correction] = current
          File.write(@header, 'unapproved caller')
          expect(client.run_growth_cycle).to include(error: :invalid_declaration)
          scope[:diagnostic] = nil
          expect(client.run_growth_cycle).to include(error: :invalid_correction)
          expect(Legion::LLM).to have_received(:chat).exactly(3).times
        end

        it 'rejects an unrelated failure, partial sets of choices, and overlapping regions' do
          choices[:match_count] = 3
          expect(client.run_growth_cycle).to include(error: :invalid_regions)
          choices[:match_count] = 2
          regions.last[:first_line] = 3
          expect(client.run_growth_cycle).to include(error: :invalid_regions)
          prior = File.join(@root, "intervention-attempt-#{@key}-failure.json")
          File.write(prior, File.read(prior).sub('ambiguous_edit', 'other'))
          expect(client.run_growth_cycle).to include(error: :invalid_intervention)
          expect(Legion::LLM).to have_received(:chat).exactly(3).times
        end

        it 'guards the approved bytes across inference and does not retry a stale claim' do
          old = File.binread(@denied)
          allow(Legion::LLM).to receive(:chat) do
            File.write(@denied, '{}')
            response.merge(data: { edits: [selected] })
          end
          expect(client.run_growth_cycle).to include(error: :stale_scope)
          File.binwrite(@denied, old)
          expect(client.run_growth_cycle).to include(error: :already_attempted)
          expect(File).not_to exist(File.join(@root, "correction-#{@key}.json"))
        end

        %i[unknown_region unapproved_path supplied_before multiple].each do |kind|
          it "rejects #{kind} without another attempt on restart" do
            invalid = { unknown_region:  [selected.merge(region_id: 'other')],
                        unapproved_path: [selected.merge(path: 'caller.rb')],
                        supplied_before: [selected.merge(before: first_hook)],
                        multiple:        [selected, selected] }
            allow(Legion::LLM).to receive(:chat).and_return(response.merge(data: { edits: invalid.fetch(kind) }))
            expect(client.run_growth_cycle).to include(error: :invalid_selection)
            expect(described_class.new.run).to include(reason: :already_attempted, correction_status: :held, attempt_reason: 'invalid_selection')
            expect(Legion::LLM).to have_received(:chat).exactly(4).times
            expect(File).not_to exist(File.join(@root, "correction-#{@key}.json"))
          end
        end

        context 'with a selected block that only supplied its opening line' do
          let(:opening) { selected.merge(after: last_hook.lines.first.chomp) }
          let(:region) { regions.last }
          let(:statements) { [{ id: 'statement_1', line: 5, text: 'read' }] }
          let(:decision) { { statement_id: 'statement_1', operation: 'replace', code: 'read_isolated' } }
          let(:statement_reply) { response.merge(data: { edits: [decision] }) }

          before do
            @prior_denial = expanded.first.merge(after: opening[:after])
            allow(editor).to receive(:apply_proposal).with(sources: { path => second }, edits: [@prior_denial])
                                                     .and_return(success: false, reason: :invalid_syntax)
            allow(Legion::LLM).to receive(:chat).and_return(response.merge(data: { edits: [opening] }))
            expect(client.run_growth_cycle).to include(error: :invalid_syntax)
            expect(client.growth_status[:canary]).to include(attempt_reason: 'invalid_syntax', correction_status: :held)
            body = Legion::JSON.dump({ edits: [opening] })
            @selection_sha = Digest::SHA256.hexdigest(body)
            @selection_file = File.join(@root, 'failures', "#{@selection_sha}.json")
            File.write(@selection_file, body)
            scope[:correction][:rejected_sha256] = @selection_sha
            allow(editor).to receive(:statement_regions).with(sources: { path => second }, region: region, limit: 16)
                                                        .and_return(success: true, statements: statements)
            allow(editor).to receive(:edit_statement).with(sources: { path => second }, region: region, **decision)
                                                     .and_return(success: true, edit: expanded.first)
            allow(Legion::LLM).to receive(:chat).and_return(statement_reply)
          end

          it 'keeps the block intact and limits the decision to its direct statements' do
            prior = Dir.glob(File.join(@root, '**/*.json')).to_h { |name| [name, File.read(name)] }
            ready = client.growth_status[:canary]
            prior_question = ready.fetch(:technical_question)
            expect(prior_question[:candidate_id]).to eq(@revision[:candidate_id])
            expect(ready).to include(correction_status: :ready, attempt_reason: 'invalid_syntax', region: region.except(:before))
            expect(Legion::LLM).to have_received(:chat).exactly(4).times

            result = client.run_growth_cycle.fetch(:canary)
            id = Digest::SHA256.hexdigest("statement:#{@key}")
            rejection = { reason: 'invalid_syntax', rejected_sha256: @selection_sha, opening_only: true }
            identity = { decision_id: id, region: region.except(:before), rejection: rejection, counterexample_id: @key }
            statement = { id: 'statement_1', operation: 'replace', line: 5 }
            expect(result).to include(identity.merge(statement: statement, generated: true, activated: false, verified: false))
            expect(Legion::JSON.load(File.read(File.join(@root, "attempt-#{id}.json")))).to include(identity)
            saved = Legion::JSON.load(File.read(File.join(@root, "candidate-#{id}.json")))
            expect(saved).to include(identity.merge(edits: expanded, statement: statement.merge(code: 'read_isolated')))
            expect(Legion::LLM).to have_received(:chat).exactly(5).times do |**opts|
              data = Legion::JSON.load(opts[:message])
              next unless data[:statements]

              expect(data[:region]).to eq(region)
              expect(opts[:system]).to include('populated defaults')
              expect(data).to include(statements: statements, editor_failure: rejection.except(:rejected_sha256))
              expect(data).not_to have_key(:regions)
              expect(data.to_s).not_to include('sealed independent control', 'unrelated_guess')
              fields = opts.dig(:schema, :schema, :properties, :edits, :items, :properties)
              expect(fields.keys).to contain_exactly(:statement_id, :operation, :code)
              expect(fields.dig(:statement_id, :enum)).to eq(['statement_1'])
            end

            expect(client.review_changes[:canary_question]).to eq(prior_question)
            expect(compare(text: third, failed: [], verified: false)).to include(assessment_status: :unassessed)
            expect(client.review_changes[:canary_question]).to eq(prior_question)
            expect(compare(text: third, failed: [])).to include(success: true, effect: :resolved)
            expect(client.review_changes).not_to have_key(:canary_question)
            expect(described_class.new.run).to include(statement: statement, effect: :resolved, generated: false)
            expect(Legion::LLM).to have_received(:chat).exactly(5).times
            prior.each { |name, bytes| expect(File.read(name)).to eq(bytes) }
          end

          it 'requires the exact reviewed selection and the reproducible syntax failure' do
            scope[:correction][:rejected_sha256] = '../elsewhere'
            expect(client.run_growth_cycle).to include(error: :invalid_correction)
            scope[:correction][:rejected_sha256] = @selection_sha
            File.write(@selection_file, '{}')
            expect(client.run_growth_cycle).to include(error: :invalid_submission)
            File.write(@selection_file, Legion::JSON.dump({ edits: [opening] }))
            allow(editor).to receive(:apply_proposal).with(sources: { path => second }, edits: [@prior_denial])
                                                     .and_return(success: false, reason: :unmatched_edit)
            expect(client.run_growth_cycle).to include(error: :invalid_submission)
            expect(Legion::LLM).to have_received(:chat).exactly(4).times
          end

          it 'does not reinterpret a different failed replacement as a missing block body' do
            other = Legion::JSON.dump({ edits: [opening.merge(after: 'unrelated(')] })
            key = Digest::SHA256.hexdigest(other)
            File.write(File.join(@root, 'failures', "#{key}.json"), other)
            scope[:correction][:rejected_sha256] = key
            expect(client.run_growth_cycle).to include(error: :invalid_submission)
            expect(Legion::LLM).to have_received(:chat).exactly(4).times
          end

          it 'cannot extend the statement list beyond the approved block or target another block' do
            statements.first[:line] = 2
            expect(client.run_growth_cycle).to include(error: :invalid_statements)
            statements.first[:line] = 5
            decision[:statement_id] = 'statement_2'
            expect(client.run_growth_cycle).to include(error: :invalid_selection)
            expect(editor).not_to have_received(:edit_statement)
            expect(client.run_growth_cycle).to include(error: :already_attempted)
          end

          it 'leaves a second syntax error held with a fixed budget, even after reformatting the rejected input' do
            allow(editor).to receive(:edit_statement).and_return(success: false, reason: :invalid_syntax)
            expect(client.run_growth_cycle).to include(error: :invalid_syntax)
            changed = "#{File.read(@selection_file)}\n"
            key = Digest::SHA256.hexdigest(changed)
            File.write(File.join(@root, 'failures', "#{key}.json"), changed)
            scope[:correction][:rejected_sha256] = key
            expect(described_class.new.run).to include(reason: :already_attempted, attempt_reason: 'invalid_syntax')
            expect(client.review_changes[:canary_question]).to include(candidate_id: @revision[:candidate_id])
            expect(Legion::Extensions::MindGrowth::Runners::Monitor.review_changes).not_to have_key(:canary_question)
            expect(Legion::LLM).to have_received(:chat).exactly(5).times
          end

          it 'does not accept an editor expansion into another region' do
            allow(editor).to receive(:edit_statement).and_return(success: true, edit: expanded.first.merge(before: first_hook))
            expect(client.run_growth_cycle).to include(error: :outside_scope)
            expect(client.run_growth_cycle).to include(error: :already_attempted)
          end

          it 'revalidates the retained statement against the approved sources when restoring' do
            artifact = client.run_growth_cycle.fetch(:canary).fetch(:artifact)
            file = File.join(@root, artifact)
            saved = Legion::JSON.load(File.read(file))
            saved[:statement][:line] = 2
            File.write(file, Legion::JSON.dump(saved))
            expect(described_class.new.run).to include(reason: :invalid_artifact)
            expect(Legion::LLM).to have_received(:chat).exactly(5).times
          end
        end

        it 'requires the saved region and admission to agree with the restored proposal' do
          client.run_growth_cycle
          filename = File.join(@root, "correction-#{@key}.json")
          original = File.read(filename)
          File.write(filename, original.sub('region_2', 'region_1'))
          expect(client.run_growth_cycle).to include(error: :invalid_artifact)
          File.write(filename, original)
          marker = File.join(@root, "correction-attempt-#{@key}.json")
          File.write(marker, Legion::JSON.dump(Legion::JSON.load(File.read(marker)).except(:started_at)))
          expect(client.run_growth_cycle).to include(error: :invalid_artifact)
          expect(Legion::LLM).to have_received(:chat).exactly(4).times
        end
      end

      it 'does not treat a new observation ID or an empty response as another opportunity' do
        key = operator.compare_candidate(reference: reference)[:counterexample_id]
        compare(text: second, failed: [:isolated_settings], counterexample: observation.merge(evidence_id: 'verified:2'))
        expect(operator.compare_candidate(reference: reference)[:counterexample_id]).to eq(key)
        allow(Legion::LLM).to receive(:chat).and_return(response.merge(raw: '', data: nil))
        expect(client.run_growth_cycle).to include(error: :empty_response)
        expect(client.run_growth_cycle).to include(status: 'task.skipped')
        expect(Legion::LLM).to have_received(:chat).exactly(3).times
      end
    end

    it 'does not permit an expanded budget' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { max_recovery_attempts: 2 } } }) do
        expect { client.run_growth_cycle }.to raise_error(ArgumentError, /max_recovery_attempts/)
      end
      Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { max_revisions: 2 } } }) do
        expect { client.run_growth_cycle }.to raise_error(ArgumentError, /max_revisions/)
      end
      expect(Legion::LLM).not_to have_received(:chat)
    end
  end
end
