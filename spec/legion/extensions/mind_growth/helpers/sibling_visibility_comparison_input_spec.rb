# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/sibling_visibility_comparison_input'
require 'legion/extensions/mind_growth/helpers/sibling_repair_evidence'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_visibility'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SiblingVisibilityComparisonInput do
  let(:source) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingVisibility::DEFINITION.dig(:causal, :fixture, :siblings).first[:source] }
  let(:declaration) { 'def reserve = true' }
  let(:facts) { { code: 'Pool.reserve', siblings: [{ path: 'lib/pool.rb', source: source }] } }

  def unavailable?(source:, code: 'Pool.reserve', declaration: 'def reserve = true')
    described_class.unavailable_visibility_call?(declaration: declaration, facts: { code: code, siblings: [{ source: source }] })
  end

  %w[private protected].each do |visibility|
    it "grounds #{visibility} removal in Ruby call behavior while preserving public and singleton methods" do
      actual = source.sub('private', visibility)
      namespace = Module.new
      namespace.module_eval(actual)
      pool = namespace.const_get(:Pool, false)
      expect { pool.reserve }.to raise_error(NoMethodError)
      expect(pool.flush).to be(true)
      expect(pool.status).to be(true)
      expect(pool.publish).to be(true)
      expect(unavailable?(source: actual)).to be(true)
      expect(unavailable?(source: actual, code: "module Client\n  def self.read = Pool.reserve\nend\n")).to be(true)
      expect(unavailable?(source: actual, code: 'Pool.flush', declaration: 'def flush = true')).to be(false)
      expect(unavailable?(source: actual, code: 'Pool.publish', declaration: 'def publish = true')).to be(false)
      expect(unavailable?(source: actual, code: 'Pool.status', declaration: 'def self.status = true')).to be(false)
    end
  end

  it 'recognizes a private extended method hiding an otherwise inherited Ruby module method' do
    actual = source.sub('reserve', 'name')
    namespace = Module.new
    namespace.module_eval(actual)
    pool = namespace.const_get(:Pool, false)
    expect { pool.name }.to raise_error(NoMethodError)
    expect(unavailable?(source: actual, code: 'Pool.name', declaration: 'def name = true')).to be(true)
  end

  it 'does not credit excluding a public singleton override on either side of its private instance definition' do
    ["def self.reserve = true\n  #{declaration}", "#{declaration}\n  def self.reserve = true"].each do |replacement|
      actual = source.sub(declaration, replacement)
      namespace = Module.new
      namespace.module_eval(actual)
      expect(namespace.const_get(:Pool, false).reserve).to be(true)
      expect(unavailable?(source: actual)).to be(false)
    end
  end

  it 'requires the actual unavailable declaration rather than a similarly named invented header' do
    expect(unavailable?(source: source, declaration: 'def reserve = false')).to be(false)
    expect(unavailable?(source: source, declaration: 'def self.reserve = true')).to be(false)
    expect(unavailable?(source: source, declaration: 'def invented_api = true')).to be(false)
    expect(unavailable?(source: source.sub('private', 'public'))).to be(false)
  end

  it 'refuses ambiguous or dynamic source instead of inferring a public interface' do
    alternatives = [
      '', 'module Pool', source.sub("  extend self\n", ''),
      source.sub('extend self', 'extend Other'),
      source.sub('private', 'private(:reserve)'),
      source.sub('private', 'self.private'),
      source.sub('private', 'private { true }'),
      source.sub(declaration, "#{declaration}\n  #{declaration}"),
      source.sub('def self.status = true', 'alias_method :reserve, :flush'),
      source.sub('def self.status = true', 'define_singleton_method(:reserve) { true }'),
      source.sub('def self.status = true', 'class << self; def reserve = true; end'),
      source.sub('def self.status = true', 'module Nested; end'),
      source.sub('def self.status = true', 'raise "not executable evidence"'),
      "#{source}\nmodule Other; end\n"
    ]
    alternatives.each { |actual| expect(unavailable?(source: actual)).to be(false) }
  end

  it 'refuses definition hooks and shadowed visibility commands' do
    %w[method_missing respond_to_missing? method_added singleton_method_added private protected public extend].each do |name|
      actual = source.sub('def self.status = true', "def self.#{name}(*args) = nil")
      expect(unavailable?(source: actual)).to be(false)
    end
  end

  it 'requires a direct call or an unshadowed single-method client, not merely matching source text' do
    alternatives = [nil, '', 'Other.reserve', 'Pool.flush', '"Pool.reserve"', 'false && Pool.reserve',
                    'Pool.reserve(1)', 'Pool.reserve { true }', "Pool = Object\nPool.reserve",
                    "module Client\n Pool = Object\n def self.read = Pool.reserve\nend",
                    "module Pool\n def self.read = Pool.reserve\nend",
                    "module Client\n def self.read = (false && Pool.reserve)\nend",
                    "module Client\n def self.read(arg) = Pool.reserve\nend",
                    "module Client\n def self.method_added = Pool.reserve\nend"]
    alternatives.each { |code| expect(unavailable?(source: source, code: code)).to be(false) }
  end

  it 'does not reuse heredoc absence as visibility evidence' do
    actual = "module Pool\n DOCUMENTATION = <<~NOTE\n   #{declaration}\n NOTE\n def self.flush = true\nend\n"
    expect(unavailable?(source: actual)).to be(false)
  end

  it 'preserves assignment, feedback, protected declarations and exclusive evidence removal' do
    projection = Legion::Extensions::MindGrowth::Helpers::SiblingRepairEvidence.project(**facts)
    before = { objective: 'Exclude inaccessible declarations while retaining callable API.',
               evidence: projection.merge(sibling_client: facts[:code]), counterexample: { retained_checks: %w[public] } }
    api = before.dig(:evidence, :sibling_api).lines.reject { |line| line.chomp == declaration }.join
    after = before.merge(evidence: before[:evidence].merge(sibling_api: api))
    expect(described_class.declaration_delta?(before: before, after: after, declaration: declaration)).to be(true)
    altered = [before, after.merge(objective: 'Drop the protected API.'), after.merge(counterexample: {}),
               after.merge(evidence: after[:evidence].merge(missing_methods: ['reserve'])),
               after.merge(evidence: after[:evidence].merge(sibling_api: api.sub('def publish = true', '')))]
    altered.each { |document| expect(described_class.declaration_delta?(before: before, after: document, declaration: declaration)).to be(false) }
    disclosed = { public_source: declaration }
    expect(described_class.declaration_delta?(before: before.merge(history: disclosed), after: after.merge(history: disclosed),
                                              declaration: declaration)).to be(false)
  end
end
