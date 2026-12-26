# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::RevisionFeedback do
  subject(:reader) { Legion::Extensions::MindGrowth::Helpers::Canary.new(fixture_measurements: observation_class.new(evidence_id)) }

  let(:observation_class) { stub_const('Legion::Extensions::Eval::Helpers::InterfaceEvidence', Struct.new(:id)) }
  let(:evidence_id) { '1' * 64 }
  let(:scope) { { source: 'operator', comparison: 'static_public_interface', feedback_id: evidence_id } }
  let(:detail) do
    { source: 'trusted_host_control', measured: true, criterion: 'public_interface', control: 'rows_written',
      attempted_operation: 'publish', expected_count: 4, observed_count: 19 }
  end
  let(:grade) do
    { case_id: '2' * 64, candidate_id: '3' * 64, control_id: '4' * 64,
      assessment_status: :failed, failed_checks: [:public_interface], executed: false }
  end
  let(:observed) { { evidence_id: evidence_id, observation: detail } }
  let(:report) { { verified: true, executed: false, counterexample: observed } }
  let(:request) { { failed_checks: ['public_interface'], objective: 'Preserve the caller' } }
  let(:limits) { { input_bytes: 8192, output_bytes: 8192, max_revisions: 1 } }

  before do
    reader.instance_variable_set(:@scope, scope)
    reader.instance_variable_set(:@decision, {})
    reader.instance_variable_set(:@location, { path: 'caller.rb', line: 2 })
    reader.instance_variable_set(:@public_interface, { method: String.public_instance_method(:empty?) })
    reader.instance_variable_set(:@limits, limits)
    observation_class.define_singleton_method(:valid?) { |observation:, failures:| observation.is_a?(Hash) && failures.any? }
    reader.send(:approve_feedback)
  end

  def restore(row)
    record = Legion::JSON.load(Legion::JSON.dump(row))
    reader.instance_variable_set(:@direct_record, record)
    reader.instance_variable_set(:@direct_grade, Digest::SHA256.hexdigest(Legion::JSON.dump(record)))
    reader.send(:restore_feedback)
  end

  it 'fits an extra observation only on an authorized revision and retains the parent binding' do
    expect(reader.send(:feedback_review?)).to be_truthy
    reader.send(:attach_feedback, row: grade, report: report)
    expect(restore(grade)).to eq(detail)
    expect(reader.send(:feedback_input, context: request)).to eq(Legion::JSON.dump(request))
    reader.instance_variable_set(:@parent, grade)
    expect(reader.send(:feedback_review?)).to be_falsey
    expanded = reader.send(:feedback_input, context: request)
    expect(Legion::JSON.load(expanded)).to eq(request.merge(counterexample: detail))
    expect(expanded).not_to include(evidence_id, grade[:control_id], grade[:candidate_id])
    digest = reader.instance_variable_get(:@direct_grade)
    expect(reader.send(:feedback_link?, saved: { feedback_digest: digest }, admission: { feedback_digest: digest })).to be_truthy
    expect(reader.send(:feedback_link?, saved: { feedback_digest: digest }, admission: {})).to be(false)
  end

  it 'leaves the original bytes untouched when the detail does not fit' do
    reader.send(:attach_feedback, row: grade, report: report)
    expect(restore(grade)).to eq(detail)
    reader.instance_variable_set(:@parent, grade)
    limits[:input_bytes] = Legion::JSON.dump(request).bytesize
    expect(reader.send(:feedback_input, context: request)).to eq(Legion::JSON.dump(request))
    expect(reader.instance_variable_get(:@feedback_digest)).to be_nil
    limits[:output_bytes] = 1
    plain = grade.except(:feedback)
    reader.send(:attach_feedback, row: plain, report: report)
    expect(plain).not_to have_key(:feedback)
  end

  it 'rejects changed controls, grades and observations after serialization' do
    reader.send(:attach_feedback, row: grade, report: report)
    expect(restore(grade.merge(control_id: '5' * 64))).to be(false)
    expect(restore(grade.merge(candidate_id: '6' * 64))).to be(false)
    expect(restore(grade.merge(failed_checks: [:call_preserved]))).to be(false)
    expect(restore(grade.merge(feedback: grade[:feedback].merge(observation: detail.merge(observed_count: 1))))).to be(false)
  end

  it 'does not obtain eligibility from supplied scope or an unverified comparison' do
    [scope.merge(source: 'github'), scope.merge(source: 'synapse'), scope.merge(comparison: 'static_fixture_checks'),
     scope.merge(feedback_id: 'invalid')].each do |other|
      reader.instance_variable_set(:@scope, other)
      expect(reader.send(:approve_feedback)).to be(false)
    end
    [report.merge(verified: false), report.merge(executed: true), report.merge(counterexample: observed.merge(evidence_id: '7' * 64))].each do |result|
      reader.send(:attach_feedback, row: grade, report: result)
      expect(grade).not_to have_key(:feedback)
    end
    limits[:max_revisions] = 0
    expect(reader.send(:feedback_review?)).to be_falsey
  end

  it 'holds an oversized measured correction at the existing input limit without removing the evidence' do
    scope[:comparison] = 'measured_public_interface'
    reader.send(:attach_feedback, row: grade, report: report)
    expect(restore(grade)).to eq(detail)
    reader.instance_variable_set(:@parent, grade)
    limits[:input_bytes] = Legion::JSON.dump(request).bytesize
    input = reader.send(:feedback_input, context: request)
    expect(input.bytesize).to be > limits[:input_bytes]
    expect(Legion::JSON.load(input)[:counterexample]).to eq(detail)
    expect(reader.instance_variable_get(:@feedback_digest)).to be_nil
    expect(reader.send(:feedback_link?, saved: {}, admission: {})).to be(false)
  end

  it 'requires a real opt-in and both optional measurement checks' do
    scope[:comparison] = 'measured_public_interface'
    scope[:location] = { path: 'caller.rb', line: 2 }
    limits[:max_recovery_attempts] = 0
    expect(reader.send(:valid_measurement_scope?)).to be(true)
    scope[:retain_checks] = true
    expect(reader.send(:valid_measurement_scope?)).to be(false)
    observation_class.define_singleton_method(:valid_measures?) { |**| true }
    observation_class.define_singleton_method(:measure_changes) { |**| {} }
    expect(reader.send(:valid_measurement_scope?)).to be(true)
    scope[:retain_checks] = 'true'
    expect(reader.send(:valid_measurement_scope?)).to be(false)
    scope.merge!(comparison: 'static_public_interface', retain_checks: true)
    expect(reader.send(:valid_measurement_scope?)).to be(false)
  end

  it 'never shortens retention facts to fit the prior one-observation budget' do
    scope.merge!(comparison: 'measured_public_interface', retain_checks: true)
    row = grade.merge(measures: { evidence_id: evidence_id, retain: { attempts: 2 }, repair: { count: { expected: 4, observed: 19 } } })
    reader.send(:attach_feedback, row: row, report: report)
    expect(restore(row)).to eq(detail)
    reader.instance_variable_set(:@parent, grade)
    limits[:input_bytes] = Legion::JSON.dump(request.merge(counterexample: detail)).bytesize
    full = reader.send(:feedback_input, context: request)
    expect(full.bytesize).to be > limits[:input_bytes]
    expect(Legion::JSON.load(full)).to include(retain: row[:measures][:retain], repair: row[:measures][:repair])
    expect(full).not_to include(evidence_id, grade[:candidate_id], grade[:control_id])
    expect(reader.instance_variable_get(:@feedback_digest)).to be_nil
  end

  it 'does not project an observation declined by the Eval contract' do
    expect(observation_class).to receive(:valid?).with(observation: detail, failures: [:public_interface]).and_return(false)
    reader.send(:attach_feedback, row: grade, report: report)
    expect(grade).not_to have_key(:feedback)
  end
end
