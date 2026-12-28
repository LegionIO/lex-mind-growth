# frozen_string_literal: true

require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/mind_growth/helpers/task_method_context'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::TaskMethodContext do
  let(:editor_class) { Class.new { include Legion::Extensions::Codegen::Helpers::StatementEditor } }
  let(:path) { 'lib/context_input.rb' }
  let(:source) { "module ContextInput\n  def build(input)\n    data = input.fetch(:value)\n    data\n  end\nend\n" }

  before { stub_const('Legion::Extensions::Codegen::Client', editor_class) }

  def inputs(text: source)
    line = text.lines.index { |row| row.strip == 'data = input.fetch(:value)' } + 1
    point = editor_class.new.statement_at(sources: { path => text }, path: path, line: line)
    selector = { method: 'build', line: line, sha256: Digest::SHA256.hexdigest(point[:statement][:text]) }
    checksum = Digest::SHA256.hexdigest(text)
    scope = { path: path, source_sha256: checksum, task: 'Preserve the public behavior.', statements: [selector] }
    grant = { path: path, source_sha256: checksum, selector: selector,
              span: point[:region].slice(:first_line, :last_line), excerpt_sha256: Digest::SHA256.hexdigest(point[:region][:before]) }
    { sources: { path => text }, scope: scope, grant: grant }
  end

  it 'returns exactly the pinned native Codegen method bytes as independent immutable data' do
    arguments = inputs
    point = editor_class.new.statement_at(sources: arguments[:sources], path: path, line: 3)
    result = described_class.new.build(**arguments)
    expect(result).to eq(arguments[:grant].merge(excerpt: point[:region][:before]))
    expect(result[:excerpt]).not_to end_with("\n")
    expect(result).to be_frozen
    expect(result[:selector]).to be_frozen
    expect(result[:excerpt]).to be_frozen
    expect(arguments[:grant]).not_to be_frozen
  end

  it 'rejects mismatched source, selector, span, path, supplied text and newline-byte pins' do
    arguments = inputs
    grant = arguments[:grant]
    invalid = [grant.merge(source_sha256: 'a' * 64), grant.merge(path: 'private/other.rb'),
               grant.merge(selector: grant[:selector].merge(line: 4)), grant.merge(span: { first_line: 1, last_line: 6 }),
               grant.merge(text: 'unapproved'), grant.merge(excerpt_sha256: Digest::SHA256.hexdigest("#{described_class.new.build(**arguments)[:excerpt]}\n"))]
    invalid.each { |value| expect(described_class.new.build(**arguments, grant: value)).to be_nil }
  end

  it 'preserves the complete pinned method when its optional keywords default to literal nil' do
    text = source.sub('build(input)', 'build(input: nil, work_item: nil, **, &review)')
    arguments = inputs(text: text)
    expect(described_class.new.build(**arguments)).to eq(arguments[:grant].merge(excerpt: text.lines[1..4].join.chomp))
  end

  it 'refuses values, expressions and defaults outside the method keyword list' do
    variants = [source.sub('build(input)', 'build(input = :private_default)'),
                source.sub('build(input)', 'build(input = nil)'),
                source.sub('build(input)', 'build(input, option: private_reader)'),
                source.sub('build(input)', 'build(input, option: :nil)'),
                source.sub("    data\n", "    input.each do |entry: nil|\n      entry\n    end\n    data\n"),
                source.sub('build(input)', 'build(input, option: :private_default)'),
                source.sub("    data\n", "    input.each do |entry = :private_default|\n      entry\n    end\n    data\n")]
    variants.each { |text| expect(described_class.new.build(**inputs(text: text))).to be_nil }
  end

  it 'refuses nested definitions rather than projecting another method' do
    text = source.sub("    data\n", "    def hidden(other)\n      private_reader(other)\n    end\n    data\n")
    expect(described_class.new.build(**inputs(text: text))).to be_nil
  end
end
