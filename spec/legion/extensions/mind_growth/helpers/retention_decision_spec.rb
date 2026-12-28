# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'fileutils'
require 'legion/extensions/mind_growth/helpers/retention_decision'
require 'legion/extensions/mind_growth/helpers/trial_verdict'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::RetentionDecision do
  let(:rule_digest) { described_class.rule[:rule_digest] }
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:subject_sha) { 'c' * 64 }
  let(:route) { { provider: 'vllm', instance: 'helios-0001', model: 'gemma-4-31b-it' } }
  let(:limits) { { output_tokens: 65_536, max_revisions: 1 } }
  let(:native_cases) do
    [
      { case_id: 'c07', subject_passed: true, stronger_control_passed: false, prior_positives_preserved: true },
      { case_id: 'c19', subject_passed: true, stronger_control_passed: true, prior_positives_preserved: true },
      { case_id: 'c31', subject_passed: true, stronger_control_passed: true, prior_positives_preserved: true }
    ]
  end

  around do |example|
    Dir.mktmpdir('retention-decision-') do |directory|
      @root = directory
      example.run
    end
  end

  def freeze_verdict!(**overrides)
    Legion::Extensions::MindGrowth::Helpers::TrialVerdict.freeze!(
      root: @root, rule_digest: rule_digest, parent: parent,
      subject_implementation_sha256: subject_sha, control_implementation_sha256: 'd' * 64,
      case_results: native_cases, route: route, limits: limits, **overrides
    )
  end

  def write_recovery_state!
    path = File.join(@root, 'successor-recovery.json')
    File.write(path, Legion::JSON.dump(status: 'recovered', terminal: true))
  end

  it 'loads the frozen retention rule with a stable digest' do
    result = described_class.rule
    expect(result).to include(success: true)
    expect(result[:rule_digest]).to match(/\A[0-9a-f]{64}\z/)
    expect(result[:rule][:schema_version]).to eq(1)
  end

  it 'records a deferred decision without a verdict' do
    result = described_class.record(
      root: @root, decision: 'deferred', reason: 'incomplete_evidence',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits
    )
    expect(result).to include(success: true, status: :recorded, decision: 'deferred')
  end

  it 'records a declined decision on a no_win verdict' do
    no_lead = native_cases.map { |row| row.merge(stronger_control_passed: true) }
    verdict = freeze_verdict!(case_results: no_lead)
    expect(verdict[:outcome]).to eq('no_win')

    result = described_class.record(
      root: @root, decision: 'declined', reason: 'margin_missed',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits, verdict_sha256: verdict[:verdict_sha256]
    )
    expect(result).to include(success: true, status: :recorded, decision: 'declined')
  end

  it 'rejects retained when the verdict is a no_win' do
    no_lead = native_cases.map { |row| row.merge(stronger_control_passed: true) }
    verdict = freeze_verdict!(case_results: no_lead)

    result = described_class.record(
      root: @root, decision: 'retained', reason: 'both_stages_verified',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits, verdict_sha256: verdict[:verdict_sha256],
      approval_ref: 'x', cold_execution_ref: 'y', recovery_ref: 'successor-recovery.json'
    )
    expect(result).to include(success: false, reason: :retention_requires_win)
  end

  it 'rejects retained when the winner panel is missing' do
    verdict = freeze_verdict!
    write_recovery_state!

    result = described_class.record(
      root: @root, decision: 'retained', reason: 'both_stages_verified',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits, verdict_sha256: verdict[:verdict_sha256],
      approval_ref: 'x', cold_execution_ref: 'y', recovery_ref: 'successor-recovery.json'
    )
    expect(result).to include(success: false, reason: :retention_requires_both_stages)
  end

  it 'rejects a second decision for the same trial' do
    described_class.record(
      root: @root, decision: 'deferred', reason: 'incomplete_evidence',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits
    )
    second = described_class.record(
      root: @root, decision: 'deferred', reason: 'incomplete_evidence',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits
    )
    expect(second).to include(success: false, reason: :decision_already_recorded)
  end

  it 'rejects a decision bound to a tampered verdict' do
    verdict = freeze_verdict!
    path = File.join(@root, 'trial-verdict.json')
    File.write(path, File.read(path).sub('"win"', '"no_win"'))

    result = described_class.record(
      root: @root, decision: 'deferred', reason: 'incomplete_evidence',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits, verdict_sha256: verdict[:verdict_sha256]
    )
    expect(result).to include(success: false, reason: :verdict_altered)
  end

  it 'rejects a decision with a mismatched parent' do
    verdict = freeze_verdict!
    other_parent = parent.merge(id: 'e' * 64)

    result = described_class.record(
      root: @root, decision: 'deferred', reason: 'incomplete_evidence',
      parent: other_parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits, verdict_sha256: verdict[:verdict_sha256]
    )
    expect(result).to include(success: false, reason: :parent_mismatch)
  end

  it 'reports gain_reported? false when no decision exists' do
    result = described_class.gain_reported?(root: @root)
    expect(result).to include(reported: false, reason: :no_decision)
  end

  # ── Package sealed cases ──────────────────────────────────────────

  it 'loads the default package case IDs with sealed digests' do
    result = described_class.package_cases
    expect(result).to include(success: true)
    expect(result[:case_ids]).to eq(%w[c07 c19 c31])
    expect(result[:sealed].keys).to match_array(%w[c07 c19 c31])
    result[:sealed].each_value { |v| expect(v).to match(/\A[0-9a-f]{64}\z/) }
  end

  it 'loads the v2 package case IDs which are disjoint from the default set' do
    v2 = File.join(Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::CONTROLS,
                   'growth-v2-709fbb0e391b39d4', 'manifest.json')
    result = described_class.package_cases(manifest_path: v2)
    expect(result).to include(success: true)
    expect(result[:case_ids]).to eq(%w[c45 c52 c68])

    default = described_class.package_cases
    expect(result[:case_ids] & default[:case_ids]).to be_empty
  end

  it 'rejects a nonexistent package manifest' do
    result = described_class.package_cases(manifest_path: '/tmp/does-not-exist.json')
    expect(result).to include(success: false, reason: :package_manifest_unavailable)
  end

  # ── Evidence-driven retained ──────────────────────────────────────

  let(:panel) do
    { status:       'scored',
      case_results: (1..20).map do |i|
        { case_id: "p#{i.to_s.rjust(2, '0')}", subject_passed: true,
          g0_passed: i <= 18, unchanged_passed: i <= 18, protected_losses: 0 }
      end }
  end

  def freeze_win_with_panel!
    freeze_verdict!(winner_panel: panel)
  end

  def write_recovery_state!
    path = File.join(@root, 'successor-recovery.json')
    File.write(path, Legion::JSON.dump(status: 'recovered', terminal: true))
  end

  it 'records a retained decision with full evidence' do
    verdict = freeze_win_with_panel!
    write_recovery_state!
    result = described_class.record(
      root: @root, decision: 'retained', reason: 'both_stages_verified',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits, verdict_sha256: verdict[:verdict_sha256],
      approval_ref: 'x', cold_execution_ref: 'y', recovery_ref: 'successor-recovery.json'
    )
    expect(result).to include(success: true, status: :recorded, decision: 'retained')
  end

  it 'rejects retained when verdict case IDs do not match the selected package' do
    verdict = freeze_win_with_panel!
    write_recovery_state!
    v2 = File.join(Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::CONTROLS,
                   'growth-v2-709fbb0e391b39d4', 'manifest.json')
    result = described_class.record(
      root: @root, decision: 'retained', reason: 'both_stages_verified',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits, verdict_sha256: verdict[:verdict_sha256],
      approval_ref: 'x', cold_execution_ref: 'y', recovery_ref: 'successor-recovery.json',
      package_manifest_path: v2
    )
    expect(result).to include(success: false, reason: :case_mapping_mismatch)
  end

  # ── Deferred tightening ──────────────────────────────────────────

  it 'records deferred panel_unavailable_at_freeze with a win verdict and no panel' do
    verdict = freeze_verdict!
    expect(verdict[:outcome]).to eq('win')
    result = described_class.record(
      root: @root, decision: 'deferred', reason: 'panel_unavailable_at_freeze',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits, verdict_sha256: verdict[:verdict_sha256]
    )
    expect(result).to include(success: true, decision: 'deferred')
  end

  it 'rejects deferred panel_unavailable_at_freeze when a panel exists' do
    verdict = freeze_win_with_panel!
    result = described_class.record(
      root: @root, decision: 'deferred', reason: 'panel_unavailable_at_freeze',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits, verdict_sha256: verdict[:verdict_sha256]
    )
    expect(result).to include(success: false, reason: :defer_requires_missing_panel)
  end

  it 'rejects deferred panel_unavailable_at_freeze without a verdict' do
    result = described_class.record(
      root: @root, decision: 'deferred', reason: 'panel_unavailable_at_freeze',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits
    )
    expect(result).to include(success: false, reason: :defer_requires_verdict)
  end

  # ── Confirm use with invocation evidence ─────────────────────────

  it 'confirms use when the invocation artifact references the retained generation' do
    verdict = freeze_win_with_panel!
    write_recovery_state!
    described_class.record(
      root: @root, decision: 'retained', reason: 'both_stages_verified',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits, verdict_sha256: verdict[:verdict_sha256],
      approval_ref: 'x', cold_execution_ref: 'y', recovery_ref: 'successor-recovery.json'
    )

    gen_id = 'f' * 64
    activation_receipt = {
      success: true, status: :activated, decision: 'retained',
      generation_id: gen_id, selection_id: 'e' * 64,
      manifest_sha256: 'a' * 64, activated_at: Time.now.utc.iso8601
    }
    File.open(File.join(@root, 'retention-activation.json'), 'wx', 0o600) do |f|
      f.write(Legion::JSON.dump(activation_receipt))
    end

    invocation_name = 'successor-invocation-test.json'
    invocation_data = { reference: { generation_id: gen_id }, input_sha256: '0' * 64 }
    File.write(File.join(@root, invocation_name), Legion::JSON.dump(invocation_data))
    invocation_sha = Digest::SHA256.file(File.join(@root, invocation_name)).hexdigest

    result = described_class.confirm_use(root: @root, next_repair: {
                                           generation_id: '1' * 64, parent_generation_id: gen_id,
      invocation: invocation_name, invocation_sha256: invocation_sha
                                         })
    expect(result).to include(success: true, status: 'confirmed', retained_generation_id: gen_id)
  end

  it 'rejects confirm_use when invocation fields are missing' do
    verdict = freeze_win_with_panel!
    write_recovery_state!
    described_class.record(
      root: @root, decision: 'retained', reason: 'both_stages_verified',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits, verdict_sha256: verdict[:verdict_sha256],
      approval_ref: 'x', cold_execution_ref: 'y', recovery_ref: 'successor-recovery.json'
    )
    gen_id = 'f' * 64
    File.open(File.join(@root, 'retention-activation.json'), 'wx', 0o600) do |f|
      f.write(Legion::JSON.dump(success: true, status: :activated, decision: 'retained',
                                generation_id: gen_id, selection_id: 'e' * 64,
                                manifest_sha256: 'a' * 64, activated_at: Time.now.utc.iso8601))
    end

    result = described_class.confirm_use(root: @root, next_repair: {
                                           generation_id: '1' * 64, parent_generation_id: gen_id
                                         })
    expect(result).to include(success: false, reason: :use_invocation_missing)
  end

  it 'rejects confirm_use when invocation references a different generation' do
    verdict = freeze_win_with_panel!
    write_recovery_state!
    described_class.record(
      root: @root, decision: 'retained', reason: 'both_stages_verified',
      parent: parent, subject_implementation_sha256: subject_sha,
      route: route, limits: limits, verdict_sha256: verdict[:verdict_sha256],
      approval_ref: 'x', cold_execution_ref: 'y', recovery_ref: 'successor-recovery.json'
    )
    gen_id = 'f' * 64
    File.open(File.join(@root, 'retention-activation.json'), 'wx', 0o600) do |f|
      f.write(Legion::JSON.dump(success: true, status: :activated, decision: 'retained',
                                generation_id: gen_id, selection_id: 'e' * 64,
                                manifest_sha256: 'a' * 64, activated_at: Time.now.utc.iso8601))
    end

    invocation_name = 'successor-invocation-wrong.json'
    invocation_data = { reference: { generation_id: '2' * 64 }, input_sha256: '0' * 64 }
    File.write(File.join(@root, invocation_name), Legion::JSON.dump(invocation_data))
    invocation_sha = Digest::SHA256.file(File.join(@root, invocation_name)).hexdigest

    result = described_class.confirm_use(root: @root, next_repair: {
                                           generation_id: '1' * 64, parent_generation_id: gen_id,
      invocation: invocation_name, invocation_sha256: invocation_sha
                                         })
    expect(result).to include(success: false, reason: :use_invocation_unverified)
  end
end
