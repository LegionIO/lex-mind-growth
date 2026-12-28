# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/contract/validation'
require 'legion/extensions/mind_growth/contract/failure_separation'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
require_relative '../../../../support/sibling_literal_qualification'

RSpec.describe 'Independent sibling literal failures' do
  let(:existing) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling::DEFINITION }
  let(:validation) { Legion::Extensions::MindGrowth::Contract::Validation.new }
  let(:codegen_root) { File.realpath(Gem.loaded_specs.fetch('lex-codegen').full_gem_path) }
  let(:growth_root) { File.realpath(Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path) }
  let(:separation) { Legion::Extensions::MindGrowth::Contract::FailureSeparation.new(gem_root: growth_root) }
  let(:literal_recipes) do
    existing.fetch(:roles).transform_keys(&:to_sym).to_h do |role, recipe|
      [role, recipe.merge(SiblingLiteralQualificationFixture::RECIPES.fetch(role),
                          objective: 'Exclude literal-only method declarations without losing actual methods.')]
    end
  end
  let(:unrepaired_observations) { %i[candidate_baseline prior_baseline candidate_after_prior prior_after_candidate] }
  let(:repaired_observations) { %i[candidate_repaired prior_repaired] }

  def repair(role:, recipe:, spec:, source:, kind: :known_good)
    feature = existing.fetch(:features).fetch(role.to_s)
    line = source.lines.index { |text| text.strip == recipe.fetch(:original) }.succ
    scope = { target: feature, allowed_statement_lines: [line] }
    control = { line: line, original: recipe.fetch(:original), code: recipe.fetch(:controls).fetch(kind) }
    expect_admitted_control(feature: feature, source: source, control: control)
    if role == :context
      validation.repair(a_spec: spec, parent_bytes: source, gem_root: growth_root, scope: scope, control: control)
    else
      validation.repair_b(b_spec: spec, parent_bytes: source, gem_root: growth_root, scope: scope, control: control)
    end
  end

  def expect_admitted_control(feature:, source:, control:)
    definition = Prism.parse(source).value.breadth_first_search do |node|
      node.is_a?(Prism::DefNode) && node.name.to_s == feature.fetch(:method)
    end
    scope = {
      path: feature.fetch(:path), source_sha256: Digest::SHA256.hexdigest(source), task: 'Exclude literal-only method declarations.',
      statements: [{ method: feature.fetch(:method), line: control.fetch(:line), sha256: Digest::SHA256.hexdigest(control.fetch(:original)) }],
      local_context: { span: { first_line: definition.location.start_line, last_line: definition.location.end_line }, structural_symbol_keys: true }
    }
    sources = { feature.fetch(:path) => source }
    edits = [{ path: feature.fetch(:path), before: control.fetch(:original), after: control.fetch(:code) }]
    result = Legion::Extensions::Codegen::Client.new.apply_proposal(sources: sources, edits: edits)
    expect(result[:success]).to be(true)
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new.allowed?(
             sources: sources, candidate: result.fetch(:sources), edits: edits, scope: scope
           )).to be(true)
  end

  def expect_partition(result:, statuses:)
    expect(result).to include(exit_code: statuses.include?(:failed) ? 1 : 0, errors_outside_examples: 0, pending_count: 0)
    expect(result.fetch(:evidence).map { |row| row.fetch(:status) }).to eq(statuses), -> { result[:diagnostics] }
    failed = result.fetch(:evidence).select { |row| row[:status] == :failed }
    expect(failed.map { |row| row[:exception_class] }).to all(eq('RSpec::Expectations::ExpectationNotMetError'))
  end

  it 'grounds the fixture in Ruby behavior rather than its textual declarations' do
    namespace = Module.new
    namespace.module_eval(SiblingLiteralQualificationFixture::SIBLING_SOURCE)
    pool = namespace.const_get(:Pool, false)
    expect(pool.flush).to be(true)
    expect(pool).not_to respond_to(:phantom)
    expect(pool::DOCUMENTATION).to include('def phantom')
  end

  %i[context feedback].each do |role|
    it "discriminates #{role} literal failures from the closed accessor failure through the native editor and isolated consumer" do
      feature = existing.fetch(:features).fetch(role.to_s)
      old_recipe = existing.fetch(:roles).fetch(role)
      recipe = literal_recipes.fetch(role)
      source = File.binread(File.join(codegen_root, feature.fetch(:path)))
      expect(Digest::SHA256.hexdigest(source)).to eq(old_recipe.fetch(:source_sha256))

      proof = separation.compare(role: role, feature: feature, parent: source, candidate: recipe, prior: old_recipe)
      expect(proof).to include(status: :distinct, reason: :independent_repairs), -> { proof.inspect }
      observations = proof.fetch(:observations)
      unrepaired_observations.each do |label|
        expect_partition(result: observations.fetch(label), statuses: %i[failed passed passed])
      end
      repaired_observations.each do |label|
        expect_partition(result: observations.fetch(label), statuses: %i[passed passed passed])
      end

      discarded = repair(role: role, recipe: recipe, spec: recipe.fetch(:spec), source: source, kind: :wrong)
      expect(discarded[:status]).to eq(:rejected)
      expect_partition(result: discarded, statuses: %i[passed failed passed])
    end

    it "refuses a renamed #{role} obligation instead of granting another attempt" do
      feature = existing.fetch(:features).fetch(role.to_s)
      prior = existing.fetch(:roles).fetch(role)
      renamed = prior.merge(spec: prior.fetch(:spec).sub('RSpec.describe ', 'RSpec.describe "Renamed episode " + '))
      source = File.binread(File.join(codegen_root, feature.fetch(:path)))

      proof = separation.compare(role: role, feature: feature, parent: source, candidate: renamed, prior: prior)
      expect(proof).to include(status: :not_distinct, reason: :candidate_changes_prior_failure)
    end

    it "permits a later #{role} failure only while preserving the prior behavior restored on that exact parent" do
      feature = existing.fetch(:features).fetch(role.to_s)
      prior = existing.fetch(:roles).fetch(role)
      source = File.binread(File.join(codegen_root, feature.fetch(:path)))
      edit = { path: feature.fetch(:path), before: prior.fetch(:original), after: prior.fetch(:controls).fetch(:known_good) }
      restored = Legion::Extensions::Codegen::Client.new.apply_proposal(sources: { feature.fetch(:path) => source }, edits: [edit])
      expect(restored[:success]).to be(true)
      parent = restored.fetch(:sources).fetch(feature.fetch(:path))
      recipe = literal_recipes.fetch(role)
      if role == :context
        original = prior.fetch(:controls).fetch(:known_good)
        recipe = recipe.merge(original: original, controls: recipe.fetch(:controls).merge(
          known_good: recipe.fetch(:controls).fetch(:known_good).sub(recipe.fetch(:original), original)
        ))
      end

      proof = separation.compare(role: role, feature: feature, parent: parent, candidate: recipe, prior: prior)
      expect(proof).to include(status: :distinct, reason: :prior_behavior_restored), -> { proof.inspect }
      expect_partition(result: proof.fetch(:observations).fetch(:prior_after_candidate), statuses: %i[passed passed passed])
    end
  end
end
