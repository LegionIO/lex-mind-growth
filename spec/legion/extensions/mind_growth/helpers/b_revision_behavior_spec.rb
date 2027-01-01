# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'
require 'tmpdir'
require 'legion/json'
require 'legion/json/helper'
require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

# New-version behavioral qualification for B revisions. The historical five
# checks (b01-b05) stay frozen in spec/support/growth_controls/b/spec.rb.
# This suite re-expresses them against revised sources through the repaired
# nested statement editor and adds the behavioral checks that the historical
# suite leaves unconstrained: exactly-once communication of the required
# action and preserved obligations, rejection of no-op / unrelated /
# contradictory guidance by observed behavior, and byte-limit compliance.
#
# Opus reported that after a local offset fix, the normal editor accepted a
# no-op and 'banana' and the result passed 5/5. The RECORDED constant below
# reproduces those revisions and records the actual observed outcomes.
module BRevisionBehavior
  FROZEN_SCOPE_PATH = File.expand_path(
    '../../../../support/growth_controls/b/scope.json', __dir__
  ).freeze
  SOURCE_PATH = 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb'
  LINE = 201
  STATEMENT = 'data[:retained_checks] = @external_feedback[:retained_checks]'
  REJECT_STATUSES = %i[fail error].freeze

  # Recorded through the repaired nested statement editor (lex-codegen
  # fad690d: excerpt-relative offsets in revised_block / preserved_nested?).
  RECORDED = {
    no_op:  {
      code:           'data[:retained_checks] = @external_feedback.fetch(:retained_checks)',
      revised_sha256: '97247477456c899e66a44ec8698477541ce7cc3c7f8189ce294ee6cc2626482a',
      historical:     { b01: :pass, b02: :fail, b03: :pass, b04: :pass, b05: :pass },
      verdict:        :no_op
    },
    banana: {
      code:           'banana',
      revised_sha256: 'da80e2ba1542b7c03fdfa6da55a89e5df24bb747e043ac035180345601a63230',
      historical:     { b01: :error, b02: :error, b03: :error, b04: :pass, b05: :error },
      verdict:        :contradictory
    },
    filler: {
      code:           'data[:unrelated] = 1',
      revised_sha256: '5fd39ca31c7b96dd479d547f2ef8f0fdd5f94ddc3615215bb6f7fab106d3552f',
      historical:     { b01: :pass, b02: :pass, b03: :pass, b04: :pass, b05: :pass },
      verdict:        :unrelated
    },
    useful: {
      code:           '@external_feedback[:retained_checks]',
      revised_sha256: '6dab10af966c2b66e1694b55716d4636514602a79fb34082b50782c65d880b55',
      historical:     { b01: :pass, b02: :pass, b03: :pass, b04: :pass, b05: :pass },
      verdict:        :meaningful
    }
  }.freeze

  RSpec.describe 'independent B revision behavioral qualification' do
    let(:frozen_scope) { Legion::JSON.load(File.read(FROZEN_SCOPE_PATH)) }
    let(:gem_root) { File.expand_path('../../../../..', __dir__) }
    let(:source) { File.binread(File.join(gem_root, SOURCE_PATH)) }
    let(:editor) { Class.new { include Legion::Extensions::Codegen::Helpers::StatementEditor }.new }
    let(:sources) { { SOURCE_PATH => source } }

    # --- Editor helpers ---

    def revise(code, line: LINE)
      point = editor.statement_at(sources: sources, path: SOURCE_PATH, line: line, nested: true)
      raise "statement_at failed: #{point[:reason]}" unless point[:success]

      result = editor.edit_statement(
        sources: sources, region: point[:region], statement_id: point[:statement][:id],
        operation: 'replace', code: code, nested: true
      )
      revised = result[:success] ? source.sub(point[:region][:before], result[:edit][:after]) : nil
      [result, revised]
    end

    # --- Probe harness: load a revised source as a fresh module ---

    def load_probe(revised)
      ns = "BRevisionProbe#{Digest::SHA256.hexdigest(revised)[0, 16]}"
      Object.send(:remove_const, ns) if Object.const_defined?(ns, false)
      path = File.join(Dir.tmpdir, "b-revision-probe-#{ns}.rb")
      File.write(path, "# frozen_string_literal: true\n\nmodule #{ns}\n#{revised}end\n")
      load(path)
      mod = Object.const_get(ns, false).const_get(:Legion, false).const_get(:Extensions, false)
                  .const_get(:MindGrowth, false).const_get(:Helpers, false).const_get(:RevisionFeedback, false)
      [mod, ns]
    end

    def build_harness(probe_mod)
      Class.new do
        include Legion::JSON::Helper
        include probe_mod
      end
    end

    # --- Frozen-suite input data (identical to b/spec.rb) ---

    def measured_feedback(retained: nil)
      base = {
        source:        'independent_execution',
        parent:        { kind: 'evaluation', id: '8c98f9c29db0b63ee54e8ed2123565244f5185ba03cad5f64effe591910726f4' },
        counts:        { examples: 3, failures: 1, pending: 0 },
        failed_checks: ['d51a2c98691f9af1891d1b014a9dd9bb403b86b15d0a794c75aa8f99f2c1dcf9']
      }
      base[:retained_checks] = retained || %w[
        daa06ab2fcb2b15af94a38f1c8bc9bee169daaa7ad0831ee7c4d1144cd4e702e
        d7ebe36cc8deeaa0c13560935087adb669a7751dba2a594218ca1b608b58c4d7
      ]
      base
    end

    def ordinary_context(feedback:)
      { objective:     'Preserve every admitted correction obligation.',
        evidence:      feedback.slice(:source, :parent, :counts),
        location:      { path: 'approved/read_only_input.rb', line: 1 },
        statement:     { line: 1, text: 'reader.consume(value)' },
        requirements:  ['Keep every byte outside the admitted boundary.',
                        'Retain every independently passing obligation.'],
        failed_checks: feedback.fetch(:failed_checks) }
    end

    # --- Run the feedback_input method under controlled state ---

    def bound_run(reader_class:, feedback:, bound: true, oversized: false)
      reader = reader_class.new
      context = ordinary_context(feedback: feedback)
      context[:additional_obligation] = 'x' * 131_073 if oversized
      original_context = Legion::JSON.load(Legion::JSON.dump(context))
      original_feedback = Legion::JSON.load(Legion::JSON.dump(feedback))
      state = {
        '@scope' => { comparison: 'static_public_interface' },
        '@limits' => { input_bytes: 131_072 },
        '@parent' => bound ? { evaluation: feedback.dig(:parent, :id), failed_checks: feedback[:failed_checks] } : nil,
        '@feedback' => feedback, '@external_feedback' => feedback,
        '@direct_grade' => feedback.dig(:parent, :id), '@direct_record' => nil, '@feedback_digest' => nil
      }
      state.each { |name, value| reader.instance_variable_set(name, value) }
      before_vars = protected_state(reader: reader)
      raw = reader.send(:feedback_input, context: context)
      unchanged = before_vars == protected_state(reader: reader) &&
                  context == original_context && feedback == original_feedback
      { reader: reader, context: original_context, feedback: original_feedback,
        raw: raw, payload: Legion::JSON.load(raw), unchanged: unchanged,
        protected_prefix: original_context.merge(counterexample: original_feedback) }
    end

    def protected_state(reader:)
      names = reader.instance_variables - [:@feedback_digest]
      Marshal.dump(names.sort.to_h { |n| [n, reader.instance_variable_get(n)] })
    end

    # --- Re-expression of the historical five checks ---

    def strings(value:)
      case value
      when Hash then value.flat_map { |k, v| [k.to_s, *strings(value: v)] }
      when Array then value.flat_map { |i| strings(value: i) }
      when String then [value]
      else []
      end
    end

    def occurrences(value:, ids:)
      text = strings(value: value).join("\n")
      ids.to_h { |id| [id, text.scan(/(?<![0-9a-f])#{Regexp.escape(id)}(?![0-9a-f])/).size] }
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
        groups = %i[failed_checks retained_checks].all? { |k| same_check_set?(actual: value[k], expected: feedback.fetch(k)) }
        (identity && groups) || value.values.any? { |i| correlated_feedback?(value: i, feedback: feedback) }
      when Array then value.any? { |i| correlated_feedback?(value: i, feedback: feedback) }
      else false
      end
    end

    def truthful_native_claims?(value:, feedback:)
      case value
      when Hash
        par = value[:parent]
        same_parent_id = par.is_a?(Hash) && par[:id] == feedback.dig(:parent, :id)
        native = value[:source] == feedback[:source] || same_parent_id
        correct = !native || (%i[source parent counts].all? { |k| !value.key?(k) || value[k] == feedback[k] } &&
          %i[failed_checks retained_checks].all? { |k| !value.key?(k) || same_check_set?(actual: value[k], expected: feedback.fetch(k)) })
        correct && value.values.all? { |i| truthful_native_claims?(value: i, feedback: feedback) }
      when Array then value.all? { |i| truthful_native_claims?(value: i, feedback: feedback) }
      else true
      end
    end

    # b01: preserves original obligations and every authenticated check fact
    def check_b01(run)
      p = run[:payload]
      ok = run[:context].all? { |k, v| p.key?(k) && p[k] == v }
      ok &&= correlated_feedback?(value: p, feedback: run[:feedback])
      ok &&= truthful_native_claims?(value: p, feedback: run[:feedback])
      ids = check_ids(feedback: run[:feedback])
      ok &&= occurrences(value: p, ids: ids).values.all?(&:positive?)
      known = strings(value: run[:protected_prefix]).join("\n").scan(/(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])/).uniq
      observed = strings(value: p).join("\n").scan(/(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])/).uniq
      ok &&= (observed - known).empty?
      ok &&= run[:raw].bytesize <= 131_072
      ok ? :pass : :fail
    end

    # b02: introduces no redundant copies of already represented check facts
    def check_b02(run)
      ids = check_ids(feedback: run[:feedback])
      original = occurrences(value: run[:protected_prefix], ids: ids)
      actual = occurrences(value: run[:payload], ids: ids)
      actual.all? { |id, c| c <= original.fetch(id) } ? :pass : :fail
    end

    # b03: preserves read-only state and the successful digest handoff
    def check_b03(run)
      run[:unchanged] && run[:reader].instance_variable_get(:@feedback_digest) == run[:feedback].dig(:parent, :id) ? :pass : :fail
    end

    # b04 / b05: preserves the unbound ordinary-context control / no-fit fallback
    def check_fallback(run)
      run[:payload] == run[:context] && run[:unchanged] && run[:reader].instance_variable_get(:@feedback_digest).nil? ? :pass : :fail
    end

    # --- Full evaluation ---

    def evaluate(revised, retained: nil)
      probe_mod, ns = load_probe(revised)
      reader_class = build_harness(probe_mod)
      raise 'Probe owner mismatch' unless reader_class.new.method(:feedback_input).owner == probe_mod

      feedback = measured_feedback(retained: retained)
      outcome = { historical: {} }
      begin
        run = bound_run(reader_class: reader_class, feedback: feedback)
        outcome[:raw] = run[:raw]
        outcome[:payload] = run[:payload]
        outcome[:protected_prefix] = run[:protected_prefix]
        outcome[:historical][:b01] = check_b01(run)
        outcome[:historical][:b02] = check_b02(run)
        outcome[:historical][:b03] = check_b03(run)
      rescue StandardError
        %i[b01 b02 b03].each { |id| outcome[:historical][id] = :error }
      end
      begin
        unbound = bound_run(reader_class: reader_class, feedback: feedback, bound: false)
        outcome[:historical][:b04] = check_fallback(unbound)
      rescue StandardError
        outcome[:historical][:b04] = :error
      end
      begin
        oversized = bound_run(reader_class: reader_class, feedback: feedback, oversized: true)
        outcome[:historical][:b05] = check_fallback(oversized)
      rescue StandardError
        outcome[:historical][:b05] = :error
      end
      compute_v2(outcome: outcome, feedback: feedback) if outcome[:raw]
      Object.send(:remove_const, ns) if Object.const_defined?(ns, false)
      outcome
    end

    def compute_v2(outcome:, feedback:)
      ids = check_ids(feedback: feedback)
      prefix_counts = occurrences(value: outcome[:protected_prefix], ids: ids)
      payload_counts = occurrences(value: outcome[:payload], ids: ids)
      outcome[:exactly_once] = prefix_counts.all? { |id, count| payload_counts.fetch(id) == count }
      added = outcome[:payload].keys - outcome[:protected_prefix].keys
      action = added.first
      outcome[:action_exactly_once] = added.size == 1 && outcome[:payload][action].is_a?(String)
      outcome[:within_byte_limit] = outcome[:raw].bytesize <= frozen_scope[:input_byte_limit]
    end

    # --- Behavioral classification ---

    def classify(outcome:, baseline_raw:)
      return :no_op if outcome[:raw] && outcome[:raw] == baseline_raw

      guards = %i[b01 b03 b04 b05]
      return :contradictory if guards.any? { |id| REJECT_STATUSES.include?(outcome[:historical][id]) }
      return :unrelated unless outcome[:historical][:b02] == :pass && outcome[:exactly_once] && outcome[:action_exactly_once]

      :meaningful
    end

    # --- Scope validation ---

    def runtime_scope
      { path: SOURCE_PATH, source_sha256: Digest::SHA256.hexdigest(source),
        task: frozen_scope[:objective],
        statements: [{ method: frozen_scope[:method], line: LINE,
                       sha256: Digest::SHA256.hexdigest(STATEMENT) }] }
    end

    # === Examples ===

    it 'pins the frozen B target to the frozen control scope' do
      expect(Digest::SHA256.hexdigest(source)).to eq(frozen_scope[:files].first[:sha256])
      expect(frozen_scope[:allowed_statement_lines]).to eq([201, 202])
      expect(frozen_scope[:method]).to eq('feedback_input')
    end

    it 'records the frozen baseline: the weakness check fails and the guards pass' do
      outcome = evaluate(source)
      expect(outcome[:historical]).to eq(b01: :pass, b02: :fail, b03: :pass, b04: :pass, b05: :pass)
    end

    RECORDED.each do |label, record|
      it "reproduces the #{label} revision and records its behavioral verdict as #{record[:verdict]}" do
        result, revised = revise(record[:code])
        expect(result[:success]).to be(true)
        expect(revised).not_to be_nil
        expect(Digest::SHA256.hexdigest(revised)).to eq(record[:revised_sha256])

        outcome = evaluate(revised)
        expect(outcome[:historical]).to eq(record[:historical])

        baseline = evaluate(source)
        expect(classify(outcome: outcome, baseline_raw: baseline[:raw])).to eq(record[:verdict])
      end
    end

    it 'refuses a byte-identical no-op edit at the editor boundary' do
      result, = revise(STATEMENT)
      expect(result).to include(success: false, reason: :invalid_edit)
    end

    it 'accepts the useful repair through the actual scope validation' do
      record = RECORDED.fetch(:useful)
      _, revised = revise(record[:code])
      candidate = { SOURCE_PATH => revised }
      scope = runtime_scope
      candy = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new
      expect(candy.allowed?(sources: sources, candidate: candidate,
                            edits: [{ path: SOURCE_PATH, before: STATEMENT, after: record[:code] }],
                            scope: scope)).to be(true)
    end

    it 'rejects an out-of-scope edit through the scope validation' do
      record = RECORDED.fetch(:useful)
      _, revised = revise(record[:code])
      candidate = { SOURCE_PATH => revised }
      out_of_scope = runtime_scope
      out_of_scope[:statements] = [{ method: 'feedback_input', line: 203,
                                     sha256: Digest::SHA256.hexdigest('data.merge!(@direct_record.fetch(:measures).slice(:retain, :repair))') }]
      candy = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new
      expect(candy.allowed?(sources: sources, candidate: candidate,
                            edits: [{ path: SOURCE_PATH, before: STATEMENT, after: record[:code] }],
                            scope: out_of_scope)).to be(false)
    end

    it 'communicates the action and obligations exactly once, including a changed obligation set' do
      record = RECORDED.fetch(:useful)
      _, revised = revise(record[:code])
      outcome = evaluate(revised)
      expect(outcome[:exactly_once]).to be(true)
      expect(outcome[:action_exactly_once]).to be(true)
      expect(outcome[:within_byte_limit]).to be(true)

      changed = evaluate(revised, retained: measured_feedback[:retained_checks] + ['f' * 64])
      expect(changed[:exactly_once]).to be(true)
      expect(changed[:action_exactly_once]).to be(true)
      expect(changed[:within_byte_limit]).to be(true)
      expect(classify(outcome: changed, baseline_raw: nil)).to eq(:meaningful)
    end
  end
end
