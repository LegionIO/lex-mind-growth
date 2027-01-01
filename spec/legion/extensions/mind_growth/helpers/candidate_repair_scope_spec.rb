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

  context 'with authorized read-only local context' do
    let(:permission) { { span: { first_line: 2, last_line: 5 }, structural_symbol_keys: false } }
    let(:context_scope) { scope.merge(local_context: permission) }

    it 'admits the datum read and actual JSON byte comparison only with the capability' do
      after = 'data = context.merge(api_version: @permitted_local_context[:schema_version], ' \
              'fits: json_dump(detail).bytesize <= @permitted_local_context[:constraints][:input_byte_limit])'
      expect(described_class.new.descriptors(sources: sources, scope: context_scope)).not_to be_nil
      expect(allowed(after: after, manifest: context_scope)).to be(true)
      expect(allowed(after: after)).to be(false)
    end

    it 'defaults omitted structural symbol permission while preserving the scoped span' do
      text = <<~RUBY
        module Input
          def build(context, detail)
            data = context[:field]
            data
          end
        end
      RUBY
      statement = 'data = context[:field]'
      selector = { method: 'build', line: 3, sha256: Digest::SHA256.hexdigest(statement) }
      manifest = { path: path, source_sha256: Digest::SHA256.hexdigest(text), task: scope[:task],
                   statements: [selector], local_context: { span: { first_line: 2, last_line: 5 } } }

      expect(described_class.new.descriptors(sources: { path => text }, scope: manifest)).not_to be_nil
    end

    it 'rejects a widened span, extra permission fields and nonboolean grants' do
      [permission.merge(span: { first_line: 1, last_line: 6 }), permission.merge(ranked: true),
       permission.merge(structural_symbol_keys: nil)].each do |invalid|
        expect(described_class.new.descriptors(sources: sources, scope: context_scope.merge(local_context: invalid))).to be_nil
      end
    end

    it 'keeps state writes, reflection, I/O and new mutators outside the grant' do
      ['@permitted_local_context = context', 'data = @unapproved_context', 'data = context.public_send(:keys)',
       'data = File.read(path)', 'data = context.merge!(counterexample: detail)'].each do |after|
        expect(allowed(after: after, manifest: context_scope)).to be(false)
      end
    end

    it 'admits explicit membership comparison while keeping new unary negation outside the grant' do
      expect(allowed(after: 'data = context.merge(absent: context.keys.include?(:field) == false)', manifest: context_scope)).to be(true)
      expect(allowed(after: 'data = context.merge(absent: !context.keys.include?(:field))', manifest: context_scope)).to be(false)
    end

    it 'declares only schema and names from the approved method, without values or task text' do
      text = described_class.new.read_context_instructions(scope: context_scope, sources: sources)
      expect(text).to include('deeply frozen Ruby Hash with Symbol keys', 'source_text: String or nil', 'input_byte_limit: Integer')
      expect(text).to include('Existing local identifiers in this approved method: context, data, detail.', 'json_dump')
      expect(text).to include('no CR or LF characters, no semicolon, and no leading or trailing whitespace')
      expect(text).not_to include(statement, path, scope[:task], scope[:source_sha256])
      expect(described_class.new.read_context_instructions(scope: scope, sources: sources)).to be_nil
    end

    it 'retains the native one-line, no-semicolon and exact outer-whitespace replacement boundary' do
      [" #{statement}", "#{statement} ", "#{statement}\n", "#{statement}\r", "#{statement};"].each do |after|
        expect(allowed(after: after, manifest: context_scope)).to be(false)
      end
    end

    context 'when the method later mutates a local container' do
      let(:source) { "module Input\n  def build(context, detail)\n    #{statement}\n    data[:seen] = detail\n    data\n  end\nend\n" }
      let(:permission) { { span: { first_line: 2, last_line: 6 }, structural_symbol_keys: false } }

      it 'rejects aliasing protected data into that local and admits fresh containers' do
        expect(allowed(after: 'data = @permitted_local_context', manifest: context_scope)).to be(false)
        expect(allowed(after: 'data = context.merge(api_version: @permitted_local_context[:schema_version])', manifest: context_scope)).to be(true)
        expect(allowed(after: 'data[:other] = detail', manifest: context_scope)).to be(false)
      end

      it 'retains an existing selected local mutator without permitting a protected alias' do
        selected = 'data[:seen] = detail'
        selector = { method: 'build', line: 4, sha256: Digest::SHA256.hexdigest(selected) }
        manifest = context_scope.merge(statements: [selector])
        expect(allowed(before: selected, after: 'data[:seen] = context.keys', manifest: manifest)).to be(true)
        expect(allowed(before: selected, after: 'begin; data = @permitted_local_context; data[:seen] = detail; end', manifest: manifest)).to be(false)
      end
    end

    context 'when unselected statements call other helpers' do
      let(:source) do
        "module Input\n  def build(context, detail)\n    #{statement}\n    feedback_input(context: data)\n    unrelated_read\n    data\n  end\nend\n"
      end
      let(:permission) { { span: { first_line: 2, last_line: 7 }, structural_symbol_keys: false } }

      it 'does not grant surrounding helper calls or the protected handoff' do
        expect(allowed(after: 'data = feedback_input(context: context)', manifest: context_scope)).to be(false)
        expect(allowed(after: 'data = unrelated_read', manifest: context_scope)).to be(false)
        text = described_class.new.read_context_instructions(scope: context_scope, sources: sources)
        expect(text).not_to include('feedback_input', 'unrelated_read')
      end
    end
  end
end
