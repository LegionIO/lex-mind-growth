# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/feedback_first_comparison_input'
require 'legion/extensions/mind_growth/helpers/comparison_input'
require 'legion/extensions/mind_growth/helpers/permitted_local_context'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::FeedbackFirstComparisonInput do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:parent_hash) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:selected) do
    { worker_id: 'selected', generation_id: 'c' * 64, selection_id: 'd' * 64, manifest_sha256: 'e' * 64 }
  end
  let(:request) { { mode: 'baseline', path: 'target.rb', run_id: 'derived', selected_baseline: selected } }
  let(:source) do
    "module Example\n  def transform(input)\n    item = input.strip\n    item.size\n  end\nend\n"
  end
  let(:scope) do
    { path: 'target.rb', source_sha256: sha(source), task: 'Preserve input',
      statements: [{ method: 'transform', line: 4, sha256: sha('item.size') }],
      local_context: { span: { first_line: 2, last_line: 5 }, structural_symbol_keys: true } }
  end
  let(:inputs) do
    { g0: { statement: 'item.size', retained_checks: %w[one two] },
      g1: { statement: 'item.size', retained_checks: %w[one two], context: ['item = input.strip'] } }
  end

  def sha(text) = Digest::SHA256.hexdigest(text)

  def proof
    parent_hash.merge(
      request: request,
      repair:  { provider: 'local', model: 'unit' }.merge(scope: scope),
      sources: { 'target.rb' => source },
      limits:  { input_bytes: 4096 }
    )
  end

  def facts
    point = helpers::CandidateRepairScope.new.descriptors(sources: { 'target.rb' => source }, scope: scope).first
    helpers::PermittedLocalContext.new.build(
      source: source, path: 'target.rb', source_sha256: sha(source),
      method_name: point[:method], statement: point[:statement],
      input_byte_limit: 4096, **scope[:local_context]
    )
  end

  def admission(role:, input: inputs[role], feedback_sha: sha("feedback-#{role}"),
                location_sha: sha('context-selector'), builder_sha: sha('request-builder'))
    encoded = sha(Legion::JSON.dump(input))
    mechanism = {
      location_input:          { input_sha256: sha('state'), output_sha256: encoded, sha256: location_sha },
      request_input:           { output_sha256: encoded, sha256: builder_sha },
      feedback_input:          { input_sha256: sha('measured-context'), sha256: feedback_sha,
                        direct_grade: parent_hash[:id], feedback_digest: parent_hash[:id],
                        feedback_sha256: sha('checks'), external_feedback_sha256: sha('checks') },
      permitted_local_context: { facts_sha256: sha(Legion::JSON.dump(facts)) }
    }
    { comparison_input: Legion::JSON.dump(input), input_sha256: encoded,
      input_mechanism: mechanism, parent: parent_hash, instructions_sha256: sha('instructions'),
      comparison_execution: { producer_pid: role == :g1 ? 2 : 1,
                              loaded:       { reference: role == :g1 ? selected : nil } } }
  end

  def rejection(baseline: admission(role: :g0), successor: admission(role: :g1))
    described_class.new.rejection(parent: proof, bindings: { g0: baseline, g1: successor }, baseline_reference: nil)
  end

  it 'versions the feedback-first comparator separately' do
    expect(described_class::CONTRACT_VERSION).to eq(1)
  end

  it 'accepts a pair that varies the feedback mechanism alone and conveys a previously missing obligation' do
    expect(rejection).to be_nil
  end

  it 'requires the actual retained-parent reference for a later-cycle feedback comparison' do
    retained = selected.merge(generation_id: 'f' * 64, selection_id: '1' * 64, manifest_sha256: '2' * 64)
    baseline = admission(role: :g0)
    baseline[:comparison_execution][:loaded][:reference] = retained
    comparison = described_class.new
    expect(comparison.rejection(parent: proof, bindings: { g0: baseline, g1: admission(role: :g1) },
                                baseline_reference: retained)).to be_nil
    expect(comparison.rejection(parent: proof, bindings: { g0: admission(role: :g0), g1: admission(role: :g1) },
                                baseline_reference: retained)).to eq(:unbound_feedback_first_input)
  end

  it 'rejects a feedback change that has no effect on the repair context' do
    g1 = admission(role: :g1, input: inputs[:g0])
    expect(rejection(successor: g1)).to eq(:noncausal_feedback_first_input)
  end

  it 'rejects an unrelated location change alongside the feedback change' do
    g1 = admission(role: :g1, location_sha: sha('context-selector-edited'))
    expect(rejection(successor: g1)).to eq(:unbound_feedback_first_input)
  end

  it 'rejects a feedback-first pair that dropped a passing obligation' do
    inputs[:g1] = { statement: 'item.size', retained_checks: %w[one], context: ['item = input.strip'] }
    g1 = admission(role: :g1)
    expect(rejection(successor: g1)).to eq(:feedback_first_obligations_changed)
  end

  it 'confirms the original comparator rejects the same well-formed feedback-first pair' do
    g0 = admission(role: :g0)
    g1 = admission(role: :g1)
    original = helpers::ComparisonInput.new.rejection(parent: proof, bindings: { g0: g0, g1: g1 }, baseline_reference: nil)
    expect(original).to eq(:unbound_comparison_input)
  end
end
