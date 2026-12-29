# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'fileutils'
require 'legion/extensions/mind_growth/helpers/retention_decision'
require 'legion/extensions/mind_growth/helpers/recovery_lineage'
require 'legion/extensions/codegen/helpers/sibling_validation'
require 'legion/extensions/mind_growth/helpers/sibling_repair_evidence'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::RetentionDecision do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:enrollment) { { trial_id: 'unit-retention', package_root: nil, package_sha256: nil } }
  let(:qualification_id) { 'e' * 64 }
  let(:subject_sha) { 'c' * 64 }
  let(:winner_reference) do
    { kind: 'repair_generation', arm_id: 'arm-subject', parent: parent,
      generation_id: '1' * 64, admission_sha256: '2' * 64, artifact_sha256: '3' * 64 }
  end
  let(:winner) do
    { success: true, status: :win, promotable: true,
      plan_id: '4' * 64, scorecard_id: '5' * 64, decision_id: '6' * 64,
      qualification_id: qualification_id, reference: winner_reference, candidate_sha256: subject_sha }
  end
  let(:rule) do
    { schema_version:         1,
      native_path:            { sealed_case_ids: %w[c07 c19 c31], min_case_lead: 1 },
      winner_confirmation:    { planned: true, additional_case_ids: (1..20).map { |i| "p#{i.to_s.rjust(2, '0')}" },
                             min_case_lead_per_control: 2, protected_losses_allowed: 0, blind_assignment: true },
      assistance_cost_bounds: { max_output_tokens: 65_536, max_revisions: 1 },
      decisions:              { decline_reasons: %w[margin_missed regression bounds_exceeded],
                                defer_reasons:   %w[panel_unavailable_at_freeze incomplete_evidence execution_uncertain] } }
  end
  let(:rule_pin) { { path: '/controls/retention_rule.json', sha256: '7' * 64 } }
  let(:materials) { { rule: rule, rule_pin: rule_pin, cases: nil, package_root: '/controls', manifest: {}, feature_set: 'mind_growth_context_v1' } }
  let(:scored_panel) do
    { success: true, status: :scored, parent: parent, trial_id: enrollment[:trial_id],
      reference: { kind: 'successor_confirmation', id: '8' * 64, record_sha256: '9' * 64 },
      rule: rule, rule_pin: rule_pin,
      case_results: (1..20).map do |i|
        { case_id: "p#{i.to_s.rjust(2, '0')}", subject_passed: true,
          g0_passed: i <= 18, unchanged_passed: i <= 18, protected_losses: 0 }
      end,
      implementations: { subject:   { reference: winner_reference, sha256: subject_sha },
                         g0:        { reference: { kind: 'repair_generation', arm_id: 'arm-g0' }, sha256: 'd' * 64 },
                         unchanged: { reference: { kind: 'unchanged', arm_id: 'arm-unchanged' }, sha256: 'f' * 64 } },
      native: { plan_id: sha('confirmation-plan'), scorecard_id: sha('confirmation-scorecard'),
                decision_id: sha('confirmation-decision'), status: 'win' },
      costs: { output_tokens: 1000, max_output_tokens: 500, max_revisions: 1, provider_calls: 20 } }
  end
  let(:successor_ref) { { generation_id: '2' * 64 } }
  let(:successor_source_set) { '6' * 64 }
  let(:rollback_source_set) { '1' * 64 }
  let(:restoration_reference) do
    { generation_id: 'c' * 64, selection_id: sha('rollback-selection'), manifest_sha256: 'e' * 64, worker_id: 'test-worker' }
  end
  let(:selected_generation) { sha('selected-generation') }
  let(:original_input_sha) { sha('original-input') }
  let(:successor_input_sha) { sha('successor-input') }
  let(:next_parent_id) { sha('next-evaluation') }
  let(:next_parent_proof) do
    { kind: 'evaluation', id: next_parent_id, record_sha256: sha('next-evaluation-record'),
      selected_baseline: { reference:      { generation_id: selected_generation, worker_id: 'worker' },
                           source_digests: { feedback_path => subject_sha } } }
  end
  let(:recovery) do
    { success: true, status: :recovered, terminal: true, reason: :original_behavior_restored,
      artifact: File.join(@root, 'successor-recovery.json') }
  end
  let(:verified_record) do
    { approved: true, qualified: true, verification_id: qualification_id,
      classification: 'model_generated_repair',
      binding: { candidate_id: '1' * 64,
                 comparison:   { candidate_sha256: subject_sha, reference: winner_reference },
                 admission:    { parent: parent.slice(:kind, :id), generation_id: '1' * 64 } } }
  end
  let(:feedback_path) { 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb' }

  around do |example|
    Dir.mktmpdir('retention-decision-') do |directory|
      @root = File.realpath(directory)
      example.run
    end
  end

  def sha(value) = Digest::SHA256.hexdigest(value)

  # Boundary fixtures only: approval, confirmation and repair metadata are synthetic.
  # Cold producer/consumer coverage below uses the existing cold handoff support.
  def build_invocation(pid:, input_sha256:, reference:, source_set_sha256:)
    mechanism = { request_input:  { output_sha256: input_sha256, sha256: sha("req-#{pid}") },
                  feedback_input: { sha256: sha("fb-#{pid}"), output_sha256: input_sha256 } }
    artifact = { pid: pid, reference: reference, source_set_sha256: source_set_sha256,
                 input_sha256: input_sha256, mechanism: mechanism }
    bytes = Legion::JSON.dump(artifact)
    name = "successor-invocation-#{Digest::SHA256.hexdigest(bytes)}.json"
    [name, bytes]
  end

  def write_recovery!
    act_name, act_bytes = build_invocation(pid: 100, input_sha256: successor_input_sha,
                                           reference: successor_ref, source_set_sha256: successor_source_set)
    rst_name, rst_bytes = build_invocation(pid: 200, input_sha256: successor_input_sha,
                                           reference: successor_ref, source_set_sha256: successor_source_set)
    res_name, res_bytes = build_invocation(pid: 300, input_sha256: original_input_sha,
                                           reference: restoration_reference, source_set_sha256: rollback_source_set)

    require 'legion/extensions/mind_growth/lineage'
    ledger_path = File.join(@root, 'lineage.jsonl')
    ledger = Legion::Extensions::MindGrowth::Lineage::Ledger.new(path: ledger_path)
    # First record: original baseline generation (parent nil)
    ledger.append_record(generation_id: 'c' * 64, parent_generation_id: nil, base_snapshot_digest: rollback_source_set,
                         selection_ref: 'baseline', approval_ref: 'baseline',
                         restart_proof_ref: 'baseline', rollback_target: 'c' * 64,
                         actor: 'growth-outcome-handler')
    # Second record: the successor activation (child of baseline)
    act_hash = ledger.append_record(generation_id: successor_ref[:generation_id],
                                    parent_generation_id: 'c' * 64, base_snapshot_digest: successor_source_set,
                                    selection_ref: 'sel', approval_ref: qualification_id,
                                    restart_proof_ref: act_name, rollback_target: 'c' * 64,
                                    actor: 'growth-outcome-handler')

    state = { status: 'recovered', terminal: true, reason: 'original_behavior_restored', parent: parent,
              activation: { pid: 100, behavior: { input_sha256: successor_input_sha }, invocation: act_name, record_hash: act_hash },
              restart: { pid: 200, behavior: { input_sha256: successor_input_sha }, invocation: rst_name },
              rollback: { generation_id: 'c' * 64, selected_manifest_sha256: 'e' * 64,
                          source_set_sha256: rollback_source_set, rolled_back_from: '2' * 64 },
              restoration: { pid: 300, behavior: { input_sha256: original_input_sha }, invocation: res_name },
              successor: { reference: successor_ref, verification_id: qualification_id, source_set_sha256: successor_source_set },
              original: { pid: 50, behavior: { input_sha256: original_input_sha } } }

    File.write(File.join(@root, act_name), act_bytes)
    File.write(File.join(@root, rst_name), rst_bytes)
    File.write(File.join(@root, res_name), res_bytes)
    File.write(File.join(@root, 'successor-recovery.json'), Legion::JSON.dump(state))
    @recovery_state = state
  end

  before do
    workspace = instance_double(helpers::BuildWorkspace, resolve: { success: true, path: @root })
    allow(helpers::BuildWorkspace).to receive(:new).and_return(workspace)
    allow(helpers::SuccessorEnrollment).to receive(:retention_materials).with(enrollment: enrollment).and_return(materials)

    verifier = instance_double(helpers::CandidateVerification)
    allow(helpers::CandidateVerification).to receive(:new).and_return(verifier)
    allow(verifier).to receive(:verified).with(verification_id: qualification_id).and_return(verified_record)
    allow(verifier).to receive(:execution_evidence).with(kind: 'evaluation', id: next_parent_id).and_return(next_parent_proof)

    outcome = instance_double(helpers::SuccessorOutcome, winner: winner)
    allow(helpers::SuccessorOutcome).to receive(:new).with(root: @root).and_return(outcome)
    allow(helpers::SuccessorConfirmation).to receive(:new).with(root: @root).and_return(
      instance_double(helpers::SuccessorConfirmation, advance: nil, read: scored_panel)
    )

    adoption = instance_double(helpers::LocalAdoption)
    allow(helpers::LocalAdoption).to receive(:new).and_return(adoption)
    allow(adoption).to receive(:select).with(verification_id: qualification_id).and_return(
      success: true, status: :selected, generation_id: selected_generation, selection_id: sha('selection'),
      selected_manifest_sha256: sha('manifest')
    )
    allow(helpers::RecoveryLineage).to receive(:reselection_event).and_return(
      success: true, status: :recorded, event_hash: sha('lineage')
    )
    allow(helpers::ApprovedSourceSet).to receive(:features).and_return(
      'feedback' => { path: feedback_path, owner: 'RevisionFeedback', method: 'feedback_input' }
    )
  end

  # ── Retained lifecycle ───────────────────────────────────────────

  it 'advances the retained lifecycle with synthetic boundary evidence' do
    write_recovery!
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(result).to include(success: true, status: :recorded, decision: 'retained', reason: 'both_stages_verified')
    expect(result[:confirm_use_contract]).to include(
      retained_generation_id:    selected_generation,
      retained_candidate_sha256: subject_sha,
      feedback_target:           feedback_path
    )
    expect(File).to exist(File.join(@root, 'retention-decision.json'))
    expect(File).to exist(File.join(@root, 'retention-activation.json'))
  end

  it 'returns :pending when confirmation advance itself reports pending' do
    write_recovery!
    allow(helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(helpers::SuccessorConfirmation, advance: { success: true, status: :pending },
                                                      read:    { success: true, status: :pending })
    )
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(result).to include(success: true, status: :pending, reason: :confirmation_in_progress)
    expect(File).not_to exist(File.join(@root, 'trial-verdict.json'))
  end

  it 'returns :pending when read shows :unassessed/:confirmation_incomplete (slots remaining)' do
    write_recovery!
    allow(helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(helpers::SuccessorConfirmation,
                      advance: { success: true, status: :advanced },
                      read:    { success: false, status: :unassessed, reason: :confirmation_incomplete })
    )
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(result).to include(success: true, status: :pending, reason: :confirmation_in_progress)
    expect(File).not_to exist(File.join(@root, 'trial-verdict.json'))
  end

  [
    { success: false, status: :unassessed, reason: :confirmation_incomplete },
    { success: false, status: :unavailable, reason: :comparison_record_missing }
  ].each do |panel|
    it "preserves a failed confirmation advance when the result is #{panel[:reason]}" do
      write_recovery!
      allow(helpers::SuccessorConfirmation).to receive(:new).and_return(
        instance_double(helpers::SuccessorConfirmation,
                        advance: { success: false, status: :unavailable, reason: :comparison_baseline_unavailable, case_id: 'panel-1',
                                   baseline: { status: :held, reason: :comparison_baseline_unavailable, stage: :parent,
                                               native_evaluation: { stderr: 'private verifier output' } } },
                        read:    panel)
      )
      result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
      expect(result).to include(success: false, status: :rejected, reason: :comparison_baseline_unavailable)
      expect(result[:confirmation]).to eq(status: :unavailable, reason: :comparison_baseline_unavailable, case_id: 'panel-1',
                                          baseline: { status: :held, reason: :comparison_baseline_unavailable, stage: :parent })
      expect(File).not_to exist(File.join(@root, 'trial-verdict.json'))
      expect(File).not_to exist(File.join(@root, 'retention-decision.json'))
    end
  end

  it 'freezes only after all slots complete: first pending → restart → scored without premature verdict' do
    write_recovery!
    tick = 0
    confirmation_double = instance_double(helpers::SuccessorConfirmation)
    allow(helpers::SuccessorConfirmation).to receive(:new).and_return(confirmation_double)
    allow(confirmation_double).to receive(:advance) do
      tick += 1
      tick < 3 ? { success: true, status: :pending } : { success: true, status: :complete }
    end
    allow(confirmation_double).to receive(:read) do
      tick < 3 ? { success: false, status: :unassessed, reason: :confirmation_incomplete } : scored_panel
    end

    # First two ticks: pending, no verdict file
    r1 = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(r1).to include(status: :pending)
    expect(File).not_to exist(File.join(@root, 'trial-verdict.json'))

    r2 = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(r2).to include(status: :pending)
    expect(File).not_to exist(File.join(@root, 'trial-verdict.json'))

    # Third tick: terminal, now freezes verdict and records decision
    r3 = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(r3).to include(success: true, status: :recorded, decision: 'retained')
    expect(File).to exist(File.join(@root, 'trial-verdict.json'))
  end

  it 'treats :unassessed with a saved-refusal reason as terminal (not pending)' do
    write_recovery!
    allow(helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(helpers::SuccessorConfirmation,
                      advance: { success: false, status: :unassessed },
                      read:    { success: false, status: :unassessed, reason: :slot_refusal_saved, rule: rule, rule_pin: rule_pin })
    )
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    # Terminal unassessed → freezes verdict (which maps to no_win/deferred)
    expect(result[:status]).not_to eq(:pending)
  end

  it 'resumes activation when decision exists but activation receipt is missing' do
    write_recovery!
    first = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(first[:success]).to be(true)
    File.delete(File.join(@root, 'retention-activation.json'))
    second = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(second).to include(success: true, status: :activation_resumed)
  end

  # ── Deferred ────────────────────────────────────────────────────

  it 'defers when the confirmation panel is unavailable at freeze' do
    write_recovery!
    allow(helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(helpers::SuccessorConfirmation, advance: nil, read: {
                        success: false, status: :unavailable, reason: :panel_unavailable_at_freeze, rule: rule, rule_pin: rule_pin
                      })
    )
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(result).to include(success: true, decision: 'deferred', reason: 'panel_unavailable_at_freeze')
  end

  # ── Declined ────────────────────────────────────────────────────

  it 'declines when protected losses outweigh gains' do
    write_recovery!
    bad_rows = scored_panel[:case_results].dup
    bad_rows[0..2] = bad_rows[0..2].map { |r| r.merge(subject_passed: false, protected_losses: 1) }
    allow(helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(helpers::SuccessorConfirmation, advance: nil, read: scored_panel.merge(case_results: bad_rows))
    )
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(result).to include(success: true, decision: 'declined', reason: 'regression')
  end

  context 'when a failed confirmation leaves G1 selected' do
    let(:snapshot) do
      { feature_set: materials[:feature_set], reference: restoration_reference, source_set_sha256: rollback_source_set }
    end
    let(:adopter) { instance_double(helpers::LocalAdoption) }
    let(:use) { helpers::RetainedRepairUse }

    before do
      write_recovery!
      rows = scored_panel[:case_results].map { |row| row.merge(protected_losses: 1) }
      allow(helpers::SuccessorConfirmation).to receive(:new).and_return(
        instance_double(helpers::SuccessorConfirmation, advance: nil, read: scored_panel.merge(case_results: rows))
      )
      allow(use).to receive(:context).and_return(retained_context)
      allow(helpers::LocalAdoption).to receive(:new).and_return(adopter)
      allow(adopter).to receive(:rollback_snapshot).with(
        reference: restoration_reference, successor_reference: successor_ref
      ).and_return(snapshot)
      expect(described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)).to include(decision: 'declined')
    end

    it 'carries the restoration selection across roots without authorizing winner credit' do
      descriptor = use.restored_parent_descriptor(root: @root)
      expect(descriptor).to include(kind: 'restored_g1', reference: restoration_reference)
      expect(use.authenticate_parent(descriptor: descriptor, feature_set: materials[:feature_set])).to include(snapshot: snapshot)
      expect(use.parent_descriptor(root: @root)).to be_nil
      expect(described_class.gain_reported?(root: @root)).to include(reported: false, reason: :not_retained)
      stale = descriptor.merge(reference: restoration_reference.merge(selection_id: sha('original-selection')))
      expect(use.authenticate_parent(descriptor: stale, feature_set: materials[:feature_set])).to be_nil
    end

    it 'rejects a substituted source vector, a missing selection and missing recovery' do
      allow(adopter).to receive(:rollback_snapshot).and_return(snapshot.merge(source_set_sha256: sha('other')), nil, snapshot)
      expect(use.restored_parent_descriptor(root: @root)).to be_nil
      expect(use.restored_parent_descriptor(root: @root)).to be_nil
      File.unlink(recovery[:artifact])
      expect(use.restored_parent_descriptor(root: @root)).to be_nil
    end

    it 'refuses a re-addressed decision inconsistent with the frozen verdict' do
      decision = described_class.read(root: @root).except(:decision_id).merge(decision: 'deferred', reason: 'incomplete_evidence')
      decision[:decision_id] = sha(Legion::JSON.dump(decision))
      path = File.join(@root, described_class::DECISION_RECEIPT)
      File.chmod(0o600, path)
      File.binwrite(path, Legion::JSON.dump(decision))
      expect(described_class.read(root: @root)).to eq(decision)
      expect(use.restored_parent_descriptor(root: @root)).to be_nil
    end
  end

  # ── Recovery corruption negatives ───────────────────────────────

  it 'rejects when invocation artifact content is altered after creation' do
    write_recovery!
    # Find and corrupt one invocation file
    invocation_files = Dir.glob(File.join(@root, 'successor-invocation-*.json'))
    expect(invocation_files).not_to be_empty
    File.write(invocation_files.first, '{"corrupted":true}')
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(result).to include(success: false, reason: :recovery_not_verified)
  end

  it 'rejects when invocation PID does not match the stage PID' do
    # Build an invocation with wrong PID, still content-addressed
    wrong_pid_artifact = { pid: 999, reference: successor_ref, source_set_sha256: successor_source_set,
                           input_sha256: successor_input_sha,
                           mechanism: { request_input:  { output_sha256: successor_input_sha, sha256: sha('req-999') },
                                        feedback_input: { sha256: sha('fb-999'), output_sha256: successor_input_sha } } }
    wrong_bytes = Legion::JSON.dump(wrong_pid_artifact)
    wrong_name = "successor-invocation-#{Digest::SHA256.hexdigest(wrong_bytes)}.json"
    write_recovery!
    # Replace activation invocation with wrong-PID artifact
    state = Legion::JSON.load(File.read(File.join(@root, 'successor-recovery.json')))
    old_name = state[:activation][:invocation]
    FileUtils.rm_f(File.join(@root, old_name))
    File.write(File.join(@root, wrong_name), wrong_bytes)
    state[:activation][:invocation] = wrong_name
    File.write(File.join(@root, 'successor-recovery.json'), Legion::JSON.dump(state))
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(result).to include(success: false, reason: :recovery_not_verified)
  end

  it 'rejects when behavioral chain has no gain (activation equals original)' do
    write_recovery!
    state = Legion::JSON.load(File.read(File.join(@root, 'successor-recovery.json')))
    # Make activation match original behavior — breaks the gain invariant
    old_act = state[:activation][:invocation]
    FileUtils.rm_f(File.join(@root, old_act))
    new_name, new_bytes = build_invocation(pid: 100, input_sha256: original_input_sha,
                                           reference: successor_ref, source_set_sha256: successor_source_set)
    File.write(File.join(@root, new_name), new_bytes)
    state[:activation][:invocation] = new_name
    state[:activation][:behavior][:input_sha256] = original_input_sha
    File.write(File.join(@root, 'successor-recovery.json'), Legion::JSON.dump(state))
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(result).to include(success: false, reason: :recovery_not_verified)
  end

  it 'rejects when all four PIDs are not distinct' do
    write_recovery!
    state = Legion::JSON.load(File.read(File.join(@root, 'successor-recovery.json')))
    state[:restoration][:pid] = 100 # same as activation
    File.write(File.join(@root, 'successor-recovery.json'), Legion::JSON.dump(state))
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(result).to include(success: false, reason: :recovery_not_verified)
  end

  it 'rejects when verification is not model_generated_repair' do
    write_recovery!
    allow(helpers::CandidateVerification).to receive(:new).and_return(
      instance_double(helpers::CandidateVerification,
                      verified:           verified_record.merge(classification: 'assisted_mechanics_only'),
                      execution_evidence: nil)
    )
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(result).to include(success: false, reason: :recovery_not_verified)
  end

  # ── Confirm use ─────────────────────────────────────────────────
  # confirm_use now requires:
  #  1. retained_context saved in the decision (from advance under scoped settings)
  #  2. a process-local RetainedRepairUse observation object
  #  3. BOTH binding and parent proof selected_baseline references matching activation

  let(:retained_context) do
    { root: @root, growth: { enabled: true, autonomous_build: true, base_path: @root,
      canary: nil, canary_limits: { max_revisions: 1, output_tokens: 2048 },
      local_verification: { enabled: true, enrollment: enrollment },
      local_adoption: { enabled: true, worker_id: 'test-worker', feature_set: 'mind_growth_context_v1' } },
      validation: {}, review: {} }
  end

  def advance_retained!
    write_recovery!
    allow(helpers::RetainedRepairUse).to receive(:context).and_return(retained_context)
    described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
  end

  def build_observation(next_root:, artifact:, invocation_sha256: subject_sha)
    obs = helpers::RetainedRepairUse.new
    allow(obs).to receive(:evidence).with(
      proposal: Legion::JSON.load(File.binread(artifact[:artifact_path])), next_root: next_root
    ).and_return(
      { retained:   { activation: { candidate_sha256: subject_sha } },
        invocation: { sha256: invocation_sha256, owner: 'RevisionFeedback', method: 'feedback_input',
                      path: '/loaded/revision_feedback.rb', line: 10, output_sha256: sha('bound-input') },
        pid: Process.pid, input_sha256: sha('bound-input') }
    )
    obs
  end

  def write_repair_artifact!(next_root:, overrides: {})
    defaults = {
      classification: 'model_generated_repair', status: 'proposed',
      native_metadata: { request_id: 'native-unit-request', routing: { provider: 'vllm' },
                         tokens: { output: 32 }, stop: { reason: 'end_turn' } },
      binding: {
        parent:            { kind: 'evaluation', id: next_parent_id },
        input_mechanism:   {
          request_input:  { output_sha256: sha('bound-input'), sha256: sha('request-source') },
          feedback_input: { sha256: sha('feedback-source'), direct_grade: parent[:id] }
        },
        source_digests:    { 'target.rb' => sha('next-target-parent') },
        input_sha256:      sha('bound-input'),
        selected_baseline: { reference:      { generation_id: selected_generation, worker_id: 'worker' },
                             source_digests: { feedback_path => subject_sha } }
      },
      admission_sha256: nil,
      candidate_sources: { 'target.rb' => 'edited' }, edits: [{ path: 'target.rb', before: 'a', after: 'b' }]
    }
    defaults[:raw] = Legion::JSON.dump({ edits: defaults[:edits] })
    defaults[:raw_sha256] = sha(defaults[:raw])
    record = defaults.merge(overrides)
    parent_id = record.dig(:binding, :parent, :id)
    marker = { binding: record[:binding].slice(:parent), call_id: 'a' * 24, started_at: Time.now.utc.iso8601 }
    marker_bytes = Legion::JSON.dump(marker)
    File.write(File.join(next_root, "repair-attempt-#{parent_id}.json"), marker_bytes)
    record[:admission_sha256] = Digest::SHA256.hexdigest(marker_bytes)
    record[:generation_id] = sha(Legion::JSON.dump(record))
    artifact_path = File.join(next_root, "repair-#{parent_id}.json")
    File.write(artifact_path, Legion::JSON.dump(record))
    { generation_id: record[:generation_id], parent_generation_id: selected_generation,
      parent_evaluation_id: parent_id, next_root: next_root,
      artifact_path: artifact_path, artifact_sha256: Digest::SHA256.file(artifact_path).hexdigest }
  end

  it 'confirms use with observation evidence across distinct roots' do
    advance_retained!
    Dir.mktmpdir('next-trial-') do |directory|
      next_root = File.realpath(directory)
      verifier = instance_double(helpers::CandidateVerification)
      allow(helpers::CandidateVerification).to receive(:new).and_return(verifier)
      allow(verifier).to receive(:verified).and_return(verified_record)
      allow(verifier).to receive(:execution_evidence).with(kind: 'evaluation', id: next_parent_id).and_return(next_parent_proof)
      next_repair = write_repair_artifact!(next_root: next_root)
      obs = build_observation(next_root: next_root, artifact: next_repair)
      next_repair[:observation] = obs
      result = described_class.confirm_use(root: @root, enrollment: enrollment, next_repair: next_repair)
      expect(result).to include(success: true, status: 'confirmed', retained_source_digest: subject_sha,
                                invocation_sha256: subject_sha)
      expect(File).to exist(File.join(@root, 'retention-use-confirmed.json'))
    end
  end

  context 'with a retained sibling validator' do
    let(:feedback_path) { 'lib/legion/extensions/codegen/helpers/sibling_validation.rb' }
    let(:source_path) { Legion::Extensions::Codegen::Helpers::SiblingValidation.instance_method(:defined_method_names).source_location.first }
    let(:subject_sha) { Digest::SHA256.file(source_path).hexdigest }
    let(:materials) { super().merge(feature_set: 'codegen_sibling_v1') }
    let(:retained_context) do
      value = super()
      value[:growth][:local_adoption][:feature_set] = 'codegen_sibling_v1'
      value
    end

    before { allow(helpers::ApprovedSourceSet).to receive(:features).and_call_original }

    it 'confirms actual projected use while the next proposal edits another source' do
      advance_retained!
      feature = helpers::ApprovedSourceSet.features(feature_set: 'codegen_sibling_v1').fetch('feedback')
      reference = { generation_id: selected_generation, worker_id: 'worker' }
      loaded = { pid: Process.pid, feature_set: 'codegen_sibling_v1', reference: reference, generation_id: selected_generation,
                 loaded_sources: { feedback_path => feature.slice(:owner, :method).merge(path: source_path, sha256: subject_sha) } }
      allow(helpers::LocalAdoption).to receive(:loaded).and_return(loaded)
      allow(helpers::RetainedRepairUse).to receive(:inherited_root).and_return(@root)
      allow(helpers::RetainedRepairUse).to receive(:authenticate).with(root: @root).and_return(
        feature: feature, snapshot: { reference: reference }, activation: { candidate_sha256: subject_sha }
      )
      facts = { code: 'Pool.lease_limit', siblings: [{ path: 'lib/pool.rb', source: "module Pool\n  attr_reader :lease_limit\n  def flush = true\nend\n" }] }
      observation = helpers::RetainedRepairUse.new
      invocation = helpers::SiblingRepairInvocation.new
      packet = observation.capture_input(invocation: invocation) do
        invocation.capture(facts: facts) do
          projection = helpers::SiblingRepairEvidence.project(**facts)
          input = Legion::JSON.dump({ evidence: projection.merge(sibling_client: facts[:code]) })
          { success: true, input: input,
            mechanism: { request_input:  { sha256: sha('request-source'), output_sha256: sha(input) },
                         feedback_input: { sha256: sha('feedback-source') } } }
        end
      end

      Dir.mktmpdir('next-sibling-trial-') do |directory|
        next_root = File.realpath(directory)
        binding = { parent: { kind: 'evaluation', id: next_parent_id },
                    input_mechanism: packet.fetch(:mechanism), input_sha256: sha(packet.fetch(:input)),
                    source_digests: { 'target.rb' => sha('next-target-parent') },
                    selected_baseline: next_parent_proof.fetch(:selected_baseline) }
        next_repair = write_repair_artifact!(next_root: next_root, overrides: { binding: binding })
        proposal = Legion::JSON.load(File.binread(next_repair[:artifact_path]))
        observation.observe_reply(reply: { metadata: proposal[:native_metadata], raw: proposal[:raw], data: { edits: proposal[:edits] } })
        result = described_class.confirm_use(root: @root, enrollment: enrollment, next_repair: next_repair.merge(observation: observation))

        expect(result).to include(success: true, status: 'confirmed', retained_source_digest: subject_sha, feedback_target: feedback_path)
        receipt = Legion::JSON.load(File.binread(File.join(@root, 'retention-use-confirmed.json')))
        expect(receipt).to include(next_root: next_root, next_repair_generation_id: proposal[:generation_id],
                                   native_request_id: proposal.dig(:native_metadata, :request_id))
      end
    end
  end

  it 'rejects confirm_use when observation is missing' do
    advance_retained!
    Dir.mktmpdir('next-trial-') do |directory|
      next_root = File.realpath(directory)
      next_repair = write_repair_artifact!(next_root: next_root)
      result = described_class.confirm_use(root: @root, enrollment: enrollment, next_repair: next_repair)
      expect(result).to include(success: false, reason: :use_observation_missing)
    end
  end

  it 'rejects confirm_use when observation invocation sha does not match retained source' do
    advance_retained!
    Dir.mktmpdir('next-trial-') do |directory|
      next_root = File.realpath(directory)
      verifier = instance_double(helpers::CandidateVerification)
      allow(helpers::CandidateVerification).to receive(:new).and_return(verifier)
      allow(verifier).to receive(:verified).and_return(verified_record)
      allow(verifier).to receive(:execution_evidence).with(kind: 'evaluation', id: next_parent_id).and_return(next_parent_proof)
      next_repair = write_repair_artifact!(next_root: next_root)
      obs = build_observation(next_root: next_root, artifact: next_repair, invocation_sha256: '0' * 64)
      next_repair[:observation] = obs
      result = described_class.confirm_use(root: @root, enrollment: enrollment, next_repair: next_repair)
      expect(result).to include(success: false, reason: :use_retained_source_mismatch)
    end
  end

  it 'rejects confirm_use when observation returns nil evidence (uninvoked code)' do
    advance_retained!
    Dir.mktmpdir('next-trial-') do |directory|
      next_root = File.realpath(directory)
      verifier = instance_double(helpers::CandidateVerification)
      allow(helpers::CandidateVerification).to receive(:new).and_return(verifier)
      allow(verifier).to receive(:verified).and_return(verified_record)
      allow(verifier).to receive(:execution_evidence).with(kind: 'evaluation', id: next_parent_id).and_return(next_parent_proof)
      next_repair = write_repair_artifact!(next_root: next_root)
      obs = helpers::RetainedRepairUse.new
      allow(obs).to receive(:evidence).and_return(nil)
      next_repair[:observation] = obs
      result = described_class.confirm_use(root: @root, enrollment: enrollment, next_repair: next_repair)
      expect(result).to include(success: false, reason: :use_observation_invalid)
    end
  end

  it 'rejects confirm_use when retained_context is absent (legacy decision)' do
    write_recovery!
    # Advance WITHOUT retained_context stub — simulates legacy decision
    allow(helpers::RetainedRepairUse).to receive(:context).and_return(nil)
    described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    Dir.mktmpdir('next-trial-') do |directory|
      next_root = File.realpath(directory)
      next_repair = write_repair_artifact!(next_root: next_root)
      obs = build_observation(next_root: next_root, artifact: next_repair)
      next_repair[:observation] = obs
      result = described_class.confirm_use(root: @root, enrollment: enrollment, next_repair: next_repair)
      expect(result).to include(success: false, reason: :retained_context_missing)
    end
  end

  it 'rejects confirm_use for a probe artifact' do
    advance_retained!
    Dir.mktmpdir('next-trial-') do |directory|
      next_root = File.realpath(directory)
      next_repair = write_repair_artifact!(next_root: next_root, overrides: { classification: nil })
      obs = build_observation(next_root: next_root, artifact: next_repair)
      next_repair[:observation] = obs
      result = described_class.confirm_use(root: @root, enrollment: enrollment, next_repair: next_repair)
      expect(result).to include(success: false, reason: :use_artifact_not_repair)
    end
  end

  it 'rejects a retained source missing from the selected vector even when the edit target claims its digest' do
    advance_retained!
    Dir.mktmpdir('next-trial-') do |directory|
      next_root = File.realpath(directory)
      bad = { parent:            { kind: 'evaluation', id: next_parent_id },
              input_mechanism:   { request_input:  { output_sha256: sha('bound-input'), sha256: sha('request-source') },
                                   feedback_input: { sha256: sha('feedback-source') } },
              source_digests:    { feedback_path => subject_sha },
              input_sha256:      sha('bound-input'),
              selected_baseline: { reference: { generation_id: selected_generation, worker_id: 'worker' }, source_digests: {} } }
      next_repair = write_repair_artifact!(next_root: next_root, overrides: { binding: bad })
      obs = build_observation(next_root: next_root, artifact: next_repair)
      next_repair[:observation] = obs
      result = described_class.confirm_use(root: @root, enrollment: enrollment, next_repair: next_repair)
      expect(result).to include(success: false, reason: :use_retained_source_missing)
    end
  end

  it 'rejects confirm_use when admission marker is missing' do
    advance_retained!
    Dir.mktmpdir('next-trial-') do |directory|
      next_root = File.realpath(directory)
      verifier = instance_double(helpers::CandidateVerification)
      allow(helpers::CandidateVerification).to receive(:new).and_return(verifier)
      allow(verifier).to receive(:verified).and_return(verified_record)
      allow(verifier).to receive(:execution_evidence).with(kind: 'evaluation', id: next_parent_id).and_return(next_parent_proof)
      next_repair = write_repair_artifact!(next_root: next_root)
      obs = build_observation(next_root: next_root, artifact: next_repair)
      next_repair[:observation] = obs
      parent_id = next_parent_id
      File.delete(File.join(next_root, "repair-attempt-#{parent_id}.json"))
      result = described_class.confirm_use(root: @root, enrollment: enrollment, next_repair: next_repair)
      expect(result).to include(success: false, reason: :use_admission_marker_missing)
    end
  end

  it 'rejects confirm_use when artifact is outside next_root' do
    advance_retained!
    Dir.mktmpdir('next-trial-') do |directory|
      next_root = File.realpath(directory)
      Dir.mktmpdir('wrong-root-') do |wrong_directory|
        wrong_root = File.realpath(wrong_directory)
        next_repair = write_repair_artifact!(next_root: wrong_root)
        next_repair[:next_root] = next_root
        obs = build_observation(next_root: next_root, artifact: next_repair)
        next_repair[:observation] = obs
        result = described_class.confirm_use(root: @root, enrollment: enrollment, next_repair: next_repair)
        expect(result).to include(success: false, reason: :use_artifact_missing)
      end
    end
  end

  it 'rejects confirm_use when only one selected_baseline reference matches activation (AND required)' do
    advance_retained!
    Dir.mktmpdir('next-trial-') do |directory|
      next_root = File.realpath(directory)
      verifier = instance_double(helpers::CandidateVerification)
      allow(helpers::CandidateVerification).to receive(:new).and_return(verifier)
      allow(verifier).to receive(:verified).and_return(verified_record)
      # Parent proof has wrong generation_id — only binding matches
      bad_proof = next_parent_proof.merge(
        selected_baseline: { reference: { generation_id: '0' * 64, worker_id: 'worker' } }
      )
      allow(verifier).to receive(:execution_evidence).with(kind: 'evaluation', id: next_parent_id).and_return(bad_proof)
      next_repair = write_repair_artifact!(next_root: next_root)
      obs = build_observation(next_root: next_root, artifact: next_repair)
      next_repair[:observation] = obs
      result = described_class.confirm_use(root: @root, enrollment: enrollment, next_repair: next_repair)
      expect(result).to include(success: false, reason: :use_selected_baseline_mismatch)
    end
  end

  it 'rejects same-root substitution (next_root == retained root)' do
    advance_retained!
    # Write artifact into the SAME root (not a distinct trial)
    next_repair = write_repair_artifact!(next_root: @root)
    obs = helpers::RetainedRepairUse.new
    # evidence returns nil because next_root == @root (same root check in evidence)
    allow(obs).to receive(:evidence).and_return(nil)
    next_repair[:observation] = obs
    verifier = instance_double(helpers::CandidateVerification)
    allow(helpers::CandidateVerification).to receive(:new).and_return(verifier)
    allow(verifier).to receive(:verified).and_return(verified_record)
    allow(verifier).to receive(:execution_evidence).with(kind: 'evaluation', id: next_parent_id).and_return(next_parent_proof)
    result = described_class.confirm_use(root: @root, enrollment: enrollment, next_repair: next_repair)
    expect(result).to include(success: false, reason: :use_observation_invalid)
  end

  # Upstream approval/comparison and confirmation remain explicit fixtures.
  # The child exercises real cold recovery, retention, native next-root Eval,
  # request invocation, publication and confirmation with one provider reply.

  it 'exercises the real producer→consumer retained-use chain in a child process', :slow do
    child_script = File.expand_path('../../../../support/retained_use/producer_child.rb', __dir__)
    env = { 'BUNDLE_GEMFILE' => Bundler.default_gemfile.to_s }
    out_r, out_w = IO.pipe
    pid = Process.spawn(env, RbConfig.ruby, child_script,
                        unsetenv_others: false, out: out_w, err: out_w)
    out_w.close
    output = out_r.read
    out_r.close
    _, status = Process.waitpid2(pid)

    expect(status.success?).to be(true),
                               "producer_child.rb exited #{status.exitstatus}:\n#{output}"
    result = Legion::JSON.load(output.lines.last)
    expect(result).to include(use: 'confirmed', provider_calls: 1, delivered_revision: 's1',
                              baseline_counts: { examples: 3, failures: 1, pending: 0 })
    expect(result[:measurement_pid]).not_to eq(result[:producer_pid])
    expect(result[:host_pid]).to eq(pid)
    expect(result[:baseline_worker_pid]).not_to eq(result[:host_pid])
    expect(result[:producer_pid]).not_to eq(result[:host_pid])
    expect(result[:baseline_worker_pid]).not_to eq(result[:producer_pid])
    expect(result[:confirmed_generation]).to eq(result[:next_generation])
    expect(result[:invoked_sha256]).to eq(result[:retained_sha256])
    expect(result[:host_parent]).to eq(result[:loaded_parent])
    expect(result[:source_store]).not_to eq(result[:verification_root])
    review = result.fetch(:independent_review)
    expect(review).to include(success: true, qualified: true, approved: true, review_calls: 1,
                              dispatch_recorded: true, proposer_loaded: false,
                              generation_id: result[:next_generation])
    expect(review.dig(:adoption, :success)).to be(true)
    expect(review.dig(:adoption, :status).to_s).to eq('selected')
    expect(review.dig(:adoption, :reference)).not_to eq(result[:loaded_parent])
    expect(review.dig(:adoption, :parent_generation_id)).to eq(result[:loaded_parent][:generation_id])
    expect(review.dig(:handoff, :status).to_s).to eq('restart_required')
    expect(review[:transition]).to include(feature: 'feedback', parent_reference: result[:loaded_parent])
    expect(review[:parent_reference]).to eq(result[:loaded_parent])
    expect([result[:host_pid], result[:baseline_worker_pid], result[:producer_pid], result[:measurement_pid],
            review[:primary_pid], review[:before_pid], review[:candidate_pid]].uniq.size).to eq(7)
  end

  # ── Lost-observation crash disposition ──────────────────────────
  # When the process crashes between publish and confirm, the observation
  # is lost. confirm_use without observation fails; no use receipt is written;
  # gain_reported? returns false. The repair artifact itself is not deleted.
  # The scheduler may admit later distinct work, never re-score the lost call.

  it 'refuses confirm_use and reports no gain when the observation is lost at crash boundary' do
    advance_retained!

    Dir.mktmpdir('crash-trial-') do |next_dir|
      next_root = File.realpath(next_dir)

      # Write a valid repair artifact (simulating successful publication
      # that completed before the process crashed without confirming use)
      next_repair = write_repair_artifact!(next_root: next_root)

      # Attempting confirm_use without observation fails closed
      result = described_class.confirm_use(root: @root, enrollment: enrollment,
                                           next_repair: next_repair)
      expect(result).to include(success: false, reason: :use_observation_missing)

      # The use receipt was NOT written — no false gain
      expect(File).not_to exist(File.join(@root, 'retention-use-confirmed.json'))

      # gain_reported? confirms no gain
      gain = described_class.gain_reported?(root: @root)
      expect(gain).to include(reported: false, reason: :use_not_confirmed)

      # The repair artifact itself is preserved — a later distinct call can be admitted
      expect(File).to exist(next_repair[:artifact_path])
    end
  end

  # ── Producer-to-consumer evidence chain ─────────────────────────
  # Consumer regressions using fixture-written recovery/invocation documents.
  # Approval, comparison, confirmation and selection are upstream test doubles.
  # These examples do not establish native cold execution or retained use.

  it 'authenticates recovery evidence through RecoveryEvidenceReader with real Lineage::Ledger records' do
    write_recovery!
    evidence = helpers::RecoveryEvidenceReader.authenticate(root: @root, artifact: recovery[:artifact])
    expect(evidence).not_to be_nil, 'RecoveryEvidenceReader.authenticate returned nil — evidence chain broken'
    expect(evidence[:parent]).to eq(parent)
    expect(evidence[:verification_id]).to eq(qualification_id)
    expect(evidence[:verified]).to eq(verified_record)
    expect(evidence[:successor_generation_id]).to eq(successor_ref[:generation_id])
    expect(evidence[:source_set_sha256]).to eq(successor_source_set)
    expect(evidence[:rollback]).to include(
      generation_id:     'c' * 64,
      rolled_back_from:  successor_ref[:generation_id],
      source_set_sha256: rollback_source_set
    )
  end

  it 'rejects an unfinished native recovery when only its artifact reference is supplied' do
    write_recovery!
    state = @recovery_state.merge(status: 'restart_required', terminal: false)
    File.write(recovery[:artifact], Legion::JSON.dump(state))
    expect(helpers::RecoveryEvidenceReader.authenticate(root: @root, artifact: recovery[:artifact])).to be_nil
  end

  it 'rejects recovery evidence when lineage ledger chain is broken' do
    write_recovery!
    # Corrupt the lineage file — breaks the chain integrity check
    ledger_path = File.join(@root, 'lineage.jsonl')
    File.write(ledger_path, "{}\n")
    evidence = helpers::RecoveryEvidenceReader.authenticate(root: @root, artifact: recovery[:artifact])
    expect(evidence).to be_nil
  end

  it 'binds a fixture-derived retained decision to its verdict and activation' do
    write_recovery!
    # Step 1: RecoveryEvidenceReader authenticates the on-disk recovery
    evidence = helpers::RecoveryEvidenceReader.authenticate(root: @root, artifact: recovery[:artifact])
    expect(evidence).not_to be_nil

    # Step 2: TrialVerdict freezes from the same native evidence
    verdict = helpers::TrialVerdict.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(verdict[:success]).to be(true), "TrialVerdict.freeze! failed: #{verdict[:reason]}"
    expect(verdict[:outcome]).to eq('win')
    expect(verdict[:retention_eligible]).to be(true)
    expect(verdict[:verdict_id]).to match(/\A[0-9a-f]{64}\z/)

    # Step 3: RetentionDecision records from the same terminal evidence
    # (verdict file already exists, so advance reads it back)
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(result[:success]).to be(true), "RetentionDecision.advance failed: #{result[:reason]}"
    expect(result[:decision]).to eq('retained')
    expect(result[:reason]).to eq('both_stages_verified')

    # Step 4: Verify the activation receipt binds the same winner
    activation = Legion::JSON.load(File.binread(File.join(@root, 'retention-activation.json')))
    expect(activation[:candidate_sha256]).to eq(subject_sha)
    expect(activation[:generation_id]).to eq(selected_generation)

    # Step 5: Decision file integrity — read back and validate digest binding
    decision = described_class.read(root: @root)
    expect(decision).not_to be_nil
    expect(decision[:decision]).to eq('retained')
    expect(decision[:verdict_id]).to eq(verdict[:verdict_id])
  end

  it 'declines a fixture-derived confirmation regression without activating it' do
    write_recovery!
    bad_rows = scored_panel[:case_results].dup
    bad_rows[0..2] = bad_rows[0..2].map { |r| r.merge(subject_passed: false, protected_losses: 1) }
    allow(helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(helpers::SuccessorConfirmation, advance: nil, read: scored_panel.merge(case_results: bad_rows))
    )

    # RecoveryEvidenceReader authenticates even when the panel shows losses
    evidence = helpers::RecoveryEvidenceReader.authenticate(root: @root, artifact: recovery[:artifact])
    expect(evidence).not_to be_nil

    # Verdict freezes with no_win/regression
    verdict = helpers::TrialVerdict.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(verdict[:success]).to be(true)
    expect(verdict[:outcome]).to eq('no_win')
    expect(verdict[:retention_eligible]).to be(false)
    expect(verdict[:reason]).to eq('regression')

    # Decision maps to declined
    result = described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    expect(result[:decision]).to eq('declined')
    expect(result[:reason]).to eq('regression')
    expect(File).not_to exist(File.join(@root, 'retention-activation.json'))
  end

  # ── Gain reporting ──────────────────────────────────────────────

  it 'reports no gain when no decision exists' do
    expect(described_class.gain_reported?(root: @root)).to include(reported: false, reason: :no_decision)
  end

  # ── Read validation ─────────────────────────────────────────────

  it 'rejects a tampered decision file' do
    write_recovery!
    described_class.advance(root: @root, enrollment: enrollment, recovery: recovery)
    path = File.join(@root, 'retention-decision.json')
    File.chmod(0o644, path)
    File.write(path, File.read(path).sub('"retained"', '"declined"'))
    expect(described_class.read(root: @root)).to be_nil
  end
end
