# frozen_string_literal: true

require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/contract/template_catalog'
require 'legion/extensions/mind_growth/contract/failure_separation'

RSpec.describe 'Independent sibling repairs on a selected parent' do
  let(:templates) { Legion::Extensions::MindGrowth::Contract::Templates }
  let(:validator) { Legion::Extensions::MindGrowth::Contract::Validation.new }
  let(:codegen) { File.realpath(Gem.loaded_specs.fetch('lex-codegen').full_gem_path) }
  let(:root) { File.realpath(Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path) }
  let(:editor) { Legion::Extensions::Codegen::Client.new }

  def apply_control(source:, path:, recipe:)
    edit = { path: path, before: recipe.fetch(:original), after: recipe.dig(:controls, :known_good) }
    applied = editor.apply_proposal(sources: { path => source }, edits: [edit])
    expect(applied[:success]).to be(true), -> { applied.inspect }
    applied.fetch(:sources).fetch(path)
  end

  orders = %i[aliases visibility]
  %i[context feedback].each do |role|
    orders.each do |first|
      it "preserves #{first} on a subsequent #{role} repair and rejects a replacement that silently drops it" do
        earlier = templates::CodegenSiblingAliases
        later = templates::CodegenSiblingVisibility
        earlier, later = later, earlier if first == :visibility
        prior = earlier::DEFINITION.fetch(:roles).fetch(role)
        feature = earlier::DEFINITION.fetch(:features).fetch(role.to_s)
        path = feature.fetch(:path)
        base = File.binread(File.join(codegen, path))
        parent = apply_control(source: base, path: path, recipe: prior)
        recipe = later.recipe_for_parent(role: role, parent: parent)
        proof = Legion::Extensions::MindGrowth::Contract::FailureSeparation.new(gem_root: root).compare(
          role: role, feature: feature, parent: parent, candidate: recipe, prior: prior
        )
        expect(proof).to include(status: :distinct, reason: :prior_behavior_restored), -> { proof.inspect }
        expect(proof.dig(:observations, :candidate_repaired, :checks).values).to all(eq(:passed))
        expect(proof.dig(:observations, :prior_after_candidate, :checks).values).to all(eq(:passed))

        # A clean-checkout control fixes the new problem but loses the old one.
        dropped = apply_control(source: base, path: path, recipe: later::DEFINITION.fetch(:roles).fetch(role))
        grade = if role == :context
                  validator.evaluate_candidate(a_spec: recipe.fetch(:spec), candidate_bytes: dropped, gem_root: root)
                else
                  validator.baseline_b(b_spec: recipe.fetch(:spec), parent_bytes: dropped, gem_root: root)
                end
        expect(grade).to include(exit_code: 1, pending_count: 0, errors_outside_examples: 0)
        failed = grade.fetch(:evidence).select { |row| row[:status] == :failed }
        expect(failed).not_to be_empty
        expect(failed).to all(include(rspec_id: match(/\[4:\d+\]\z/), exception_class: 'RSpec::Expectations::ExpectationNotMetError'))
      end
    end
  end
end
