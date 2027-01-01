# frozen_string_literal: true

require 'digest/sha2'
require 'tmpdir'
require 'legion/json'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_visibility/qualification'
require 'legion/extensions/mind_growth/contract/templates/sibling_visibility_cases'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'
require 'legion/extensions/mind_growth/helpers/sibling_qualification'
require_relative '../../../../support/sibling_visibility_case_controls'

RSpec.describe Legion::Extensions::MindGrowth::Contract::Templates::SiblingVisibilityCases do
  let(:all_cases) { described_class.cases + described_class.confirmation_cases }
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  # Features are shared across the codegen_sibling_v1 feature set.
  let(:base_definition) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling::DEFINITION }
  let(:visibility_recipe) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingVisibility::FEEDBACK }
  let(:editor) { Legion::Extensions::Codegen::Client.new }

  before do
    available = Legion::Extensions::Exec::Helpers::IsolatedRuby.sandbox_available?
    expect(available).to be(true) if RUBY_PLATFORM.include?('darwin')
    skip 'native isolation unavailable' unless available
  end

  def verify_case(entry:, source:)
    metadata = entry.fetch(:metadata)
    sealed = entry.fetch(:files).fetch(:sealed_data_file).fetch(:bytes)
    Dir.mktmpdir('visibility-transfer-vectors-') do |directory|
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

  it 'exposes a genuinely inaccessible call through the native B repair on every disjoint transfer and confirmation input' do
    inputs = all_cases.map do |entry|
      scope = Legion::JSON.load(entry.fetch(:files).fetch(:scope_file).fetch(:bytes))
      { code: entry.fetch(:files).fetch(:source_file).fetch(:bytes), siblings: scope.fetch(:public_siblings) }
    end
    expected = inputs.map do |input|
      input.fetch(:siblings).map do |sibling|
        namespace = Module.new
        namespace.module_eval(sibling.fetch(:source))
        object = namespace.const_get(namespace.constants(false).fetch(0), false)

        # Find the first nonpublic instance method in the extend-self module body.
        body = Prism.parse(sibling[:source]).value.statements.body.first.body.body.drop(1)
        visibility = :public
        target = nil
        body.each do |node|
          case node
          when Prism::CallNode then visibility = node.name
          when Prism::DefNode
            if node.receiver.nil? && visibility != :public
              target = node
              break
            end
          end
        end
        expect(target).not_to be_nil
        expect(object).not_to respond_to(target.name)
        target.name.to_s
      end
    end
    feature = base_definition.fetch(:features).fetch('feedback')
    root = Gem.loaded_specs.fetch('lex-codegen').full_gem_path
    source = File.binread(File.join(root, feature[:path]))
    edit = { path: feature[:path], before: visibility_recipe[:original], after: visibility_recipe[:controls][:known_good] }
    repaired = editor.apply_proposal(sources: { feature[:path] => source }, edits: [edit])
    expect(repaired[:success]).to be(true)
    before_obs = helpers::SiblingQualification.observe(role: 'feedback', source: source, inputs: inputs).fetch(:outputs)
    after_obs = helpers::SiblingQualification.observe(role: 'feedback', source: repaired.fetch(:sources).fetch(feature[:path]), inputs: inputs).fetch(:outputs)
    expect(before_obs).to eq(Array.new(all_cases.size) { [] })
    expect(after_obs).to eq(expected)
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
        edit = { path: 'source.rb', before: method.body.slice, after: SiblingVisibilityCaseControls.body(case_id: entry[:case_id], correct: correct) }
        repaired = editor.apply_proposal(sources: { 'source.rb' => source }, edits: [edit])
        expect(repaired[:success]).to be(true), -> { repaired.inspect }
        grade = verify_case(entry: entry, source: repaired.fetch(:sources).fetch('source.rb'))
        expect(grade).to include(case_id: entry[:case_id], status: 'assessed', passed: correct), -> { grade.inspect }
        expect(grade.fetch(:checks)).to eq(checks.map { |id| { id: id, passed: correct || protected_ids.include?(id) } })
      end
    end
  end
end
