# frozen_string_literal: true

require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_literals'
require 'legion/extensions/mind_growth/contract/failure_separation'

RSpec.describe Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingLiterals, 'retained parent qualification' do
  let(:existing) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling::DEFINITION }
  let(:definition) { described_class::DEFINITION }
  let(:codegen_root) { File.realpath(Gem.loaded_specs.fetch('lex-codegen').full_gem_path) }
  let(:growth_root) { File.realpath(Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path) }
  let(:editor) { Legion::Extensions::Codegen::Client.new }
  let(:all_passed_checks) do
    (1..2).flat_map { |group| (1..3).map { |index| ["./spec/generated_spec.rb[#{group}:#{index}]", :passed] } }.to_h
  end

  def restored_parent(role:)
    feature = existing.fetch(:features).fetch(role.to_s)
    prior = existing.fetch(:roles).fetch(role)
    source = File.binread(File.join(codegen_root, feature.fetch(:path)))
    edit = { path: feature.fetch(:path), before: prior.fetch(:original), after: prior.fetch(:controls).fetch(:known_good) }
    result = editor.apply_proposal(sources: { feature.fetch(:path) => source }, edits: [edit])
    expect(result[:success]).to be(true)
    result.fetch(:sources).fetch(feature.fetch(:path))
  end

  %i[context feedback].each do |role|
    it "qualifies the new #{role} failure on the restored parent without dropping the prior obligations" do
      parent = restored_parent(role: role)
      recipe = described_class.recipe_for_parent(role: role, parent: parent)
      proof = Legion::Extensions::MindGrowth::Contract::FailureSeparation.new(gem_root: growth_root).compare(
        role: role, feature: definition.fetch(:features).fetch(role.to_s), parent: parent,
        candidate: recipe, prior: existing.fetch(:roles).fetch(role)
      )
      expect(proof).to include(status: :distinct, reason: :prior_behavior_restored), -> { proof.inspect }
      checks = proof.fetch(:observations).fetch(:candidate_repaired).fetch(:checks)
      expect(checks).to eq(all_passed_checks)
      expect(proof.dig(:observations, :prior_after_candidate, :checks).values).to all(eq(:passed))
    end
  end

  it 'rejects a literal repair that silently removes an already restored accessor declaration' do
    parent = restored_parent(role: :context)
    recipe = described_class.recipe_for_parent(role: :context, parent: parent)
    feature = definition.fetch(:features).fetch('context')
    edit = { path: feature.fetch(:path), before: recipe.fetch(:original),
             after: definition.fetch(:roles).fetch(:context).fetch(:controls).fetch(:known_good) }
    result = editor.apply_proposal(sources: { feature.fetch(:path) => parent }, edits: [edit])
    expect(result[:success]).to be(true)
    grade = Legion::Extensions::MindGrowth::Contract::Validation.new.evaluate_candidate(
      a_spec: recipe.fetch(:spec), candidate_bytes: result.fetch(:sources).fetch(feature.fetch(:path)), gem_root: growth_root
    )
    expect(grade).to include(status: :rejected, exit_code: 1, errors_outside_examples: 0, pending_count: 0)
    expect(grade.fetch(:checks)).to eq(all_passed_checks.merge('./spec/generated_spec.rb[2:1]' => :failed))
  end
end
