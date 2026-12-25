# frozen_string_literal: true

require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/mind_growth/helpers/canary'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::VerificationRequestInput do
  let(:canary) { Legion::Extensions::MindGrowth::Helpers::Canary.new }
  let(:path) { 'approved/local_context_input.rb' }
  let(:source) do
    <<~RUBY
      module LocalContextInput
        def self.call(input, sink)
          bound = input.value
          sink.call(bound)
        end
      end
    RUBY
  end
  let(:scope) do
    { path: path, source_sha256: Digest::SHA256.hexdigest(source), task: 'Preserve the approved request.',
      statements: [{ method: 'call', line: 4, sha256: Digest::SHA256.hexdigest('sink.call(bound)') }],
      local_context: { span: { first_line: 2, last_line: 5 }, structural_symbol_keys: false } }
  end
  let(:identity) { { kind: 'evaluation', id: 'a' * 64 } }
  let(:request) { { mode: 'baseline', path: path } }
  let(:point) do
    editor = Class.new { include Legion::Extensions::Codegen::Helpers::StatementEditor }.new
    editor.statement_at(sources: { path => source }, path: path, line: 4).merge(method: 'call')
  end
  let(:proof) do
    { kind: 'evaluation', id: 'a' * 64, request: request, sources: { path => source }, scope: { objective: scope[:task] },
      counts: { examples: 2, failures: 1, pending: 0 },
      execution: { stages: { specs: { evidence: { examples: [{ id: 'b' * 64, status: 'failed' }, { id: 'c' * 64, status: 'passed' }] } } } } }
  end

  around do |example|
    settings = { canary_limits: { input_bytes: 4096 }, local_verification: { enabled: true, request: request,
                                                                         repair: { enabled: true, scope: scope } } }
    Legion::Settings.with_overlay(extensions: { mind_growth: settings }) { example.run }
  end

  before do
    canary.send(:prepare_verification_input, proof: proof, scope: scope, sources: { path => source }, points: [point])
  end

  it 'prepares the actual neutral datum without changing the builder output' do
    original = canary.send(:request_input)
    expect(canary.send(:prepare_permitted_local_context, scope: scope, point: point)).to be(true)
    datum = canary.instance_variable_get(:@permitted_local_context)
    expect(datum.dig(:source, :sha256)).to eq(Digest::SHA256.hexdigest(source))
    expect(datum.dig(:constraints, :input_byte_limit)).to eq(4096)
    expect(datum).to be_frozen
    expect(datum[:statements].filter_map { |row| row[:source_text] }).to include('bound = input.value')
    expect(canary.send(:request_input)).to eq(original)
    expect(original).not_to include('bound = input.value')
    mechanism = canary.send(:verification_input_mechanism)
    expect(mechanism.dig(:permitted_local_context, :facts_sha256)).to eq(Digest::SHA256.hexdigest(Legion::JSON.dump(datum)))
    expect(Legion::JSON.dump(mechanism)).not_to include('bound = input.value')
  end

  it 'clears the datum when the approved scope has no capability' do
    expect(canary.send(:prepare_permitted_local_context, scope: scope, point: point)).to be(true)
    expect(canary.send(:prepare_permitted_local_context, scope: scope.except(:local_context), point: point)).to be(true)
    expect(canary.instance_variable_get(:@permitted_local_context)).to be_nil
    expect(canary.send(:verification_input_mechanism)).not_to have_key(:permitted_local_context)
  end

  it 'rejects a capability that does not cover the exact approved method' do
    invalid = scope.merge(local_context: scope[:local_context].merge(span: { first_line: 2, last_line: 4 }))
    expect(canary.send(:prepare_permitted_local_context, scope: invalid, point: point)).to be(false)
    expect(canary.instance_variable_get(:@permitted_local_context)).to be_nil
  end

  it 'rejects undeclared capability fields without retaining old data' do
    expect(canary.send(:prepare_permitted_local_context, scope: scope, point: point)).to be(true)
    invalid = scope.merge(local_context: scope[:local_context].merge(relevant: true))
    expect(canary.send(:prepare_permitted_local_context, scope: invalid, point: point)).to be(false)
    expect(canary.instance_variable_get(:@permitted_local_context)).to be_nil
  end

  context 'with optional authenticated rejected history' do
    let(:reference) { { kind: 'verification', id: 'd' * 64, record_sha256: 'e' * 64 } }
    let(:history_reader) { instance_double(Legion::Extensions::MindGrowth::Helpers::RejectedRepairHistory) }
    let(:projection) do
      { source: 'independent_rejected_repair', reference: reference,
        original_parent: { kind: 'evaluation', id: 'f' * 64, record_sha256: '0' * 64 },
        generation: { id: '1' * 64, artifact_sha256: '2' * 64, request_id: 'unit-prior-request' },
        target: { path: path, source_sha256: scope[:source_sha256] },
        edits: [{ path: path, method: 'call', line: 4, before_sha256: scope[:statements][0][:sha256],
                  before: 'sink.call(bound)', after: 'sink.call(bound.to_s)' }],
        outcome: { stage: 'specs', verdict: 'revise', qualified: false, approved: false,
                   before_counts: { examples: 2, failures: 1, pending: 0 }, after_counts: { examples: 2, failures: 1, pending: 0 },
                   checks: [{ id: 'b' * 64, before_status: 'failed', after_status: 'passed' },
                            { id: 'c' * 64, before_status: 'passed', after_status: 'failed' }] } }.freeze
    end

    before do
      editor = Class.new { include Legion::Extensions::Codegen::Helpers::StatementEditor }
      stub_const('Legion::Extensions::Codegen::Client', editor)
      evaluation_reader = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification)
      allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(evaluation_reader)
      allow(evaluation_reader).to receive(:execution_evidence).with(**identity).and_return(proof)
      allow(Legion::Extensions::MindGrowth::Helpers::RejectedRepairHistory).to receive(:new).and_return(history_reader)
      allow(history_reader).to receive(:read).with(reference: reference, parent: identity).and_return(projection)
    end

    it 'retains the exact prior input when no history reference is configured' do
      original = canary.send(:request_input)
      result = canary.verification_request_input(parent: identity, scope: scope)
      expect(result).to include(success: true, input: original)
      expect(result[:mechanism]).not_to have_key(:rejected_history)
      expect(result[:mechanism]).not_to have_key(:task_context)
      expect(history_reader).not_to have_received(:read)
    end

    context 'with an explicit canonical public method grant' do
      let(:context_grant) do
        { path: path, source_sha256: scope[:source_sha256], selector: scope[:statements].first,
          span: scope[:local_context][:span], excerpt_sha256: Digest::SHA256.hexdigest(point[:region][:before]) }
      end
      let(:request) { super().merge(source_layout: 'canonical', task_context: context_grant) }
      let(:method_projection) { context_grant.merge(excerpt: point[:region][:before]) }

      it 'passes only the exact verified original method through the builder with immutable tuple identity' do
        result = canary.verification_request_input(parent: identity, scope: scope)
        expect(result[:success]).to be(true)
        document = Legion::JSON.load(result[:input])
        expect(document.dig(:evidence, :task_context)).to eq(method_projection)
        expect(document.dig(:counterexample, :parent)).to eq(identity)
        expect(canary.instance_variable_get(:@sources)).to eq(path => source)
        expected = context_grant.merge(projection_sha256: Digest::SHA256.hexdigest(Legion::JSON.dump(method_projection)))
        expect(result[:mechanism][:task_context]).to eq(expected)
        expect(history_reader).not_to have_received(:read)
      end

      context 'with a false excerpt pin' do
        let(:context_grant) { super().merge(excerpt_sha256: '9' * 64) }

        it 'refuses the grant without falling back to other source bytes' do
          expect(canary.verification_request_input(parent: identity, scope: scope)).to include(success: false, reason: :invalid_task_context)
        end
      end

      it 'holds when the excerpt would displace required current feedback' do
        original = Legion::JSON.load(canary.send(:request_input))
        fallback = original.except(:counterexample, :retained_checks, :revision_requirement)
        fallback[:evidence] = fallback[:evidence].merge(task_context: method_projection)
        limit = Legion::JSON.dump(fallback).bytesize
        Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { input_bytes: limit } } }) do
          expect(canary.verification_request_input(parent: identity, scope: scope)).to include(success: false, reason: :task_context_displaces_feedback)
        end
      end

      context 'with the existing pinned rejected attempt' do
        let(:request) { super().merge(rejected_history: reference) }

        it 'keeps that history unchanged and separate from the new original-source context' do
          result = canary.verification_request_input(parent: identity, scope: scope)
          expect(result[:success]).to be(true)
          document = Legion::JSON.load(result[:input])
          expect(document.dig(:evidence, :rejected_history)).to eq(projection)
          expect(document.dig(:evidence, :task_context)).to eq(method_projection)
          expected = Digest::SHA256.hexdigest(Legion::JSON.dump(projection))
          expect(result[:mechanism].dig(:rejected_history, :projection_sha256)).to eq(expected)
        end
      end
    end

    context 'when the authorized request pins its prior rejection' do
      let(:request) { super().merge(rejected_history: reference) }

      it 'adds the authenticated attempt as information while retaining the fresh base and primary feedback' do
        result = canary.verification_request_input(parent: identity, scope: scope)
        expect(result[:success]).to be(true)
        document = Legion::JSON.load(result[:input])
        expect(document.dig(:evidence, :rejected_history)).to eq(projection)
        expect(document.dig(:counterexample, :parent)).to eq(identity)
        expect(document[:failed_checks]).to eq(['b' * 64])
        expect(canary.instance_variable_get(:@direct_grade)).to eq(identity[:id])
        expect(canary.instance_variable_get(:@sources)).to eq(path => source)
        expected = reference.merge(projection_sha256: Digest::SHA256.hexdigest(Legion::JSON.dump(projection)))
        expect(result[:mechanism][:rejected_history]).to eq(expected)
        expect(history_reader).to have_received(:read).with(reference: reference, parent: identity)
      end

      it 'holds visibly when the real reader refuses the historical reference' do
        allow(history_reader).to receive(:read).and_return(nil)
        expect(canary.verification_request_input(parent: identity, scope: scope)).to include(success: false, reason: :invalid_rejected_history)
      end

      it 'holds rather than enlarging the configured input bound for history' do
        large = projection.merge(edits: [{ path: path, before: 'sink.call(bound)', after: 'x' * 5000 }])
        allow(history_reader).to receive(:read).and_return(large)
        expect(canary.verification_request_input(parent: identity, scope: scope)).to include(success: false, reason: :rejected_history_too_large)
      end

      it 'holds rather than silently appending history after a builder drops it' do
        allow(canary).to receive(:request_input).and_wrap_original do |original|
          document = Legion::JSON.load(original.call)
          document[:evidence].delete(:rejected_history)
          Legion::JSON.dump(document)
        end
        expect(canary.verification_request_input(parent: identity, scope: scope)).to include(success: false, reason: :rejected_history_not_preserved)
      end

      it 'does not let history displace primary feedback through the original oversized-input fallback' do
        original = Legion::JSON.load(canary.send(:request_input))
        fallback = original.except(:counterexample, :retained_checks, :revision_requirement)
        fallback[:evidence] = fallback[:evidence].merge(rejected_history: projection)
        limit = Legion::JSON.dump(fallback).bytesize
        Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { input_bytes: limit } } }) do
          expect(canary.verification_request_input(parent: identity, scope: scope)).to include(success: false, reason: :rejected_history_displaces_feedback)
        end
      end
    end
  end
end
