# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Composer do
  subject(:composer) { described_class }

  let(:map) { Legion::Extensions::MindGrowth::Helpers::CompositionMap }

  before { map.clear! }

  def add_comp(src: 'lex-a', key: :result, tgt: 'lex-b', method: :process)
    composer.add_composition(source_extension: src, output_key: key,
                             target_extension: tgt, target_method: method)
  end

  # ─── add_composition ──────────────────────────────────────────────────────

  describe '.add_composition' do
    it 'correlates each client change to a single rule ID without claiming a duplicate removal' do
      client = Legion::Extensions::MindGrowth::Client.new
      allow(composer.log).to receive(:info)
      rule = client.add_composition(source_extension: 'lex-a', output_key: :result, target_extension: 'lex-b', target_method: :process)
      expect(client.remove_composition(rule_id: rule[:rule_id])).to eq(success: true)
      expect(client.remove_composition(rule_id: rule[:rule_id])).to eq(success: false)
      expect(composer.log).to have_received(:info).once.with(a_string_including('operation=add_composition', "rule_id=#{rule[:rule_id]}",
                                                                                'source=lex-a key=result target=lex-b method=process'))
      expect(composer.log).to have_received(:info).once.with(a_string_including('operation=remove_composition', "rule_id=#{rule[:rule_id]}"))
    end

    it 'returns success: true' do
      result = add_comp
      expect(result[:success]).to be true
    end

    it 'returns a rule_id' do
      result = add_comp
      expect(result[:rule_id]).not_to be_nil
    end

    it 'stores the rule in CompositionMap' do
      result = add_comp
      expect(map.all_rules.map { |r| r[:id] }).to include(result[:rule_id])
    end

    it 'accepts an optional transform lambda' do
      xf = ->(v) { v * 2 }
      result = composer.add_composition(source_extension: 'lex-a', output_key: :val,
                                        target_extension: 'lex-b', target_method: :run,
                                        transform: xf)
      expect(result[:success]).to be true
    end
  end

  # ─── remove_composition ───────────────────────────────────────────────────

  describe '.remove_composition' do
    it 'returns success: true when rule exists' do
      rule_id = add_comp[:rule_id]
      result  = composer.remove_composition(rule_id: rule_id)
      expect(result[:success]).to be true
    end

    it 'returns success: false for unknown rule_id' do
      result = composer.remove_composition(rule_id: 'no-such-rule')
      expect(result[:success]).to be false
    end

    it 'removes the rule from the map' do
      rule_id = add_comp[:rule_id]
      composer.remove_composition(rule_id: rule_id)
      expect(map.all_rules.map { |r| r[:id] }).not_to include(rule_id)
    end
  end

  # ─── evaluate_output ──────────────────────────────────────────────────────

  describe '.evaluate_output' do
    before do
      add_comp(src: 'lex-src', key: :score, tgt: 'lex-tgt', method: :apply_score)
    end

    it 'returns success: true' do
      result = composer.evaluate_output(source_extension: 'lex-src', output: { score: 0.9 })
      expect(result[:success]).to be true
    end

    it 'returns dispatches array' do
      result = composer.evaluate_output(source_extension: 'lex-src', output: { score: 0.9 })
      expect(result[:dispatches]).to be_an(Array)
    end

    it 'returns count matching dispatches size' do
      result = composer.evaluate_output(source_extension: 'lex-src', output: { score: 0.9 })
      expect(result[:count]).to eq(result[:dispatches].size)
    end

    it 'dispatch includes target_extension' do
      result = composer.evaluate_output(source_extension: 'lex-src', output: { score: 0.9 })
      expect(result[:dispatches].first[:target_extension]).to eq('lex-tgt')
    end

    it 'dispatch includes target_method' do
      result = composer.evaluate_output(source_extension: 'lex-src', output: { score: 0.9 })
      expect(result[:dispatches].first[:target_method]).to eq(:apply_score)
    end

    it 'dispatch input is the matched value when no transform' do
      result = composer.evaluate_output(source_extension: 'lex-src', output: { score: 0.9 })
      expect(result[:dispatches].first[:input]).to eq(0.9)
    end

    it 'applies transform to the matched value' do
      map.clear!
      xf = ->(v) { v * 10 }
      map.add_rule(source_extension: 'lex-src', output_key: :score,
                   target_extension: 'lex-tgt', target_method: :apply, transform: xf)
      result = composer.evaluate_output(source_extension: 'lex-src', output: { score: 5 })
      expect(result[:dispatches].first[:input]).to eq(50)
    end

    it 'returns empty dispatches when output has no matching keys' do
      result = composer.evaluate_output(source_extension: 'lex-src', output: { unrelated: 1 })
      expect(result[:count]).to eq(0)
    end

    it 'returns empty dispatches when source has no rules' do
      result = composer.evaluate_output(source_extension: 'lex-unknown', output: { score: 1 })
      expect(result[:count]).to eq(0)
    end
  end

  # ─── composition_stats ────────────────────────────────────────────────────

  describe '.composition_stats' do
    it 'returns success: true' do
      result = composer.composition_stats
      expect(result[:success]).to be true
    end

    it 'includes total_rules' do
      result = composer.composition_stats
      expect(result).to have_key(:total_rules)
    end

    it 'includes by_source' do
      result = composer.composition_stats
      expect(result).to have_key(:by_source)
    end

    it 'reflects added rules' do
      add_comp(src: 'lex-a')
      add_comp(src: 'lex-a')
      result = composer.composition_stats
      expect(result[:total_rules]).to eq(2)
    end
  end

  # ─── suggest_compositions ─────────────────────────────────────────────────

  describe '.suggest_compositions' do
    it 'propagates heuristic failures even with an active model provider' do
      stub_const('Legion::LLM', Module.new { def self.started? = true })
      allow(composer).to receive(:heuristic_suggestions).and_raise(NoMethodError, 'invalid heuristic')
      expect { composer.suggest_compositions(extensions: []) }.to raise_error(NoMethodError, /invalid heuristic/)
    end

    let(:perception_ext) { { name: 'lex-sense', category: :perception } }
    let(:cognition_ext)  { { name: 'lex-think', category: :cognition } }
    let(:memory_ext)     { { name: 'lex-recall', category: :memory } }

    it 'returns success: true' do
      result = composer.suggest_compositions(extensions: [perception_ext, cognition_ext])
      expect(result[:success]).to be true
    end

    it 'returns a suggestions array' do
      result = composer.suggest_compositions(extensions: [perception_ext, cognition_ext])
      expect(result[:suggestions]).to be_an(Array)
    end

    it 'returns count matching suggestions size' do
      result = composer.suggest_compositions(extensions: [perception_ext, cognition_ext])
      expect(result[:count]).to eq(result[:suggestions].size)
    end

    it 'suggests perception -> cognition composition' do
      result = composer.suggest_compositions(extensions: [perception_ext, cognition_ext])
      names = result[:suggestions].map { |s| [s[:source_extension], s[:target_extension]] }
      expect(names).to include(%w[lex-sense lex-think])
    end

    it 'suggests cognition -> memory composition' do
      result = composer.suggest_compositions(extensions: [cognition_ext, memory_ext])
      names = result[:suggestions].map { |s| [s[:source_extension], s[:target_extension]] }
      expect(names).to include(%w[lex-think lex-recall])
    end

    it 'each suggestion includes rationale' do
      result = composer.suggest_compositions(extensions: [perception_ext, cognition_ext])
      expect(result[:suggestions]).to all(have_key(:rationale))
    end

    it 'returns count: 0 for empty extensions' do
      result = composer.suggest_compositions(extensions: [])
      expect(result[:count]).to eq(0)
    end

    it 'holds typed inventory without independent evidence instead of falling back to category guesses' do
      expect(composer).not_to receive(:heuristic_suggestions)
      expect(map).not_to receive(:add_rule)
      expect(Legion::LLM).not_to receive(:structured)
      inventory = { version: 1, generation: 1, catalog_revision: 'catalog-1', complete: true,
                    reasons: [], operations: [], offers: [], workflows: [], unavailable: [] }

      result = composer.suggest_compositions(extensions: [perception_ext, cognition_ext], inventory: inventory)
      expect(result).to include(suggestions: [], count: 0, reason: 'evidence_unavailable')
    end

    it 'refuses an unknown typed inventory version without proposing or mutating a composition' do
      expect(composer).not_to receive(:heuristic_suggestions)
      expect(map).not_to receive(:add_rule)
      result = composer.suggest_compositions(extensions: [], inventory: { version: 99 }, evidence: {})
      expect(result).to include(suggestions: [], count: 0, reason: 'unsupported_schema')
    end

    it 'returns count: 0 when no category pairs match' do
      exts = [{ name: 'lex-x', category: :cognition }, { name: 'lex-y', category: :cognition }]
      # same category — no cognition->cognition rule in CATEGORY_FLOW
      result = composer.suggest_compositions(extensions: exts)
      expect(result[:count]).to eq(0)
    end
  end

  # ─── list_compositions ────────────────────────────────────────────────────

  describe '.list_compositions' do
    it 'returns success: true' do
      result = composer.list_compositions
      expect(result[:success]).to be true
    end

    it 'returns rules array' do
      result = composer.list_compositions
      expect(result[:rules]).to be_an(Array)
    end

    it 'returns count: 0 when no rules' do
      result = composer.list_compositions
      expect(result[:count]).to eq(0)
    end

    it 'reflects added compositions' do
      add_comp
      add_comp(src: 'lex-b')
      result = composer.list_compositions
      expect(result[:count]).to eq(2)
    end
  end

  describe 'typed contract calculation' do
    # Inert data fixtures prove the join, not live discovery or qualification.
    let(:identity) { { need_ref: 'temperature-view', need_revision: 1, scope_ref: 'fixture-scope', scope_revision: 1 } }
    let(:objects) do
      object = { path: ['payload'], meaning_ref: 'temperature-observation', units: 'celsius', state_order: 'stateless',
                 effects: [], disclosure: [], resources: { model_requests: 0, cpu_ms: 1 }, admitted_results: 'all',
                 schema: { type: 'object', required: ['value'], additionalProperties: false,
                           properties: { value: { type: 'integer', meaning_ref: 'magnitude-in-object-units', units: 'unitless' } } } }
      [object, object.merge(units: 'fahrenheit')]
    end
    let(:operations) do
      %w[emit consume alternate].each_with_index.map do |function, index|
        name = "fixture-#{index}"
        { extension: name, runner: 'values', function: function, function_id: index + 1,
          source: { gem: "lex-#{name}", revision: 'fixture-r1', digest: (index + 1).to_s * 64 },
          args: function == 'consume' ? [%i[keyreq value], [:keyrest]] : [],
          availability: { dispatchable: true, registered: true },
          native_destination: { verified: true, extension: { name: name, active: true }, runner: { name: 'values', active: true },
                                function: { name: function, id: index + 1, active: true } } }
      end
    end
    let(:inventory) do
      { version: 1, generation: 1, catalog_revision: 'fixture-catalog', complete: true, reasons: [],
        operations: operations, offers: [], workflows: [], unavailable: [] }
    end
    let(:contracts) do
      empty = objects.first.merge(path: [], meaning_ref: 'empty-input', units: 'unitless', resources: { model_requests: 0, cpu_ms: 0 },
                                  schema: { type: 'object', required: [], properties: {}, additionalProperties: false })
      operations.each_with_index.map do |operation, index|
        payload = { subject_key: typed_operation_key(operation: operation), source_digest: operation[:source][:digest],
                    input_object: index == 1 ? objects.first.merge(path: []) : empty, output_objects: if index == 1
                                                                                                        []
                                                                                                      else
                                                                                                        [objects[index.zero? ? 0 : 1]]
                                                                                                      end }
        bundle = typed_record(kind: 'operation_contract', payload: payload)
        bundle.merge(subject_key: payload[:subject_key], source_digest: payload[:source_digest])
      end
    end
    let(:evidence) do
      purpose = objects.first.slice(:meaning_ref, :units, :state_order, :effects, :disclosure).merge(resources: { model_requests: 0, cpu_ms: 2 })
      negative = { subject_key: contracts.first[:subject_key], source_ref: contracts.last[:reference], changed_dimension: 'units', expected: 'incompatible',
                   output_object: objects.last }
      proof = typed_record(kind: 'composition_counterexample', source_kind: 'external_evaluator',
                           payload: negative.slice(:source_ref, :changed_dimension, :expected, :output_object))
      identity.merge(schema_version: 1, inventory_revision: inventory[:catalog_revision], contracts: contracts,
                     purpose: typed_record(kind: 'composition_purpose', source_kind: 'requester', payload: purpose),
                     counterexamples: [negative.merge(proof_refs: [proof[:reference]])], proof_records: [proof[:record]])
    end

    before do
      expect(map).not_to receive(:add_rule)
      expect(Legion::LLM).not_to receive(:chat)
      expect(Legion::LLM).not_to receive(:structured)
    end

    def typed_digest(value:, **)
      Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: value)
    end

    def typed_operation_key(operation:, **)
      source = operation[:source]
      typed_digest(value: [operation[:extension], operation[:runner], operation[:function], source[:gem], source[:revision], source[:digest]])
    end

    def typed_record(kind:, payload:, source_kind: 'operation_owner', **)
      proof = typed_digest(value: payload)
      record = identity.merge(schema_version: 1, record_kind: kind, payload: payload, proof_sha256: proof,
                              source: { owner: 'independent-fixture-author', kind: source_kind, reference: "fixture-#{kind}", sha256: proof })
      record[:record_sha256] = typed_digest(value: record)
      { record: record, reference: { reference: "preparation:#{'1' * 16}:#{record[:record_sha256]}", sha256: record[:record_sha256] } }
    end

    it 'derives the pair and actual object mapping while rejecting the same-shape other-unit operation' do
      result = composer.suggest_compositions(extensions: [], inventory: inventory, evidence: evidence)
      expect(result).to include(success: true, count: 1, reason: 'composition_fit')
      suggestion = result[:suggestions].first
      relationship = suggestion[:definition][:relationships].first
      expect(suggestion[:definition]).to include(active: false)
      expect(relationship).to include(active: false, trigger: { extension: 'fixture-0', runner: 'values', function: 'emit' },
                                      action: { extension: 'fixture-1', runner: 'values', function: 'consume' },
                                      transformation: '$.results.payload', engine: 'jsonpath', delay: 0, allow_new_chains: false)
      expect(suggestion[:origination]).to include(pairing_supplied: false, mapping_supplied: false)
      expect(suggestion[:counterexample]).to include(changed_dimension: 'units', expected: 'incompatible')
    end

    it 'stops at the aggregate original-reference limit without returning a prefix' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { assessment_limits: { proof_refs: 3 } } }) do
        expect(composer.suggest_compositions(extensions: [], inventory: inventory, evidence: evidence)).to include(
          success: false, count: 0, suggestions: [], reason: 'resource_limit'
        )
      end
    end

    context 'with independently recorded stricter destination constraints' do
      let(:contracts) do
        super().each_with_index.map do |contract, index|
          next contract unless index == 1

          payload = contract[:record][:payload]
          input = payload[:input_object]
          properties = input[:schema][:properties].merge(value: input[:schema][:properties][:value].merge(minimum: 10))
          updated = input.merge(schema: input[:schema].merge(properties: properties))
          typed_record(kind: 'operation_contract', payload: payload.merge(input_object: updated))
            .merge(contract.slice(:subject_key, :source_digest))
        end
      end

      it 'withholds a source that does not guarantee the complete destination property contract' do
        expect(composer.suggest_compositions(extensions: [], inventory: inventory, evidence: evidence)).to include(
          success: true, count: 0, suggestions: [], reason: 'composition_evidence_required'
        )
      end
    end

    context 'with an optional destination property that the source actually supplies' do
      let(:operations) { super().map { |row| row[:function] == 'consume' ? row.merge(args: [%i[key value], [:keyrest]]) : row } }
      let(:contracts) do
        super().each_with_index.map do |contract, index|
          next contract unless index == 1

          payload = contract[:record][:payload]
          input = payload[:input_object]
          properties = input[:schema][:properties].merge(value: input[:schema][:properties][:value].merge(type: 'string'))
          updated = input.merge(schema: input[:schema].merge(required: [], properties: properties))
          typed_record(kind: 'operation_contract', payload: payload.merge(input_object: updated))
            .merge(contract.slice(:subject_key, :source_digest))
        end
      end

      it 'checks the supplied optional value instead of ignoring its incompatible type' do
        expect(composer.suggest_compositions(extensions: [], inventory: inventory, evidence: evidence)).to include(count: 0, suggestions: [])
      end
    end

    context 'with a Boolean in place of an original meaning reference' do
      let(:objects) { super().map { |object| object.merge(meaning_ref: true) } }

      it 'does not treat an asserted Boolean as independent semantic identity' do
        expect(composer.suggest_compositions(extensions: [], inventory: inventory, evidence: evidence)).to include(count: 0, suggestions: [])
      end
    end

    it 'withholds the proposal when the original source contract no longer matches inventory' do
      changed = inventory.merge(operations: [operations.first.merge(source: operations.first[:source].merge(digest: 'f' * 64)), *operations.drop(1)])
      expect(composer.suggest_compositions(extensions: [], inventory: changed, evidence: evidence)).to include(suggestions: [], count: 0)
    end
  end
end
