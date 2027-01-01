# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/contract/failure_separation'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_literals'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_visibility'
require_relative '../../../../support/sibling_visibility_negative_controls'

RSpec.describe 'Independent sibling visibility failures' do
  let(:existing) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling::DEFINITION }
  let(:visibility) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingVisibility::DEFINITION }
  let(:priors) do
    { accessor: existing, literal: Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingLiterals::DEFINITION }
  end
  let(:codegen_root) { File.realpath(Gem.loaded_specs.fetch('lex-codegen').full_gem_path) }
  let(:growth_root) { File.realpath(Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path) }
  let(:separation) { Legion::Extensions::MindGrowth::Contract::FailureSeparation.new(gem_root: growth_root) }
  let(:validation) { Legion::Extensions::MindGrowth::Contract::Validation.new }
  let(:observation_partitions) do
    {
      candidate_baseline:    %i[failed passed passed passed passed],
      candidate_after_prior: %i[failed passed passed passed passed],
      prior_baseline:        %i[failed passed passed],
      prior_after_candidate: %i[failed passed passed],
      candidate_repaired:    %i[passed passed passed passed passed],
      prior_repaired:        %i[passed passed passed]
    }
  end
  let(:empty_partition) { %i[passed failed passed failed failed] }
  let(:truncated_partition) { %i[passed passed passed failed failed] }

  prior_kinds = %i[accessor literal]

  def expect_partition(result:, statuses:)
    expect(result).to include(exit_code: statuses.include?(:failed) ? 1 : 0, errors_outside_examples: 0, pending_count: 0)
    expect(result.fetch(:evidence).map { |row| row.fetch(:status) }).to eq(statuses)
    failed = result.fetch(:evidence).select { |row| row[:status] == :failed }
    expect(failed.map { |row| row[:exception_class] }).to all(eq('RSpec::Expectations::ExpectationNotMetError'))
  end

  def wrong_control(role:, kind: :wrong)
    feature = visibility.fetch(:features).fetch(role.to_s)
    recipe = visibility.fetch(:roles).fetch(role)
    source = File.binread(File.join(codegen_root, feature.fetch(:path)))
    line = source.lines.index { |text| text.strip == recipe.fetch(:original) }.succ
    scope = { target: feature, allowed_statement_lines: [line] }
    replacement = kind == :truncated ? SiblingVisibilityNegativeControls::TRUNCATED.fetch(role) : recipe.fetch(:controls).fetch(kind)
    control = { line: line, original: recipe.fetch(:original), code: replacement }
    if role == :context
      validation.repair(a_spec: recipe.fetch(:spec), parent_bytes: source, gem_root: growth_root, scope: scope, control: control)
    else
      validation.repair_b(b_spec: recipe.fetch(:spec), parent_bytes: source, gem_root: growth_root, scope: scope, control: control)
    end
  end

  it 'distinguishes an existing private method from both public and nonexistent APIs in Ruby' do
    namespace = Module.new
    namespace.module_eval(visibility.dig(:causal, :fixture, :siblings).first.fetch(:source))
    pool = namespace.const_get(:Pool, false)

    expect(pool.flush).to be(true)
    expect(pool.status).to be(true)
    expect(pool.publish).to be(true)
    expect(pool).not_to respond_to(:reserve)
    expect(pool.respond_to?(:reserve, true)).to be(true)
    expect { pool.reserve }.to raise_error(NoMethodError)
    expect(pool.respond_to?(:invented_api, true)).to be(false)
  end

  %i[context feedback].each do |role|
    prior_kinds.each do |prior_kind|
      it "separates #{role} private visibility from the closed #{prior_kind} episode through native consumers" do
        feature = existing.fetch(:features).fetch(role.to_s)
        prior = priors.fetch(prior_kind).fetch(:roles).fetch(role)
        source = File.binread(File.join(codegen_root, feature.fetch(:path)))
        expect(Digest::SHA256.hexdigest(source)).to eq(prior.fetch(:source_sha256))

        proof = separation.compare(role: role, feature: feature, parent: source,
                                   candidate: visibility.fetch(:roles).fetch(role), prior: prior)
        expect(proof).to include(status: :distinct, reason: :independent_repairs), -> { proof.inspect }
        observations = proof.fetch(:observations)
        observation_partitions.each do |label, statuses|
          expect_partition(result: observations.fetch(label), statuses: statuses)
        end
      end
    end

    it "rejects a #{role} control that hides the public API along with the private method" do
      result = wrong_control(role: role)
      expect(result[:status]).to eq(:rejected)
      expect_partition(result: result, statuses: empty_partition)
    end

    it "rejects a #{role} control that truncates public APIs after a private directive" do
      result = wrong_control(role: role, kind: :truncated)
      expect(result[:status]).to eq(:rejected)
      expect_partition(result: result, statuses: truncated_partition)
    end
  end
end
