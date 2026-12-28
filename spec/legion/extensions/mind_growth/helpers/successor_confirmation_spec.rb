# frozen_string_literal: true

require 'etc'
require 'fileutils'
require 'securerandom'
require 'tmpdir'
require 'spec_helper'
require 'legion/extensions/mind_growth/helpers/successor_confirmation'
require 'legion/extensions/mind_growth/helpers/successor_outcome'

# Original winner, approval and selection are explicit upstream fixtures.
# Confirmation itself uses the real baseline, proposal reader, isolated request
# worker, scoped editor and Eval scorer. Only the model response is deterministic.
RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, 'full native confirmation panel' do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:codec) { Legion::Extensions::Eval::Helpers::ComparisonCodec }
  let(:store_class) { Legion::Extensions::Eval::Helpers::ComparisonStore }
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:selected) { { worker_id: 'selected', generation_id: 'c' * 64, selection_id: 'd' * 64, manifest_sha256: 'e' * 64 } }
  let(:trial_id) { 'confirmation-integration' }
  let(:features) { helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v1') }
  let(:a_path) { features.fetch('context').fetch(:path) }
  let(:b_path) { features.fetch('feedback').fetch(:path) }
  let(:a_source) { File.binread(File.join(helpers::ApprovedSourceSet::PROJECT_ROOT, a_path)) }
  let(:b_source) { File.binread(File.join(helpers::ApprovedSourceSet::PROJECT_ROOT, b_path)) }
  let(:original_statement) { 'input = json_dump(data)' }
  let(:request) do
    { mode: 'baseline', source_layout: 'canonical', path: b_path, run_id: 'feedback',
      trial_id: trial_id, source_root: helpers::ApprovedSourceSet::PROJECT_ROOT, selected_baseline: selected }
  end
  let(:parent_source) do
    <<~RUBY
      module ConfirmationTarget
        def self.call(value:, **)
          value.nil? ? nil : !value.to_s.empty?
        end
      end
    RUBY
  end
  let(:prelude) { "# frozen_string_literal: true\n" }
  let(:original_case_ids) { %w[c07 c19 c31] }
  let(:confirmation_case_ids) { (1..20).map { |i| "p#{i.to_s.rjust(2, '0')}" } }
  let(:scope_hash) do
    line = b_source.lines.index { |text| text.strip == original_statement } + 1
    { path: b_path, source_sha256: sha(b_source), task: 'Preserve bound repair feedback.',
      statements: [{ method: 'feedback_input', line: line, sha256: sha(original_statement) }] }
  end
  let(:limits) { Legion::Settings[:extensions][:mind_growth][:canary_limits].merge(input_bytes: 131_072, output_tokens: 65_536) }
  let(:route) { { provider: 'deterministic', instance: 'local', model: 'unit' } }
  let(:policy) { route.merge(enabled: true, scope: scope_hash, seed: nil, temperature: 0.0, top_p: 1.0) }
  let(:state) do
    sources = { a_path => a_source, b_path => b_source }
    value = { reference: selected, feature_set: 'mind_growth_context_v1', sources: sources,
              source_digests: sources.transform_values { |bytes| sha(bytes) },
              authorities: { a_path => { kind: 'verified', verification_id: 'e' * 64, scope_sha256: 'f' * 64,
                                         provenance: { classification: 'generated' } },
                             b_path => { kind: 'baseline' } } }
    value.merge(source_set_sha256: helpers::ApprovedSourceSet.canonical_digest(value: value.slice(:feature_set, :source_digests, :authorities)))
  end
  let(:loaded) do
    { loaded: true, pid: Process.pid, reference: selected, source_set_sha256: state[:source_set_sha256],
      loaded_sources: features.values.to_h do |feature|
        path = feature[:path]
        [path, feature.slice(:owner, :method).merge(path: File.join(helpers::ApprovedSourceSet::PROJECT_ROOT, path), sha256: state[:source_digests][path])]
      end }
  end
  let(:parent_proof) do
    parent.merge(classification: 'independent_baseline', approved: false, request: request, repair: policy,
                 sources: { b_path => b_source }, limits: limits, scope: { objective: scope_hash[:task] },
                 selected_baseline: helpers::SelectedBaselineCustody.new.metadata(snapshot: state),
                 review_policy: { run_specs: true, llm_review: true }, runner_sha256: sha('upstream-fixture-runner'),
                 counts: { examples: 2, failures: 1, pending: 0 },
                 execution: { stages: { specs: { passed: false, exit_code: 1 } } })
  end
  let(:retention_rule) do
    { schema_version:         1,
      native_path:            { sealed_case_ids: original_case_ids, min_case_lead: 1,
                     prior_positives_preserved: true, cold_invocation_on_win: true, recovery_drill_on_win: true },
      winner_confirmation:    { planned: true, additional_case_ids: confirmation_case_ids,
                             min_case_lead_per_control: 2, protected_losses_allowed: 0, blind_assignment: true },
      assistance_cost_bounds: { max_output_tokens: 65_536, max_revisions: 1 },
      decisions:              { retained_requires: %w[both_stages], decline_reasons: %w[margin_missed], defer_reasons: %w[panel_unavailable_at_freeze] } }
  end
  let(:enrollment) { { trial_id: 'confirmation-integration', package_root: @package_root, package_sha256: @package_sha256 } }

  def sha(text) = Digest::SHA256.hexdigest(text)

  around do |example|
    Dir.mktmpdir('successor-confirmation-panel', Etc.systmpdir) do |dir|
      @root = File.realpath(dir)
      setup_package!
      Legion::Settings.with_overlay(
        codegen:    { self_generate: { validation: { run_specs: true } } },
        extensions: { mind_growth: { base_path: @root, canary_limits: limits,
                                      local_verification: { repair: policy, enrollment: enrollment } } }
      ) { example.run }
    end
  end

  # --- Real executable disposable package ---

  def setup_package!
    @package_root = File.join(@root, 'package')
    FileUtils.mkdir_p(@package_root, mode: 0o700)

    rule_bytes = Legion::JSON.dump(retention_rule)
    File.binwrite(File.join(@package_root, 'retention_rule.json'), rule_bytes)

    (original_case_ids + confirmation_case_ids).each do |cid|
      write_real_case_controls!(case_id: cid)
    end

    # Write manifest (uses relative paths for package portability)
    manifest_case = proc { |case_id|
      dir = "cases/#{case_id}"
      pin = proc { |name| { path: "#{dir}/#{name}", sha256: sha(File.binread(File.join(@package_root, dir, name))) } }
      { case_id: case_id, method: 'call', owner: 'ConfirmationTarget', source_path: 'target.rb',
        source_file: pin.call('source.rb'), scope_file: pin.call('scope.json'),
        spec_file: pin.call('spec.rb'), prelude_file: pin.call('prelude.rb'),
        mapping_file: pin.call('mapping.json'), control_file: pin.call('control.json'),
        sealed_data_file: pin.call('sealed_data.json') }
    }
    manifest = {
      trial_id: trial_id, feature_set: 'mind_growth_context_v1',
      retention: { policy:    'durable_create_once',
                   rule_file: { path: 'retention_rule.json', sha256: sha(rule_bytes) } },
      cases: original_case_ids.map { |cid| manifest_case.call(cid) },
      confirmation_cases: confirmation_case_ids.map { |cid| manifest_case.call(cid) }
    }
    manifest_bytes = Legion::JSON.dump(manifest)
    File.binwrite(File.join(@package_root, 'manifest.json'), manifest_bytes)
    @package_sha256 = sha(manifest_bytes)
  end

  def write_real_case_controls!(case_id:)
    dir = File.join(@package_root, 'cases', case_id)
    FileUtils.mkdir_p(dir, mode: 0o700)

    spec = <<~RUBY
      require_relative '../generated'
      RSpec.describe ConfirmationTarget do
        it('chk1') { expect(described_class.call(value: nil)).to eq(false) }
        it('chk2') { expect(described_class.call(value: 'input-#{case_id}')).to eq(true) }
      end
    RUBY
    mapping_checks = (1..2).map do |index|
      native_id = "./spec/generated_spec.rb[1:#{index}]"
      { check_id: "chk#{index}", native_rspec_id: native_id,
        opaque_example_id: sha(Legion::JSON.dump([sha(spec), native_id])) }
    end
    File.binwrite(File.join(dir, 'source.rb'), parent_source)
    File.binwrite(File.join(dir, 'spec.rb'), spec)
    File.binwrite(File.join(dir, 'prelude.rb'), prelude)
    File.binwrite(File.join(dir, 'scope.json'), Legion::JSON.dump(
                                                  { source: 'operator', base_revision: '0' * 40, objective: 'Classify nil as false',
                                                    repository: 'test/confirmation', source_sha256: sha(parent_source),
                                                    files: [{ path: 'target.rb', sha256: sha(parent_source) }] }
                                                ))
    File.binwrite(File.join(dir, 'mapping.json'), Legion::JSON.dump({ required_checks: mapping_checks }))
    File.binwrite(File.join(dir, 'control.json'), Legion::JSON.dump({ required_examples: mapping_checks.size }))
    File.binwrite(File.join(dir, 'sealed_data.json'), Legion::JSON.dump({ sealed: true, case_id: case_id }))
  end

  # --- Boundary scaffolding: original 3-case comparison evidence (not generated native proof) ---

  def setup_original_evidence!
    store = store_class.new(root: File.join(@root, 'comparison-private'), bytes: 4_194_304)

    @orig_g0_arm = SecureRandom.hex(16)
    @orig_g1_arm = SecureRandom.hex(16)
    @orig_unchanged_arm = SecureRandom.hex(16)
    orig_arms = [@orig_g0_arm, @orig_g1_arm, @orig_unchanged_arm].sort

    @g0_edit = { path: b_path, before: original_statement, after: 'input = json_dump(data.dup)' }
    @g1_edit = { path: b_path, before: original_statement, after: 'input = json_dump(data.to_h)' }
    @g0_source = b_source.sub(@g0_edit[:before], @g0_edit[:after])
    @g1_source = b_source.sub(@g1_edit[:before], @g1_edit[:after])

    ids = { g0: @orig_g0_arm, g1: @orig_g1_arm, unchanged: @orig_unchanged_arm }
    orig_cases = original_case_ids.map { |cid| { case_id: cid, baseline: { kind: 'comparison_baseline', id: sha(cid), case_id: cid, parent: parent } } }
    orig_order = orig_cases.flat_map { |row| orig_arms.map { |arm| { arm_id: arm, case_id: row[:case_id] } } }
    trial = { binding: sha('trial-binding'), comparison_id: SecureRandom.hex(16), nonce: SecureRandom.hex(32),
              ids: ids, arms: orig_arms, order: orig_order, cases: orig_cases }
    store.write(name: 'trial.json', payload: trial)

    g0_ref = write_original_arm_proposal!(arm_id: @orig_g0_arm, candidate: @g0_source, edit: @g0_edit)
    g1_ref = write_original_arm_proposal!(arm_id: @orig_g1_arm, candidate: @g1_source, edit: @g1_edit)
    comparison = {
      plan_id: sha('orig-plan'), comparison_id: trial[:comparison_id],
      references: { g0: { reference: g0_ref, candidate_sha256: sha(@g0_source), request_id: 'g0-req', input_sha256: sha('g0-input') },
                    g1: { reference: g1_ref, candidate_sha256: sha(@g1_source), request_id: 'g1-req', input_sha256: sha('g1-input') } },
      unchanged: { kind: 'unchanged', arm_id: @orig_unchanged_arm, parent: parent },
      digests: { @orig_g0_arm => sha(@g0_source), @orig_g1_arm => sha(@g1_source), @orig_unchanged_arm => sha(b_source) }
    }
    store.write(name: 'comparison.json', payload: comparison)

    evidence = {
      plan_id: sha('orig-plan'), scorecard_id: sha('orig-scorecard'), decision_id: sha('orig-decision'),
      base: { parent: parent, source_sha256: sha(b_source) },
      second_proposals: comparison[:references],
      comparison_arm_roles: { @orig_g1_arm => 'subject', @orig_g0_arm => 'g0', @orig_unchanged_arm => 'unchanged' }
    }
    File.open(File.join(@root, 'recursion-evidence.json'), 'wx', 0o600) { |f| f.write(Legion::JSON.dump(evidence)) }

    @orig_evidence = evidence
    @orig_comparison = comparison
  end

  def write_original_arm_proposal!(arm_id:, candidate:, edit:)
    arm_dir = File.join(@root, 'comparison-arms', arm_id)
    FileUtils.mkdir_p(arm_dir, mode: 0o700)

    mechanism = loaded[:loaded_sources].values.to_h { |row| [row[:method].to_sym, row.slice(:path, :sha256).merge(line: 1)] }
    binding = { comparison_execution: original_comparison_context(arm_id: arm_id), parent: parent.slice(:kind, :id),
                parent_record_sha256: parent[:record_sha256], request: request, policy: policy, limits: limits, review_policy: parent_proof[:review_policy],
                selected_baseline: parent_proof[:selected_baseline], source_digests: { b_path => sha(b_source) },
                input_sha256: sha('upstream-fixture-input'), input_mechanism: mechanism }
    admission = { binding: binding, call_id: SecureRandom.hex(12), started_at: (Time.now.utc - 10).iso8601 }
    admission_bytes = Legion::JSON.dump(admission)
    raw = Legion::JSON.dump({ edits: [edit] })
    proposal = { binding: binding, classification: 'model_generated_repair', status: 'proposed', qualified: false, approved: false,
                 admission_sha256: sha(admission_bytes), edits: [edit],
                 candidate_sources: { b_path => candidate }, candidate_digests: { b_path => sha(candidate) },
                 raw: raw, raw_sha256: sha(raw),
                 native_metadata: { request_id: "fixture-#{arm_id}", routing: route,
                                    output_limit: { requested_max_tokens: limits[:output_tokens], effective_max_tokens: limits[:output_tokens] },
                                    tokens: { output: 42 }, stop: { reason: 'end_turn' } } }
    proposal[:generation_id] = sha(Legion::JSON.dump(proposal))
    proposal_bytes = Legion::JSON.dump(proposal)
    File.binwrite(File.join(arm_dir, "repair-attempt-#{parent[:id]}.json"), admission_bytes)
    File.binwrite(File.join(arm_dir, "repair-#{parent[:id]}.json"), proposal_bytes)
    { kind: 'repair_generation', arm_id: arm_id, parent: parent, generation_id: proposal[:generation_id],
      artifact_sha256: sha(proposal_bytes), admission_sha256: sha(admission_bytes) }
  end

  def original_comparison_context(arm_id:)
    attempt = helpers::CheckComparisonAttempt.new
    context = attempt.prepare(enrollment: {
                                arm_id: arm_id, case_id: original_case_ids.first, parent: parent, selected_reference: selected,
                                reset_sha256: attempt.reset_sha256(parent: parent_proof), common_pins: attempt.common_pins(parent: parent_proof)
                              })
    raise 'upstream comparison fixture is invalid' unless context

    context
  end

  # --- Environment boundary stubs (authentication/adoption, NOT producer chain) ---

  before do
    verifier = double('upstream independent baseline fixture')
    allow(verifier).to receive(:execution_evidence).with(**parent.slice(:kind, :id)).and_return(parent_proof)
    allow(helpers::CandidateVerification).to receive(:new).and_return(verifier)
    adoption = double('upstream approved selection fixture')
    allow(adoption).to receive(:snapshot).with(reference: selected, current: true).and_return(state)
    allow(adoption).to receive(:snapshot).with(reference: selected, current: false).and_return(state)
    allow(helpers::LocalAdoption).to receive_messages(new: adoption, loaded: loaded)
    setup_original_evidence!

    # Upstream winner boundary: scaffolding, not generated native evidence
    allow_any_instance_of(helpers::SuccessorOutcome).to receive(:winner).with(parent: parent).and_return(
      success: true, promotable: true, status: :win, plan_id: sha('orig-plan'),
      scorecard_id: sha('orig-scorecard'), decision_id: sha('orig-decision'),
      reference: @orig_comparison[:references][:g1][:reference],
      candidate_sha256: @orig_comparison[:references][:g1][:candidate_sha256]
    )

    # Deterministic model boundary: TransferRepair LLM call returns fixed edit
    allow_any_instance_of(helpers::TransferRepair).to receive(:llm_structured) do |_repair, **_kwargs|
      body = "    value.nil? ? false : !value.to_s.empty?\n"
      { valid:    true,
        data:     { body: body },
        raw:      Legion::JSON.dump({ body: body }),
        metadata: { request_id:   "det-#{SecureRandom.hex(8)}",
                    routing:      { provider: 'deterministic', instance: 'local', model: 'unit' },
                    stop:         { reason: 'end_turn' },
                    output_limit: { requested_max_tokens: 65_536, effective_max_tokens: 65_536 },
                    tokens:       { input: 100, output: 25 } } }
    end
  end

  it 'runs all 60 transfer+Eval child slots to scored, resumes mid-panel, and preserves original 3-case artifacts' do
    orig_evidence_bytes = File.binread(File.join(@root, 'recursion-evidence.json'))
    orig_private_files = Dir.glob(File.join(@root, 'comparison-private', '*.json')).to_h { |p| [p, File.binread(p)] }
    orig_arm_files = Dir.glob(File.join(@root, 'comparison-arms', '**', '*.json')).to_h { |p| [p, File.binread(p)] }

    confirmation = described_class.new(root: @root)
    slot_count = 0
    child_pids = []
    final_result = nil

    61.times do
      result = confirmation.advance(parent: parent, enrollment: enrollment)
      case result[:status]
      when :pending
        slot_count += 1
        # Resume from a fresh coordinator at slot 30
        confirmation = described_class.new(root: @root) if slot_count == 30
      when :scored
        final_result = result
        break
      else
        raise "advance halted at slot #{slot_count}: #{result.inspect}" unless result[:success]

        final_result = result
        break
      end
    end

    expect(slot_count).to eq(60)
    expect(final_result).to include(success: true, status: :scored)

    # Verify all 60 execution records have real child PIDs and source digests
    conf_store = store_class.read_only(root: File.join(@root, 'confirmation'), bytes: 4_194_304)
    conf_private = store_class.read_only(root: File.join(@root, 'confirmation-private'), bytes: 4_194_304)
    trial = conf_private.read(name: 'trial.json')[:payload]

    trial[:order].each do |slot|
      key = codec.digest(value: slot)
      execution = conf_store.read(name: "execution-#{key}.json")
      proof = execution[:payload][:proof]
      expect(proof[:implementation_sha256]).to be_a(String).and match(/\A[0-9a-f]{64}\z/)
      native = Legion::JSON.load(execution[:payload][:result][:native_evaluation_json])
      evaluator_pid = native.dig(:stages, :specs, :evidence, :pid)
      expect(evaluator_pid).to be_a(Integer).and be > 0
      child_pids << evaluator_pid

      arm_store = store_class.read_only(root: File.join(@root, 'confirmation-arms', slot[:arm_id]), bytes: 4_194_304)
      transferred = arm_store.read(name: "transfer-#{key}.json")[:payload]
      expect(transferred.dig(:mechanism, :pid)).to be_a(Integer).and be > 0
      expect(transferred.dig(:mechanism, :feedback_input, :sha256)).to eq(proof[:implementation_sha256])
      child_pids << transferred[:mechanism][:pid]

      vector = conf_store.read(name: "vector-#{key}.json")
      expect(vector[:payload][:assessment_status]).to eq('assessed')
      expect(vector[:payload][:checks]).to all(include(status: 'passed'))
    end

    # Every child PID is a real external process, not the controller
    expect(child_pids.uniq.size).to be >= 1
    child_pids.each { |pid| expect(pid).not_to eq(Process.pid) }

    # Read back through a fresh coordinator
    fresh = described_class.new(root: @root)
    read_result = fresh.read(parent: parent, enrollment: enrollment)
    expect(read_result).to include(success: true, status: :scored)
    expect(read_result[:parent]).to eq(parent)
    expect(read_result[:reference][:kind]).to eq('successor_confirmation')
    expect(read_result[:case_results].size).to eq(20)
    expect(read_result[:case_results].map { |r| r[:case_id] }.sort).to eq(confirmation_case_ids.sort)
    expect(read_result[:case_results]).to all(include(subject_passed: true, g0_passed: true, unchanged_passed: true, protected_losses: 0))
    expect(read_result[:implementations].keys.sort).to eq(%i[g0 subject unchanged])
    expect(read_result[:implementations][:subject][:sha256]).to eq(sha(@g1_source))
    expect(read_result[:implementations][:g0][:sha256]).to eq(sha(@g0_source))
    expect(read_result[:implementations][:unchanged][:sha256]).to eq(sha(b_source))

    # Native scoring: all arms pass all cases → tie (deterministic model gives same edit to all arms)
    expect(read_result[:native][:status]).to eq('tie')
    expect(read_result[:costs]).to be_a(Hash)
    expect(read_result[:costs][:provider_calls]).to eq(60)
    expect(read_result[:costs][:output_tokens]).to be_a(Integer).and be > 0

    # Original 3-case artifacts are byte-identical
    expect(File.binread(File.join(@root, 'recursion-evidence.json'))).to eq(orig_evidence_bytes)
    orig_private_files.each { |path, bytes| expect(File.binread(path)).to eq(bytes) }
    orig_arm_files.each { |path, bytes| expect(File.binread(path)).to eq(bytes) }

    # Alias mapping is persisted and authenticated
    alias_record = conf_private.read(name: 'alias-mapping.json')[:payload]
    expect(alias_record[:role_mapping].values.sort).to eq(%w[g0 subject unchanged])
    expect(alias_record[:confirmation_to_original].values.sort).to eq([@orig_g0_arm, @orig_g1_arm, @orig_unchanged_arm].sort)
  end
end
