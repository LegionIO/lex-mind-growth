# frozen_string_literal: true

require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_visibility'
require 'legion/extensions/mind_growth/contract/failure_separation'

RSpec.describe Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingVisibility, 'retained parent qualification' do
  let(:accessor_def) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling::DEFINITION }
  let(:heredoc_def) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingLiterals::DEFINITION }
  let(:definition) { described_class::DEFINITION }
  let(:codegen_root) { File.realpath(Gem.loaded_specs.fetch('lex-codegen').full_gem_path) }
  let(:growth_root) { File.realpath(Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path) }
  let(:editor) { Legion::Extensions::Codegen::Client.new }

  def restored_parent(role:, template:)
    prior = template.fetch(:roles).fetch(role)
    feature = template.fetch(:features).fetch(role.to_s)
    source = File.binread(File.join(codegen_root, feature.fetch(:path)))
    edit = { path: feature.fetch(:path), before: prior.fetch(:original), after: prior.fetch(:controls).fetch(:known_good) }
    result = editor.apply_proposal(sources: { feature.fetch(:path) => source }, edits: [edit])
    expect(result[:success]).to be(true)
    result.fetch(:sources).fetch(feature.fetch(:path))
  end

  roles = %i[context feedback]
  %i[accessor heredoc].each_with_index do |kind, prior_index|
    roles.each do |role|
      it "preserves the restored #{kind} #{role} behavior without promoting the other prior failure to a passing guard" do
        prior = kind == :accessor ? accessor_def : heredoc_def
        parent = restored_parent(role: role, template: prior)
        recipe = described_class.recipe_for_parent(role: role, parent: parent)
        observations = Legion::JSON.load(recipe.fetch(:additional_files).fetch(:retained_observations_file).fetch(:bytes))
        expect(observations).to include(source_sha256: Digest::SHA256.hexdigest(parent), role: role.to_s)
        expect(observations.fetch(:priors)[prior_index].fetch(:checks).values).to eq(%w[passed passed passed])
        expect(observations.fetch(:priors)[1 - prior_index].fetch(:checks).values).to eq(%w[failed passed passed])
        old_recipes = [accessor_def, heredoc_def].map { |previous| previous.fetch(:roles).fetch(role) }
        comparators = described_class.separation_priors_for_parent(role: role, parent: parent, priors: old_recipes)
        expect(comparators.size).to eq(old_recipes.size)
        comparators.each_with_index do |comparison, comparison_index|
          proof = Legion::Extensions::MindGrowth::Contract::FailureSeparation.new(gem_root: growth_root).compare(
            role: role, feature: definition.fetch(:features).fetch(role.to_s), parent: parent, candidate: recipe, prior: comparison
          )
          reason = comparison_index == prior_index ? :prior_behavior_restored : :independent_repairs
          expect(proof).to include(status: :distinct, reason: reason), -> { proof.inspect }
          expected = [5, kind == :accessor ? 3 : 2, kind == :heredoc ? 3 : 2].each_with_index.flat_map do |count, group|
            (1..count).map { |index| ["./spec/generated_spec.rb[#{group + 1}:#{index}]", :passed] }
          end.to_h
          expect(proof.dig(:observations, :candidate_repaired, :checks)).to eq(expected)
        end
      end
    end

    it "rejects a visibility repair that drops the already restored #{kind} behavior" do
      parent = restored_parent(role: :context, template: kind == :accessor ? accessor_def : heredoc_def)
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
      expect(grade.fetch(:checks)).to include("./spec/generated_spec.rb[#{prior_index + 2}:1]" => :failed)
    end
  end

  it 'does not silently discard a prior public-method regression while selecting passing guards' do
    feature = definition.fetch(:features).fetch('context')
    source = File.binread(File.join(codegen_root, feature.fetch(:path)))
    parent = source.sub(definition.fetch(:roles).fetch(:context).fetch(:original), 'declarations = []')
    expect { described_class.recipe_for_parent(role: :context, parent: parent) }
      .to raise_error(ArgumentError, 'invalid native retained-prior observation')
  end

  it 'rejects an unrecognized parent statement rather than authoring a replacement scope' do
    %i[context feedback].each do |role|
      feature = definition.fetch(:features).fetch(role.to_s)
      source = File.binread(File.join(codegen_root, feature.fetch(:path)))
      parent = source.sub(definition.fetch(:roles).fetch(role).fetch(:original), 'mangled_replacement = 42')
      expect { described_class.recipe_for_parent(role: role, parent: parent) }
        .to raise_error(ArgumentError, /ambiguous/)
    end
  end
end
