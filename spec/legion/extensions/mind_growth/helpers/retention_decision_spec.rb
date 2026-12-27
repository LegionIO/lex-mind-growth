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
end
