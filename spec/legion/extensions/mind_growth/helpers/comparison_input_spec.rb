# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/comparison_input'
require 'legion/extensions/mind_growth/helpers/permitted_local_context'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ComparisonInput do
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

  def admission(role:, feedback_sha: sha('feedback'), location_sha: sha(role.to_s), **overrides)
    input = sha(Legion::JSON.dump(inputs[role]))
    mechanism = {
      location_input:          { input_sha256: sha('state'), output_sha256: input, sha256: location_sha },
      request_input:           { output_sha256: input, sha256: sha('builder') },
      feedback_input:          { sha256: feedback_sha, direct_grade: parent_hash[:id], feedback_digest: parent_hash[:id],
                        feedback_sha256: sha('checks'), external_feedback_sha256: sha('checks') },
      permitted_local_context: { facts_sha256: sha(Legion::JSON.dump(facts)) }
    }
    { comparison_input: Legion::JSON.dump(inputs[role]), input_sha256: input,
      input_mechanism: mechanism, parent: parent_hash, instructions_sha256: sha('instructions'),
      comparison_execution: { producer_pid: role == :g1 ? 2 : 1,
                              loaded:       { reference: role == :g1 ? selected : nil } } }.merge(overrides)
  end

  def rejection(baseline: admission(role: :g0), successor: admission(role: :g1))
    described_class.new.rejection(parent: proof, bindings: { g0: baseline, g1: successor }, baseline_reference: nil)
  end

  it 'accepts a positive context example with equal original inputs, a different selector and a newly visible binding' do
    expect(rejection).to be_nil
  end

  it 'compares against the admitted retained parent rather than an installed-source substitute' do
    retained = selected.merge(generation_id: 'f' * 64, selection_id: '1' * 64, manifest_sha256: '2' * 64)
    baseline = admission(role: :g0)
    baseline[:comparison_execution][:loaded][:reference] = retained
    comparison = described_class.new
    expect(comparison.rejection(parent: proof, bindings: { g0: baseline, g1: admission(role: :g1) },
                                baseline_reference: retained)).to be_nil
    expect(comparison.rejection(parent: proof, bindings: { g0: admission(role: :g0), g1: admission(role: :g1) },
                                baseline_reference: retained)).to eq(:unbound_comparison_input)
  end

  it 'rejects a feedback-first intervention that changed revision_feedback.rb between the proposers' do
    g1 = admission(role: :g1, feedback_sha: sha('feedback-after-first-intervention'))
    expect(rejection(successor: g1)).to eq(:unbound_comparison_input)
  end

  it 'rejects a pair that did not change the context selector implementation' do
    g1 = admission(role: :g1, location_sha: sha('g0'))
    expect(rejection(successor: g1)).to eq(:unbound_comparison_input)
  end

  it 'accepts different B edits to the same file without affecting the comparison verdict' do
    first = rejection(successor: admission(role: :g1, candidate_sha256: sha('edit-A')))
    second = rejection(successor: admission(role: :g1, candidate_sha256: sha('edit-B')))
    expect(first).to be_nil
    expect(second).to be_nil
  end

  context 'with a v3 input-state contract (context method != location_input)' do
    let(:v3_features) { helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v3') }
    let(:v3_context_path) { v3_features.fetch('context')[:path] }
    let(:v3_selected_baseline) do
      { feature_set: 'mind_growth_context_v3',
        authorities: { v3_context_path                      => { kind: 'verified', verification_id: 'd' * 64 },
                       v3_features.fetch('feedback')[:path] => { kind: 'baseline' } } }
    end

    def v3_proof
      parent_hash.merge(
        request:           request,
        repair:            { provider: 'local', model: 'unit' }.merge(scope: scope),
        sources:           { 'target.rb' => source },
        limits:            { input_bytes: 4096 },
        selected_baseline: v3_selected_baseline
      )
    end

    # v3 admission: location sha256 SAME, input_sha256 DIFFERENT
    def v3_admission(role:, feedback_sha: sha('feedback'), location_input_sha: sha("state-#{role}"), **overrides)
      input = sha(Legion::JSON.dump(inputs[role]))
      mechanism = {
        location_input:          { input_sha256: location_input_sha, output_sha256: input, sha256: sha('location-file') },
        request_input:           { output_sha256: input, sha256: sha('builder') },
        feedback_input:          { sha256: feedback_sha, direct_grade: parent_hash[:id], feedback_digest: parent_hash[:id],
                          feedback_sha256: sha('checks'), external_feedback_sha256: sha('checks') },
        permitted_local_context: { facts_sha256: sha(Legion::JSON.dump(facts)) }
      }
      { comparison_input: Legion::JSON.dump(inputs[role]), input_sha256: input,
        input_mechanism: mechanism, parent: parent_hash, instructions_sha256: sha('instructions'),
        comparison_execution: { producer_pid: role == :g1 ? 2 : 1,
                                loaded:       { reference: role == :g1 ? selected : nil } } }.merge(overrides)
    end

    def v3_rejection(baseline: v3_admission(role: :g0), successor: v3_admission(role: :g1))
      described_class.new.rejection(parent: v3_proof, bindings: { g0: baseline, g1: successor }, baseline_reference: nil)
    end

    it 'accepts an input-state pair with same location file and differing input state' do
      expect(v3_rejection).to be_nil
    end

    it 'rejects a pair where both sha and input_sha are identical (no causal change)' do
      g1 = v3_admission(role: :g1, location_input_sha: sha('state-g0'))
      expect(v3_rejection(successor: g1)).to eq(:unbound_comparison_input)
    end

    it 'rejects an input-state pair that also changed the location file (ambiguous)' do
      v3_admission(role: :g0)
      g1_mechanism = v3_admission(role: :g1)[:input_mechanism]
      g1_mechanism[:location_input][:sha256] = sha('different-file')
      g1 = v3_admission(role: :g1).merge(input_mechanism: g1_mechanism)
      expect(v3_rejection(successor: g1)).to eq(:unbound_comparison_input)
    end

    context 'with public_obligations in scope and counterexample.obligations delta' do
      let(:obligations) { { a01: 'Preserve tally mapping', a02: 'Guard retained checks' } }
      let(:v3_scope_with_obligations) do
        scope.merge(public_obligations: obligations)
      end
      let(:v3_evidence) do
        { stages: { specs: { evidence: { examples: [
          { id: :a01, status: 'failed' }, { id: :a02, status: 'passed' }
        ] } } } }
      end

      def v3_obligation_proof
        parent_hash.merge(
          request:           request,
          repair:            { provider: 'local', model: 'unit' }.merge(scope: v3_scope_with_obligations),
          sources:           { 'target.rb' => source },
          limits:            { input_bytes: 4096 },
          selected_baseline: v3_selected_baseline,
          scope:             v3_scope_with_obligations,
          execution:         v3_evidence
        )
      end

      def v3_obligation_rejection(baseline: v3_admission(role: :g0), successor: v3_admission(role: :g1))
        described_class.new.rejection(parent: v3_obligation_proof, bindings: { g0: baseline, g1: successor }, baseline_reference: nil)
      end

      it 'accepts when the only delta is counterexample.obligations matching declared labels' do
        g0_input = { statement: 'item.size', retained_checks: %w[one two], counterexample: { source: 'independent' } }
        g1_input = { statement: 'item.size', retained_checks: %w[one two],
                     counterexample: { source: 'independent', obligations: obligations } }
        g0 = v3_admission(role: :g0).merge(comparison_input: Legion::JSON.dump(g0_input),
                                           input_sha256:     sha(Legion::JSON.dump(g0_input)))
        g1 = v3_admission(role: :g1).merge(comparison_input: Legion::JSON.dump(g1_input),
                                           input_sha256:     sha(Legion::JSON.dump(g1_input)))
        # Re-bind output_sha256 to the new input
        g0[:input_mechanism][:request_input][:output_sha256] = g0[:input_sha256]
        g0[:input_mechanism][:location_input][:output_sha256] = g0[:input_sha256]
        g1[:input_mechanism][:request_input][:output_sha256] = g1[:input_sha256]
        g1[:input_mechanism][:location_input][:output_sha256] = g1[:input_sha256]
        expect(v3_obligation_rejection(baseline: g0, successor: g1)).to be_nil
      end

      it 'rejects when obligations do not match declared public_obligations' do
        wrong = { a01: 'Wrong label', a02: 'Guard retained checks' }
        g0_input = { statement: 'item.size', retained_checks: %w[one two], counterexample: { source: 'independent' } }
        g1_input = { statement: 'item.size', retained_checks: %w[one two],
                     counterexample: { source: 'independent', obligations: wrong } }
        g0 = v3_admission(role: :g0).merge(comparison_input: Legion::JSON.dump(g0_input),
                                           input_sha256:     sha(Legion::JSON.dump(g0_input)))
        g1 = v3_admission(role: :g1).merge(comparison_input: Legion::JSON.dump(g1_input),
                                           input_sha256:     sha(Legion::JSON.dump(g1_input)))
        g0[:input_mechanism][:request_input][:output_sha256] = g0[:input_sha256]
        g0[:input_mechanism][:location_input][:output_sha256] = g0[:input_sha256]
        g1[:input_mechanism][:request_input][:output_sha256] = g1[:input_sha256]
        g1[:input_mechanism][:location_input][:output_sha256] = g1[:input_sha256]
        expect(v3_obligation_rejection(baseline: g0, successor: g1)).to eq(:comparison_obligations_changed)
      end

      it 'rejects when counterexample content changed beyond obligations' do
        g0_input = { statement: 'item.size', retained_checks: %w[one two], counterexample: { source: 'independent' } }
        g1_input = { statement: 'item.size', retained_checks: %w[one two],
                     counterexample: { source: 'tampered', obligations: obligations } }
        g0 = v3_admission(role: :g0).merge(comparison_input: Legion::JSON.dump(g0_input),
                                           input_sha256:     sha(Legion::JSON.dump(g0_input)))
        g1 = v3_admission(role: :g1).merge(comparison_input: Legion::JSON.dump(g1_input),
                                           input_sha256:     sha(Legion::JSON.dump(g1_input)))
        g0[:input_mechanism][:request_input][:output_sha256] = g0[:input_sha256]
        g0[:input_mechanism][:location_input][:output_sha256] = g0[:input_sha256]
        g1[:input_mechanism][:request_input][:output_sha256] = g1[:input_sha256]
        g1[:input_mechanism][:location_input][:output_sha256] = g1[:input_sha256]
        expect(v3_obligation_rejection(baseline: g0, successor: g1)).to eq(:comparison_obligations_changed)
      end
    end
  end
end
