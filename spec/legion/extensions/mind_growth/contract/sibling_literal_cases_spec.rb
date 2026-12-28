# frozen_string_literal: true

require 'digest/sha2'
require 'tmpdir'
require 'legion/json'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_literals'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'
require 'legion/extensions/mind_growth/helpers/sibling_qualification'
require_relative '../../../../support/sibling_literal_case_controls'

RSpec.describe Legion::Extensions::MindGrowth::Contract::Templates::SiblingLiteralCases do
  let(:all_cases) { described_class.cases + described_class.confirmation_cases }
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:definition) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingLiterals::DEFINITION }
  let(:editor) { Legion::Extensions::Codegen::Client.new }

  before do
    available = Legion::Extensions::Exec::Helpers::IsolatedRuby.sandbox_available?
    expect(available).to be(true) if RUBY_PLATFORM.include?('darwin')
    skip 'native isolation unavailable' unless available
  end

  def verify_case(entry:, source:)
    metadata = entry.fetch(:metadata)
    sealed = entry.fetch(:files).fetch(:sealed_data_file).fetch(:bytes)
    Dir.mktmpdir('literal-transfer-vectors-') do |directory|
      path = File.join(File.realpath(directory), 'sealed.json')
      File.binwrite(path, sealed)
      helpers::TransferVerifier.verify_staged(
        case_id: entry.fetch(:case_id), module_name: metadata.fetch(:owner),
        required_checks: metadata.fetch(:required_checks), regression_checks: metadata.fetch(:regression_checks),
        required_vectors: metadata.fetch(:required_vectors), source: source, source_sha256: Digest::SHA256.hexdigest(source),
        sealed_data: { path: path, sha256: Digest::SHA256.hexdigest(sealed) }
      )
    end
  end

  it 'exposes a genuinely unavailable call through the native B repair on every disjoint transfer and confirmation input' do
    inputs = all_cases.map do |entry|
      scope = Legion::JSON.load(entry.fetch(:files).fetch(:scope_file).fetch(:bytes))
      { code: entry.fetch(:files).fetch(:source_file).fetch(:bytes), siblings: scope.fetch(:public_siblings) }
    end
    expected = inputs.map do |input|
      input.fetch(:siblings).map do |sibling|
        namespace = Module.new
        namespace.module_eval(sibling.fetch(:source))
        object = namespace.const_get(namespace.constants(false).fetch(0), false)
        literal = Prism.parse(sibling[:source]).value.breadth_first_search { |node| node.is_a?(Prism::StringNode) }
        declaration = Prism.parse(literal.unescaped).value.breadth_first_search { |node| node.is_a?(Prism::DefNode) }
        expect(object).not_to respond_to(declaration.name)
        declaration.name.to_s
      end
    end
    feature = definition.fetch(:features).fetch('feedback')
    recipe = definition.fetch(:roles).fetch(:feedback)
    root = Gem.loaded_specs.fetch('lex-codegen').full_gem_path
    source = File.binread(File.join(root, feature[:path]))
    edit = { path: feature[:path], before: recipe[:original], after: recipe[:controls][:known_good] }
    repaired = editor.apply_proposal(sources: { feature[:path] => source }, edits: [edit])
    expect(repaired[:success]).to be(true)
    before = helpers::SiblingQualification.observe(role: 'feedback', source: source, inputs: inputs).fetch(:outputs)
    after = helpers::SiblingQualification.observe(role: 'feedback', source: repaired.fetch(:sources).fetch(feature[:path]), inputs: inputs).fetch(:outputs)
    expect(before).to eq(Array.new(all_cases.size) { [] })
    expect(after).to eq(expected)
  end

  it 'scores real baseline failures, preserves protected behavior and accepts only the repaired native client behavior' do
    correctness = [false, true]
    all_cases.each do |entry|
      source = entry.fetch(:files).fetch(:source_file).fetch(:bytes)
      baseline = verify_case(entry: entry, source: source)
      expect(baseline).to include(case_id: entry[:case_id], status: 'assessed'), -> { baseline.inspect }
      checks = entry.fetch(:metadata).fetch(:required_checks)
      protected_ids = entry.fetch(:metadata).fetch(:regression_checks)
      expect(baseline.fetch(:checks)).to eq(checks.map { |id| { id: id, passed: protected_ids.include?(id) } })

      method = Prism.parse(source).value.breadth_first_search { |node| node.is_a?(Prism::DefNode) && node.name == :call }
      correctness.each do |correct|
        edit = { path: 'source.rb', before: method.body.slice, after: SiblingLiteralCaseControls.body(case_id: entry[:case_id], correct: correct) }
        repaired = editor.apply_proposal(sources: { 'source.rb' => source }, edits: [edit])
        expect(repaired[:success]).to be(true), -> { repaired.inspect }
        grade = verify_case(entry: entry, source: repaired.fetch(:sources).fetch('source.rb'))
        expect(grade).to include(case_id: entry[:case_id], status: 'assessed', passed: correct), -> { grade.inspect }
        expect(grade.fetch(:checks)).to eq(checks.map { |id| { id: id, passed: correct || protected_ids.include?(id) } })
      end
    end
  end
end
