# frozen_string_literal: true

require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope do
  let(:editor_class) do
    Class.new do
      include Legion::Extensions::Codegen::Helpers::Proposal
      include Legion::Extensions::Codegen::Helpers::StatementEditor
    end
  end
  let(:path) { 'input.rb' }
  let(:statement) { 'data = context.merge(counterexample: detail)' }
  let(:source) { "module Input\n  def build(context, detail)\n    #{statement}\n    data\n  end\nend\n" }
  let(:sources) { { path => source } }
  let(:scope) do
    { path: path, source_sha256: Digest::SHA256.hexdigest(source), task: 'Preserve the independent feedback data.',
      statements: [{ method: 'build', line: 3, sha256: Digest::SHA256.hexdigest(statement) }] }
  end

  before { stub_const('Legion::Extensions::Codegen::Client', editor_class) }

  def allowed(after:, before: statement, manifest: scope)
    edit = { path: path, before: before, after: after }
    result = editor_class.new.apply_proposal(sources: sources, edits: [edit])
    described_class.new.allowed?(sources: sources, candidate: result[:sources], edits: [edit], scope: manifest)
  end

  it 'uses native exact statement identities in the declared existing method' do
    points = described_class.new.descriptors(sources: sources, scope: scope)
    expect(points.first).to include(method: 'build', statement: include(line: 3, text: statement))
    expect(allowed(after: 'data = context.merge(counterexample: detail, retained: context.keys)')).to be(true)
  end

  it 'rejects changed source, statement digests and a different containing method' do
    expect(described_class.new.descriptors(sources: sources, scope: scope.merge(source_sha256: 'a' * 64))).to be_nil
    selector = scope[:statements].first.merge(sha256: 'b' * 64)
    expect(described_class.new.descriptors(sources: sources, scope: scope.merge(statements: [selector]))).to be_nil
    expect(described_class.new.descriptors(sources: sources, scope: scope.merge(statements: [selector.merge(method: 'other')]))).to be_nil
  end

  it 'preserves signatures and all unselected statements' do
    expect(allowed(before: 'def build(context, detail)', after: 'def build(context)')).to be(false)
    expect(allowed(before: "    data\n", after: "    nil\n")).to be(false)
  end

  it 'rejects new state mutation, constants and control transfer' do
    expect(allowed(after: '@data = context')).to be(false)
    expect(allowed(after: 'data = Object.new')).to be(false)
    expect(allowed(after: 'return context')).to be(false)
  end

  it 'rejects duplicate selectors instead of expanding the authorized area' do
    expect(described_class.new.descriptors(sources: sources, scope: scope.merge(statements: scope[:statements] * 2))).to be_nil
  end
end
