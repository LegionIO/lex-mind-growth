# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/trial_verdict'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::TrialVerdict do
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:enrollment) { { trial_id: 'unit-verdict', package_root: nil, package_sha256: nil } }
  let(:qualification_id) { 'e' * 64 }
  let(:subject_sha) { 'c' * 64 }
  let(:g0_sha) { 'd' * 64 }
  let(:base_sha) { 'f' * 64 }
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
      native_path:            { sealed_case_ids: %w[c07 c19 c31], min_case_lead: 1,
                     prior_positives_preserved: true, cold_invocation_on_win: true, recovery_drill_on_win: true },
      winner_confirmation:    { planned: true, additional_case_ids: (1..20).map { |i| "p#{i.to_s.rjust(2, '0')}" },
                             min_case_lead_per_control: 2, protected_losses_allowed: 0, blind_assignment: true },
      assistance_cost_bounds: { max_output_tokens: 65_536, max_revisions: 1 },
      decisions:              { retained_requires: %w[both_stages], decline_reasons: %w[margin_missed regression bounds_exceeded],
                   defer_reasons: %w[panel_unavailable_at_freeze incomplete_evidence execution_uncertain] } }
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
                         g0:        { reference: { kind: 'repair_generation', arm_id: 'arm-g0' }, sha256: g0_sha },
                         unchanged: { reference: { kind: 'unchanged', arm_id: 'arm-unchanged' }, sha256: base_sha } },
      native: { plan_id: Digest::SHA256.hexdigest('confirmation-plan'), scorecard_id: Digest::SHA256.hexdigest('confirmation-scorecard'),
                decision_id: Digest::SHA256.hexdigest('confirmation-decision'), status: 'win' },
      costs: { output_tokens: 1000, max_output_tokens: 500, max_revisions: 1, provider_calls: 20 } }
  end

  around do |example|
    Dir.mktmpdir('trial-verdict-') do |directory|
      @root = File.realpath(directory)
      example.run
    end
  end

  before do
    workspace = instance_double(Legion::Extensions::MindGrowth::Helpers::BuildWorkspace, resolve: { success: true, path: @root })
    allow(Legion::Extensions::MindGrowth::Helpers::BuildWorkspace).to receive(:new).and_return(workspace)
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment).to receive(:retention_materials)
      .with(enrollment: enrollment).and_return(materials)
    outcome = instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome, winner: winner)
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome).to receive(:new).with(root: @root).and_return(outcome)
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation).to receive(:new).with(root: @root).and_return(
      instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, read: scored_panel)
    )
  end

  it 'freezes a verdict with a scored panel that earns retention' do
    result = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(result).to include(success: true, status: :frozen, outcome: 'win', retention_eligible: true, reason: 'both_stages_verified')
    expect(result[:verdict_id]).to match(/\A[0-9a-f]{64}\z/)
    expect(result[:verdict_sha256]).to match(/\A[0-9a-f]{64}\z/)
    expect(File).to exist(result[:path])
  end

  it 'reads back the frozen verdict and revalidates native evidence' do
    frozen = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    verdict = described_class.read(root: @root, parent: parent, enrollment: enrollment)
    expect(verdict).to include(verdict_id: frozen[:verdict_id], outcome: 'win', retention_eligible: true)
    expect(verdict[:verdict_sha256]).to eq(frozen[:verdict_sha256])
  end

  it 'rejects a second freeze of the same verdict' do
    first = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(first[:success]).to be(true)
    second = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(second).to include(success: false, reason: :verdict_already_frozen)
  end

  it 'computes no_win when net gains are only 2 but losses are 3 (net negative)' do
    # 2 exclusive gains, 3 losses → net is -1 per control
    bad_rows = scored_panel[:case_results].dup
    bad_rows[0..2] = bad_rows[0..2].map { |r| r.merge(subject_passed: false, g0_passed: false, unchanged_passed: false, protected_losses: 1) }
    bad_rows[3..4] = bad_rows[3..4].map { |r| r.merge(subject_passed: true, g0_passed: false, unchanged_passed: false, protected_losses: 0) }
    bad_rows[5..19] = bad_rows[5..19].map { |r| r.merge(subject_passed: false, g0_passed: false, unchanged_passed: false, protected_losses: 0) }
    panel = scored_panel.merge(case_results: bad_rows)
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, read: panel)
    )
    result = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(result).to include(success: true, outcome: 'no_win', retention_eligible: false, reason: 'regression')
  end

  it 'computes no_win when assistance cost exceeds frozen bounds' do
    panel = scored_panel.merge(costs: { output_tokens: 70_000, max_output_tokens: 70_000, max_revisions: 1, provider_calls: 20 })
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, read: panel)
    )
    result = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(result).to include(success: true, outcome: 'no_win', retention_eligible: false, reason: 'bounds_exceeded')
  end

  it 'computes no_win when confirmation panel is unavailable but native outcome is win' do
    unavailable = { success: false, status: :unavailable, reason: :panel_unavailable_at_freeze, rule: rule, rule_pin: rule_pin }
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, read: unavailable)
    )
    result = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(result).to include(success: true, outcome: 'win', retention_eligible: false, reason: 'panel_unavailable_at_freeze')
  end

  it 'rejects when panel case IDs do not match the rule' do
    wrong_cases = scored_panel[:case_results].map.with_index { |r, i| r.merge(case_id: "wrong#{i}") }
    panel = scored_panel.merge(case_results: wrong_cases)
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, read: panel)
    )
    result = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(result).to include(success: false, reason: :native_evidence_unavailable)
  end

  it 'rejects when native winner is not promotable' do
    bad_winner = winner.merge(success: false, promotable: false, status: :loss)
    outcome = instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome, winner: bad_winner)
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome).to receive(:new).and_return(outcome)
    result = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(result).to include(success: false, reason: :native_evidence_unavailable)
  end

  it 'rejects when panel native IDs collide with original three-case IDs' do
    panel = scored_panel.merge(native: scored_panel[:native].merge(plan_id: winner[:plan_id]))
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, read: panel)
    )
    result = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(result).to include(success: false, reason: :native_evidence_unavailable)
  end

  it 'rejects when subject implementation does not match winner' do
    panel = scored_panel.merge(implementations: scored_panel[:implementations].merge(
      subject: { reference: winner_reference, sha256: '0' * 64 }
    ))
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, read: panel)
    )
    result = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(result).to include(success: false, reason: :native_evidence_unavailable)
  end

  it 'rejects duplicate case IDs in panel rows' do
    duped = scored_panel[:case_results].dup
    duped[0] = duped[1].dup
    panel = scored_panel.merge(case_results: duped)
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, read: panel)
    )
    result = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(result).to include(success: false, reason: :native_evidence_unavailable)
  end

  it 'rejects negative cost fields' do
    panel = scored_panel.merge(costs: { output_tokens: -1, max_output_tokens: 500, max_revisions: 1, provider_calls: 20 })
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, read: panel)
    )
    result = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(result).to include(success: true, outcome: 'no_win', retention_eligible: false, reason: 'incomplete_evidence')
  end

  it 'rejects missing cost fields' do
    panel = scored_panel.merge(costs: { output_tokens: 100 })
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, read: panel)
    )
    result = described_class.freeze!(root: @root, parent: parent, enrollment: enrollment)
    expect(result).to include(success: true, outcome: 'no_win', retention_eligible: false, reason: 'incomplete_evidence')
  end

  it 'rejects malformed native digests rather than normalizing them' do
    panel = scored_panel.merge(native: scored_panel[:native].merge(plan_id: 'A' * 64))
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation).to receive(:new).and_return(
      instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, read: panel)
    )
    expect(described_class.freeze!(root: @root, parent: parent, enrollment: enrollment))
      .to include(success: false, reason: :native_evidence_unavailable)
  end
end
