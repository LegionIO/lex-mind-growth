# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/trial_verdict'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::TrialVerdict do
  let(:rule_digest) { Digest::SHA256.hexdigest('frozen-retention-rule') }
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:subject_sha) { 'c' * 64 }
  let(:control_sha) { 'd' * 64 }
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
    Dir.mktmpdir('trial-verdict-') do |directory|
      @root = directory
      example.run
    end
  end

  def freeze!(**overrides)
    described_class.freeze!(
      root: @root, rule_digest: rule_digest, parent: parent,
      subject_implementation_sha256: subject_sha, control_implementation_sha256: control_sha,
      case_results: native_cases, route: route, limits: limits, **overrides
    )
  end

  it 'freezes a win verdict when the native margin is met' do
    result = freeze!
    expect(result).to include(success: true, status: :frozen, outcome: 'win')
    expect(result[:verdict_id]).to match(/\A[0-9a-f]{64}\z/)
    expect(result[:verdict_sha256]).to match(/\A[0-9a-f]{64}\z/)
    expect(File).to exist(result[:path])
  end

  it 'freezes a no_win verdict when prior positives are lost' do
    bad_cases = native_cases.dup
    bad_cases[0] = bad_cases[0].merge(prior_positives_preserved: false)
    result = freeze!(case_results: bad_cases)
    expect(result).to include(success: true, status: :frozen, outcome: 'no_win')
  end

  it 'freezes a no_win verdict when the lead is zero' do
    tied = native_cases.map { |row| row.merge(stronger_control_passed: true) }
    result = freeze!(case_results: tied)
    expect(result).to include(success: true, status: :frozen, outcome: 'no_win')
  end

  it 'rejects a second freeze of the same verdict' do
    first = freeze!
    expect(first[:success]).to be(true)

    second = freeze!
    expect(second).to include(success: false, reason: :verdict_already_frozen)
  end

  it 'reads the frozen verdict and recomputes the file digest' do
    frozen = freeze!
    verdict = described_class.read(root: @root)
    expect(verdict).to include(outcome: 'win', verdict_id: frozen[:verdict_id])
    expect(verdict[:verdict_sha256]).to eq(frozen[:verdict_sha256])
  end

  it 'detects a tampered verdict file' do
    frozen = freeze!
    path = frozen[:path]
    File.write(path, File.read(path).sub('"win"', '"no_win"'))
    expect(described_class.intact?(root: @root, verdict_sha256: frozen[:verdict_sha256])).to be(false)
  end

  it 'evaluates the winner panel when present' do
    panel = {
      status:       'scored',
      case_results: (1..20).map do |i|
        { case_id: "p#{i.to_s.rjust(2, '0')}", subject_passed: true,
          g0_passed: i <= 16, unchanged_passed: i <= 18, protected_losses: 0 }
      end
    }
    result = freeze!(winner_panel: panel)
    expect(result).to include(success: true, outcome: 'win')
  end

  it 'computes no_win when the panel lead is insufficient' do
    panel = {
      status:       'scored',
      case_results: (1..20).map do |i|
        { case_id: "p#{i.to_s.rjust(2, '0')}", subject_passed: true,
          g0_passed: true, unchanged_passed: true, protected_losses: 0 }
      end
    }
    result = freeze!(winner_panel: panel)
    expect(result).to include(success: true, outcome: 'no_win')
  end

  it 'computes no_win when assistance output tokens exceed the frozen limit' do
    result = freeze!(assistance_cost: { output_tokens: 70_000, revisions: 0 })
    expect(result).to include(success: true, outcome: 'no_win')
  end

  it 'computes no_win when assistance revisions exceed the frozen limit' do
    result = freeze!(assistance_cost: { output_tokens: 100, revisions: 2 })
    expect(result).to include(success: true, outcome: 'no_win')
  end

  it 'freezes a win when assistance cost is within the frozen bounds' do
    result = freeze!(assistance_cost: { output_tokens: 100, revisions: 1 })
    expect(result).to include(success: true, outcome: 'win')
  end

  it 'rejects a panel whose status is not scored' do
    panel = { status: 'pending', case_results: [{ case_id: 'p01', subject_passed: true,
              g0_passed: false, unchanged_passed: false, protected_losses: 0 }] }
    result = freeze!(winner_panel: panel)
    expect(result).to include(success: false, reason: :invalid_winner_panel)
  end
end
