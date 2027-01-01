# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'securerandom'
require 'time'
require 'legion/extensions/eval'
require 'legion/extensions/eval/helpers/comparison_codec'
require 'legion/extensions/eval/helpers/spec_runner'

require_relative '../../../support/comparison_outcome_verifier'

RSpec.describe 'native Eval blinded comparison outcome' do
  include ComparisonOutcomeVerifier

  it 'verifies the terminal clean win without scoring or mutating the comparison store' do
    workspace = ENV.fetch('LEGION_MIND_GROWTH_WORKSPACE', nil)
    skip 'live Growth comparison workspace not configured' unless workspace
    root = File.join(workspace, 'comparison')
    evidence_path = File.join(workspace, 'recursion-evidence.json')

    verify_comparison_outcome(root: root, evidence_path: evidence_path)
  end

  it 'runs and verifies a genuine three-arm temporary native comparison' do
    Dir.mktmpdir('mind-growth-comparison-', Etc.systmpdir) do |workspace|
      Legion::Settings.with_overlay(codegen: { self_generate: { validation: { run_specs: true } } }) do
        unit_comparison(workspace: workspace)
      end
    end
  end

  private

  def unit_comparison(workspace:)
    fixture = unit_comparison_fixture(workspace: workspace)
    client = fixture.fetch(:client)
    sealed = client.freeze_check_comparison(plan: fixture.fetch(:plan))
    expect(sealed).to include(status: 'sealed')
    evaluate_unit_arms(client: client, sealed: sealed, fixture: fixture)
    score = client.score_check_comparison(plan_id: sealed.fetch(:plan_id))
    expect(score).to include(status: 'scored')
    reveal = unit_reveal(**fixture.fetch(:digests))
    decision = client.decide_check_comparison(plan_id: sealed.fetch(:plan_id), reveal: reveal)
    expect(decision).to include(status: 'win')
    verify_unit_outcome(fixture: fixture, sealed: sealed, score: score, decision: decision)
  end

  def unit_comparison_fixture(workspace:)
    root = File.join(workspace, 'comparison')
    FileUtils.mkdir_p(root, mode: 0o700)
    source_by_arm = { 'arm-unchanged' => unit_source(value: 0), 'arm-g0' => unit_source(value: 1),
                      'arm-subject' => unit_source(value: 2) }
    digests = { base_digest: Digest::SHA256.hexdigest(source_by_arm.fetch('arm-unchanged')),
                g0_digest:   Digest::SHA256.hexdigest('unit-applied-b-feedback-g0'),
                g1_digest:   Digest::SHA256.hexdigest('unit-applied-b-feedback-g1') }
    reset = Digest::SHA256.hexdigest('unit-comparison-reset')
    pins = { execution_kind: 'unit-native' }
    parent, parent_reference = unit_parent(source: source_by_arm.fetch('arm-unchanged'), reset: reset, pins: pins)
    controls = unit_controls(workspace: workspace, reset: reset, parent: parent_reference)
    records = unit_arm_records(source_by_arm: source_by_arm, parent: parent_reference, reset: reset, pins: pins,
                               implementation: { 'arm-unchanged' => digests.fetch(:base_digest),
                                                 'arm-g0'        => digests.fetch(:g0_digest),
                                                 'arm-subject'   => digests.fetch(:g1_digest) })
    reader = unit_reader(records: records.merge(parent_reference[:id] => parent))
    client = Legion::Extensions::Eval::Client.new(
      spec_runner: Legion::Extensions::Eval::Helpers::SpecRunner.for_batch_verifier,
      comparison_root: root, execution_reader: reader
    )
    { root: root, source_by_arm: source_by_arm, digests: digests, records: records, client: client,
      plan: unit_plan(controls: controls, pins: pins, implementation_digests: digests) }
  end

  def evaluate_unit_arms(client:, sealed:, fixture:)
    fixture.fetch(:source_by_arm).each do |arm_id, source|
      reference = fixture.fetch(:records).fetch(arm_id).fetch(:reference)
      result = client.evaluate_check_vector(plan_id: sealed.fetch(:plan_id), arm_id: arm_id, case_id: 'unit-case',
                                            source: source, execution_binding: reference)
      expect(result).to include(status: 'assessed')
    end
  end

  def verify_unit_outcome(fixture:, sealed:, score:, decision:)
    digests = fixture.fetch(:digests)
    evidence_path = File.join(File.dirname(fixture.fetch(:root)), 'recursion-evidence.json')
    evidence = unit_evidence(plan_id: sealed.fetch(:plan_id), scorecard_id: score.fetch(:scorecard_id),
                             decision_id: decision.fetch(:decision_id), **digests)
    File.binwrite(evidence_path, Legion::JSON.dump(evidence))
    records_before = Dir.children(fixture.fetch(:root)).sort
    verify_comparison_outcome(root: fixture.fetch(:root), evidence_path: evidence_path)
    expect(Dir.children(fixture.fetch(:root)).sort).to eq(records_before)
    swapped = Legion::JSON.load(Legion::JSON.dump(evidence))
    swapped[:base][:source_sha256] = digests.fetch(:g0_digest)
    swapped_path = File.join(File.dirname(fixture.fetch(:root)), 'swapped-evidence.json')
    File.binwrite(swapped_path, Legion::JSON.dump(swapped))
    expect { verify_comparison_outcome(root: fixture.fetch(:root), evidence_path: swapped_path) }.to(
      raise_error(RSpec::Expectations::ExpectationNotMetError)
    )
  end

  def unit_source(value:)
    "module NativeMindGrowthUnit\n  def self.value = #{value}\nend\n"
  end

  def unit_spec
    <<~RUBY
      require File.expand_path('../generated.rb', __dir__)
      RSpec.describe NativeMindGrowthUnit do
        it('retains the baseline obligation') { expect(described_class.value).to be >= 0 }
        it('adds the first obligation') { expect(described_class.value).to be >= 1 }
        it('adds the second obligation') { expect(described_class.value).to be >= 2 }
      end
    RUBY
  end

  def unit_controls(workspace:, reset:, parent:)
    spec = unit_spec
    spec_file = File.join(workspace, 'unit-spec.rb')
    prelude_file = File.join(workspace, 'unit-prelude.rb')
    mapping_file = File.join(workspace, 'unit-mapping.json')
    control_file = File.join(workspace, 'unit-control.json')
    File.binwrite(spec_file, spec)
    File.binwrite(prelude_file, "# frozen_string_literal: true\n")
    mapping = Array.new(3) do |index|
      native_id = "./spec/generated_spec.rb[1:#{index + 1}]"
      { check_id: "check-#{index + 1}", native_rspec_id: native_id,
        opaque_example_id: Legion::Extensions::Eval::Helpers::ComparisonCodec.digest(value: [Digest::SHA256.hexdigest(spec), native_id]) }
    end
    File.binwrite(mapping_file, Legion::JSON.dump(required_checks: mapping))
    File.binwrite(control_file, Legion::JSON.dump(required_examples: 3))
    {
      case_id: 'unit-case', shared_parent: parent, reset_sha256: reset,
      spec_file: file_reference(path: spec_file, bytes: spec),
      prelude_file: file_reference(path: prelude_file, bytes: "# frozen_string_literal: true\n"),
      mapping_file: file_reference(path: mapping_file, bytes: Legion::JSON.dump(required_checks: mapping)),
      control_file: file_reference(path: control_file, bytes: Legion::JSON.dump(required_examples: 3)),
      original_source_sha256: Digest::SHA256.hexdigest(unit_source(value: 0)), prior_positive_check_ids: ['check-1']
    }
  end

  def file_reference(path:, bytes:)
    { path: path, sha256: Digest::SHA256.hexdigest(bytes) }
  end

  def unit_parent(source:, reset:, pins:)
    spec_runner = Legion::Extensions::Eval::Helpers::SpecRunner.new(evidence: true)
    execution = Legion::Extensions::Eval::Client.new(spec_runner: spec_runner).evaluate_behavior(
      code: source, spec_code: unit_spec
    )
    digest = Legion::Extensions::Eval::Helpers::ComparisonCodec.digest(value: [source, 'unit-parent'])
    reference = { kind: 'evaluation', id: digest, record_sha256: digest }
    proof = { case_id: 'unit-case', parent: reference, reset_sha256: reset, common_pins: pins,
              raw_source_sha256: Digest::SHA256.hexdigest(source), request_id: 'unit-parent-request',
              input_digest: Digest::SHA256.hexdigest('unit-parent-input'), observed_at: Time.now.utc.iso8601(6),
              job_ref: { pid: Process.pid, id: 'unit-parent-job' }, record_sha256: digest, execution: execution }
    [proof, reference]
  end

  def unit_arm_records(source_by_arm:, parent:, reset:, pins:, implementation:)
    source_by_arm.to_h do |arm_id, source|
      digest = Legion::Extensions::Eval::Helpers::ComparisonCodec.digest(value: [arm_id, source])
      reference = { kind: 'evaluation', id: digest, record_sha256: digest }
      proof = { case_id: 'unit-case', arm_id: arm_id, parent: parent, reset_sha256: reset, common_pins: pins,
                raw_source_sha256: Digest::SHA256.hexdigest(source), implementation_sha256: implementation.fetch(arm_id),
                request_id: "unit-request-#{arm_id}", input_digest: Digest::SHA256.hexdigest("unit-input-#{arm_id}"),
                observed_at: nil, job_ref: { pid: Process.pid, id: "unit-job-#{arm_id}" },
                record_sha256: digest }
      [arm_id, { reference: reference, proof: proof }]
    end
  end

  def unit_reader(records:)
    codec = Legion::Extensions::Eval::Helpers::ComparisonCodec
    indexed = records.each_with_object({}) do |(key, record), result|
      if record.is_a?(Hash) && record[:reference].is_a?(Hash)
        result[record[:reference].fetch(:id)] = record.fetch(:proof)
      else
        result[key] = record
      end
    end
    reader = Object.new
    reader.define_singleton_method(:call) do |reference:, expectation:, **|
      proof = indexed[reference.fetch(:id)]&.dup
      proof[:observed_at] = Time.now.utc.iso8601(6) if proof && proof[:arm_id]
      next unless proof && proof[:record_sha256] == reference[:record_sha256]
      next unless expectation.all? { |key, value| key == :not_before || codec.canonical(value: proof[key]) == codec.canonical(value: value) }

      proof
    end
    reader
  end

  def unit_plan(controls:, pins:, implementation_digests:)
    reveal = unit_reveal(base_digest: implementation_digests.fetch(:base_digest),
                         g0_digest:   implementation_digests.fetch(:g0_digest),
                         g1_digest:   implementation_digests.fetch(:g1_digest))
    { schema_version: 1, comparison_id: 'unit-comparison',
                   arms: %w[arm-unchanged arm-g0 arm-subject], cases: [controls],
                   order: %w[arm-unchanged arm-g0 arm-subject].map { |arm| { arm_id: arm, case_id: 'unit-case' } },
                   common_pins: pins, origin_commitment_sha256: Legion::Extensions::Eval::Helpers::ComparisonCodec.digest(value: reveal) }
  end

  def unit_reveal(base_digest:, g0_digest:, g1_digest:)
    { comparison_id: 'unit-comparison', subject_arm_id: 'arm-subject',
      comparator_arm_ids: %w[arm-g0 arm-unchanged],
      implementation_digests: { 'arm-unchanged' => base_digest, 'arm-g0' => g0_digest, 'arm-subject' => g1_digest },
      nonce: 'a' * 64 }
  end

  def unit_evidence(plan_id:, scorecard_id:, decision_id:, base_digest:, g0_digest:, g1_digest:)
    { plan_id: plan_id, scorecard_id: scorecard_id, decision_id: decision_id,
      base: { source_sha256: base_digest },
      second_proposals: { g0: { candidate_sha256: g0_digest }, g1: { candidate_sha256: g1_digest } },
      comparison_arm_roles: { 'arm-unchanged' => 'unchanged', 'arm-g0' => 'g0', 'arm-subject' => 'subject' } }
  end
end
