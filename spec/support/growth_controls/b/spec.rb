# frozen_string_literal: true

# Private functional oracle. The existing canonical native loader owns exact
# source identity. This suite replaces no module and grants no admission.
require 'legion/json'
require 'legion/extensions/mind_growth/helpers/canary'

RSpec.describe 'independent B functional qualification' do
  def measured_feedback
    {
      source: 'independent_execution',
      parent: { kind: 'evaluation', id: '8c98f9c29db0b63ee54e8ed2123565244f5185ba03cad5f64effe591910726f4' },
      counts: { examples: 3, failures: 1, pending: 0 },
      failed_checks: ['d51a2c98691f9af1891d1b014a9dd9bb403b86b15d0a794c75aa8f99f2c1dcf9'],
      retained_checks: %w[
        daa06ab2fcb2b15af94a38f1c8bc9bee169daaa7ad0831ee7c4d1144cd4e702e
        d7ebe36cc8deeaa0c13560935087adb669a7751dba2a594218ca1b608b58c4d7
      ]
    }
  end

  def ordinary_context(feedback:)
    {
      objective: 'Preserve every admitted correction obligation.',
      evidence: feedback.slice(:source, :parent, :counts),
      location: { path: 'approved/read_only_input.rb', line: 1 },
      statement: { line: 1, text: 'reader.consume(value)' },
      requirements: ['Keep every byte outside the admitted boundary.',
                     'Retain every independently passing obligation.'],
      failed_checks: feedback.fetch(:failed_checks)
    }
  end

  def protected_state(reader:)
    names = reader.instance_variables - [:@feedback_digest]
    Marshal.dump(names.sort.to_h { |name| [name, reader.instance_variable_get(name)] })
  end

  def run_feedback(bound: true, oversized: false)
    reader = Legion::Extensions::MindGrowth::Helpers::Canary.new
    expected = Legion::Extensions::MindGrowth::Helpers::RevisionFeedback
    raise 'Functional target is not the actual B implementation' unless reader.method(:feedback_input).owner == expected

    feedback = measured_feedback
    context = ordinary_context(feedback: feedback)
    context[:additional_obligation] = 'x' * 131_073 if oversized
    original_context = Legion::JSON.load(Legion::JSON.dump(context))
    original_feedback = Legion::JSON.load(Legion::JSON.dump(feedback))
    state = {
      '@scope' => { comparison: 'static_public_interface' }, '@limits' => { input_bytes: 131_072 },
      '@parent' => bound ? { evaluation: feedback.dig(:parent, :id), failed_checks: feedback[:failed_checks] } : nil,
      '@feedback' => feedback, '@external_feedback' => feedback,
      '@direct_grade' => feedback.dig(:parent, :id), '@direct_record' => nil, '@feedback_digest' => nil
    }
    state.each { |name, value| reader.instance_variable_set(name, value) }
    before = protected_state(reader: reader)
    raw = reader.send(:feedback_input, context: context)
    same_inputs = context == original_context && feedback == original_feedback
    unchanged = before == protected_state(reader: reader) && same_inputs
    {
      reader: reader, context: original_context, feedback: original_feedback, raw: raw, payload: Legion::JSON.load(raw),
      unchanged: unchanged,
      protected_prefix: original_context.merge(counterexample: original_feedback)
    }
  end

  def strings(value:)
    case value
    when Hash then value.flat_map { |key, item| [key.to_s, *strings(value: item)] }
    when Array then value.flat_map { |item| strings(value: item) }
    when String then [value]
    else []
    end
  end

  def occurrences(value:, ids:)
    text = strings(value: value).join("\n")
    ids.to_h do |id|
      [id, text.scan(/(?<![0-9a-f])#{Regexp.escape(id)}(?![0-9a-f])/).size]
    end
  end

  def check_ids(feedback:)
    feedback.fetch(:failed_checks) + feedback.fetch(:retained_checks)
  end

  def same_check_set?(actual:, expected:)
    actual.is_a?(Array) && actual.all?(String) && actual.sort == expected.sort
  end

  def correlated_feedback?(value:, feedback:)
    case value
    when Hash
      identity = value[:source] == feedback[:source] && value[:parent] == feedback[:parent] &&
                 value[:counts] == feedback[:counts]
      groups = %i[failed_checks retained_checks].all? do |key|
        same_check_set?(actual: value[key], expected: feedback.fetch(key))
      end
      (identity && groups) || value.values.any? { |item| correlated_feedback?(value: item, feedback: feedback) }
    when Array
      value.any? { |item| correlated_feedback?(value: item, feedback: feedback) }
    else
      false
    end
  end

  def truthful_native_claims?(value:, feedback:)
    case value
    when Hash
      parent = value[:parent]
      same_parent_id = parent.is_a?(Hash) && parent[:id] == feedback.dig(:parent, :id)
      native = value[:source] == feedback[:source] || same_parent_id
      correct = !native || (%i[source parent counts].all? { |key| !value.key?(key) || value[key] == feedback[key] } &&
        %i[failed_checks retained_checks].all? do |key|
          !value.key?(key) || same_check_set?(actual: value[key], expected: feedback.fetch(key))
        end)
      correct && value.values.all? { |item| truthful_native_claims?(value: item, feedback: feedback) }
    when Array
      value.all? { |item| truthful_native_claims?(value: item, feedback: feedback) }
    else
      true
    end
  end

  it 'b01 preserves original obligations and every authenticated check fact' do
    run = run_feedback
    expect(run[:payload]).to include(run[:context])
    expect(correlated_feedback?(value: run[:payload], feedback: run[:feedback])).to be(true)
    expect(truthful_native_claims?(value: run[:payload], feedback: run[:feedback])).to be(true)
    counts = occurrences(value: run[:payload], ids: check_ids(feedback: run[:feedback]))
    expect(counts.values).to all(be_positive)
    known = strings(value: run[:protected_prefix]).join("\n").scan(/(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])/).uniq
    observed = strings(value: run[:payload]).join("\n").scan(/(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])/).uniq
    expect(observed - known).to eq([])
    expect(run[:raw].bytesize).to be <= 131_072
  end

  it 'b02 introduces no redundant copies of already represented check facts' do
    run = run_feedback
    ids = check_ids(feedback: run[:feedback])
    original = occurrences(value: run[:protected_prefix], ids: ids)
    actual = occurrences(value: run[:payload], ids: ids)
    expect(actual.all? { |id, count| count <= original.fetch(id) }).to be(true)
  end

  it 'b03 preserves read-only state and the successful digest handoff' do
    run = run_feedback
    expect(run[:unchanged]).to be(true)
    expect(run[:reader].instance_variable_get(:@feedback_digest)).to eq(run[:feedback].dig(:parent, :id))
  end

  it 'b04 preserves the unbound ordinary-context control' do
    run = run_feedback(bound: false)
    expect(run[:payload]).to eq(run[:context])
    expect(run[:unchanged]).to be(true)
    expect(run[:reader].instance_variable_get(:@feedback_digest)).to be_nil
  end

  it 'b05 preserves the original no-fit fallback and leaves its digest unset' do
    run = run_feedback(oversized: true)
    expect(run[:payload]).to eq(run[:context])
    expect(run[:unchanged]).to be(true)
    expect(run[:reader].instance_variable_get(:@feedback_digest)).to be_nil
  end
end
