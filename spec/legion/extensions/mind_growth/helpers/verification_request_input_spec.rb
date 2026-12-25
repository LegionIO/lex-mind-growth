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
      local_context: { span: { first_line: 2, last_line: 5 }, structural_symbol_keys: false } }
  end
  let(:point) do
    editor = Class.new { include Legion::Extensions::Codegen::Helpers::StatementEditor }.new
    editor.statement_at(sources: { path => source }, path: path, line: 4).merge(method: 'call')
  end
  let(:proof) do
    { kind: 'evaluation', id: 'a' * 64, scope: { objective: scope[:task] }, counts: { examples: 2, failures: 1, pending: 0 },
      execution: { stages: { specs: { evidence: { examples: [{ id: 'b' * 64, status: 'failed' }, { id: 'c' * 64, status: 'passed' }] } } } } }
  end

  around do |example|
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { input_bytes: 4096 } } }) { example.run }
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
end
