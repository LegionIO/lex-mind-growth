# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'
require 'tmpdir'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/contract/validation'
require 'legion/extensions/mind_growth/helpers/sibling_visibility_comparison_input'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_visibility'
require_relative '../../../../support/sibling_visibility_negative_controls'

RSpec.describe 'Sibling visibility causality' do
  let(:definition) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingVisibility::DEFINITION }
  let(:feature) { definition.fetch(:features).fetch('context') }
  let(:recipe) { definition.fetch(:roles).fetch(:context) }
  let(:codegen_root) { File.realpath(Gem.loaded_specs.fetch('lex-codegen').full_gem_path) }
  let(:parent) { File.binread(File.join(codegen_root, feature.fetch(:path))) }
  let(:declaration) { 'def reserve = true' }
  let(:comparator) { Legion::Extensions::MindGrowth::Helpers::SiblingVisibilityComparisonInput }
  let(:fixture) { definition.fetch(:causal).fetch(:fixture) }

  def capture_visibility(control:, mechanism: comparator::MECHANISM, source_root: codegen_root)
    line = parent.lines.index { |text| text.strip == recipe.fetch(:original) }.succ
    Dir.mktmpdir('sibling-visibility-causal-') do |directory|
      probe = File.join(directory, 'probe.rb')
      File.binwrite(probe, Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling::CAUSAL_PROBE)
      Legion::Extensions::MindGrowth::Contract::Validation.new.causal_control(
        probe: probe, fixture: Legion::JSON.dump(fixture), fact_path: %i[evidence sibling_api],
        expected_fact: { mechanism: mechanism, declaration: declaration },
        parent_bytes: parent, gem_root: source_root,
        scope: { target: feature, allowed_statement_lines: [line] },
        control: { line: line, original: recipe.fetch(:original), code: control }
      )
    end
  end

  it 'captures a reversible relevant B request difference without relabeling visibility as literal exclusion' do
    result = capture_visibility(control: recipe.fetch(:controls).fetch(:known_good))
    expect(result).to include(status: :established, difference_appears: true, protected_preserved: true, difference_disappears: true)
    base, applied, restored = result.fetch(:captures).values_at(:base, :applied, :restored)
    before, after = [base, applied].map { |packet| Legion::JSON.load(packet.fetch(:input)) }

    expect(comparator.declaration_delta?(before: before, after: after, declaration: declaration)).to be(true)
    expect(comparator.unavailable_visibility_call?(declaration: declaration, facts: fixture)).to be(true)
    expect(Legion::Extensions::MindGrowth::Helpers::SiblingLiteralComparisonInput.unavailable_literal_call?(
             declaration: declaration, facts: fixture
           )).to be(false)
    expect(after.dig(:evidence, :sibling_api)).to include('def flush', 'def self.status', 'def publish')
    expect(after.dig(:evidence, :missing_methods)).to be_empty
    expect(restored.fetch(:input)).to eq(base.fetch(:input))

    mechanisms = [base, applied, restored].map { |packet| packet.fetch(:mechanism) }
    calls = mechanisms.map { |mechanism| mechanism.fetch(:defined_method_lines) }
    pids = calls.map { |call| call.fetch(:pid) }
    expect(pids).to all(be_positive)
    expect(pids.uniq.size).to eq(3)
    expect(pids).not_to include(Process.pid)
    expect(calls.values_at(0, 2).map { |call| call.fetch(:sha256) }).to all(eq(Digest::SHA256.hexdigest(parent)))
    expect(calls[1].fetch(:sha256)).not_to eq(calls[0].fetch(:sha256))
    expect(calls[1].fetch(:output_sha256)).not_to eq(calls[0].fetch(:output_sha256))
    expect(calls[2].fetch(:output_sha256)).to eq(calls[0].fetch(:output_sha256))
    feedback = mechanisms.map { |mechanism| mechanism.fetch(:defined_method_names) }
    expect(feedback.map { |call| call.fetch(:pid) }).to eq(pids)
    expect(feedback.map { |call| call.fetch(:sha256) }.uniq.size).to eq(1)
    expect(feedback.map { |call| call.fetch(:output_sha256) }.uniq.size).to eq(1)
    facts_sha256 = Digest::SHA256.hexdigest(Legion::JSON.dump(fixture.slice(:code, :siblings)))
    expect(mechanisms.map { |mechanism| mechanism.dig(:sibling_evidence, :facts_sha256) }).to all(eq(facts_sha256))
  end

  it 'holds the selected validator, not the installed one, fixed across the three probes' do
    path = definition.dig(:features, 'feedback', :path)
    prior = Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingLiterals::DEFINITION.dig(:roles, :feedback)
    installed = File.binread(File.join(codegen_root, path))
    selected = installed.sub(prior.fetch(:original)) { prior.dig(:controls, :known_good) }
    expect(selected).not_to eq(installed)
    Dir.mktmpdir('sibling-validator-') do |root|
      FileUtils.mkdir_p(File.dirname(File.join(root, path)))
      File.binwrite(File.join(root, path), selected)
      result = capture_visibility(control: recipe.dig(:controls, :known_good), source_root: root)
      expect(result[:status]).to eq(:established)
      observed = result.fetch(:captures).values.map { |report| report.dig(:mechanism, :defined_method_names, :sha256) }
      expect(observed).to all(eq(Digest::SHA256.hexdigest(selected)))
    end
  end

  it 'refuses an unknown mechanism despite an otherwise relevant reversible request difference' do
    result = capture_visibility(control: recipe.fetch(:controls).fetch(:known_good), mechanism: 'unknown_visibility_mechanism')
    expect(result).to include(status: :disproved, difference_appears: false, protected_preserved: false, difference_disappears: true)
  end

  it 'does not credit changed source bytes when the native request evidence stays unchanged' do
    result = capture_visibility(control: "#{recipe.fetch(:original)}.map { |line| line }")
    expect(result).to include(status: :disproved, difference_disappears: true)
    base, applied, restored = result.fetch(:captures).values_at(:base, :applied, :restored)
    before, after = [base, applied].map { |packet| Legion::JSON.load(packet.fetch(:input)) }

    expect(applied.fetch(:input)).to eq(base.fetch(:input))
    expect(restored.fetch(:input)).to eq(base.fetch(:input))
    expect(applied.dig(:mechanism, :defined_method_lines, :sha256)).not_to eq(base.dig(:mechanism, :defined_method_lines, :sha256))
    expect(comparator.declaration_delta?(before: before, after: after, declaration: declaration)).to be(false)
  end

  it 'does not credit private removal that also erases callable singleton and restored-public methods' do
    result = capture_visibility(control: SiblingVisibilityNegativeControls::TRUNCATED.fetch(:context))
    expect(result).to include(status: :disproved, difference_disappears: true)
    base, applied, restored = result.fetch(:captures).values_at(:base, :applied, :restored)
    before, after = [base, applied].map { |packet| Legion::JSON.load(packet.fetch(:input)) }

    expect(before.dig(:evidence, :sibling_api)).to include(declaration, 'def self.status', 'def publish')
    expect(after.dig(:evidence, :sibling_api)).not_to include(declaration, 'def self.status', 'def publish')
    expect(restored.fetch(:input)).to eq(base.fetch(:input))
    expect(comparator.declaration_delta?(before: before, after: after, declaration: declaration)).to be(false)
  end
end
