# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/sibling_alias_comparison_input'
require 'legion/extensions/mind_growth/helpers/sibling_repair_evidence'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SiblingAliasComparisonInput do
  let(:source) { "module Local\n  class << self\n    def write_entry = true\n    alias upsert write_entry\n  end\nend\n" }
  let(:client) { "module Client\n  def self.write = Local.upsert\nend\n" }
  let(:declaration) { 'alias upsert write_entry' }
  let(:facts) { { code: client, siblings: [{ path: 'lib/local.rb', source: source }] } }
  let(:projection) { Legion::Extensions::MindGrowth::Helpers::SiblingRepairEvidence.project(**facts) }
  let(:before) do
    { objective: 'Preserve the public sibling API and reject undefined sibling calls.',
      evidence: projection.merge(sibling_client: facts[:code]), counterexample: { retained_checks: %w[callable] } }
  end
  let(:after) do
    api = before.dig(:evidence, :sibling_api).sub("def write_entry = true\n") { "def write_entry = true\n#{declaration}\n" }
    before.merge(evidence: before[:evidence].merge(sibling_api: api))
  end

  def alias_grounded?(source:)
    test_facts = { code: client, siblings: [{ path: 'lib/local.rb', source: source }] }
    described_class.declaration_delta?(before: before, after: after, declaration: declaration, facts: test_facts)
  end

  it 'grounds a genuine public singleton alias-to-prior-definition in Ruby call behavior' do
    namespace = Module.new
    namespace.module_eval(source)
    owner = namespace.const_get(:Local, false)
    expect(owner.public_methods(false)).to include(:upsert, :write_entry)
    expect(owner.method(:upsert)).to eq(owner.method(:write_entry))
    expect(owner.upsert).to eq(owner.write_entry)
    expect(before.dig(:evidence, :sibling_api)).to include('def write_entry = true')
    expect(before.dig(:evidence, :sibling_api)).not_to include(declaration)
    expect(before.dig(:evidence, :missing_methods)).to eq(['upsert'])
    expect(described_class.declaration_delta?(before: before, after: after, declaration: declaration, facts: facts)).to be(true)
    expect(Legion::Extensions::MindGrowth::Helpers::SiblingComparisonInput.declaration_delta?(
             before: before, after: after, declaration: declaration
           )).to be(false)
  end

  it 'preserves assignment, feedback, missing_methods, file header and exclusive evidence addition' do
    api = after.dig(:evidence, :sibling_api)
    altered = [before, after.merge(objective: 'Drop the alias API.'), after.merge(counterexample: {}),
               after.merge(evidence: after[:evidence].merge(missing_methods: [])),
               after.merge(evidence: after[:evidence].merge(missing_methods: ['write_entry'])),
               after.merge(evidence: after[:evidence].merge(sibling_api: api.sub("def write_entry = true\n", ''))),
               after.merge(evidence: after[:evidence].merge(sibling_api: "#{api}#{declaration}\n"))]
    altered.each do |document|
      expect(described_class.declaration_delta?(before: before, after: document, declaration: declaration, facts: facts)).to be(false)
    end
    disclosed = { public_source: 'alias upsert write_entry' }
    expect(described_class.declaration_delta?(before: before.merge(history: disclosed), after: after.merge(history: disclosed),
                                              declaration: declaration, facts: facts)).to be(false)
  end

  it 'refuses non-singleton, non-static, dynamically defined or structurally invalid aliases' do
    alternatives = [
      '', 'module Local',
      "module Local\n  def write_entry = true\n  alias upsert write_entry\nend\n",
      "module Local\n  extend self\n  def write_entry = true\n  alias upsert write_entry\nend\n",
      "module Local\n  class << self\n    def write_entry = true\n    def other = true\n    alias upsert write_entry\n  end\nend\n",
      "module Local\n  class << self\n    def write_entry = true\n    alias_method :upsert, :write_entry\n  end\nend\n",
      "module Local\n  class << self\n    def write_entry\n      compute\n    end\n    alias upsert write_entry\n  end\nend\n",
      "module Local\n  class << self\n    def write_entry(value) = value\n    alias upsert write_entry\n  end\nend\n",
      "module Local\n  class << self\n    alias upsert write_entry\n    def write_entry = true\n  end\nend\n",
      "module Local\n  class << self\n    def write_entry = true\n    alias write_entry write_entry\n  end\nend\n",
      "module Local\n  class << self\n    def method_missing = true\n    alias upsert method_missing\n  end\nend\n",
      "module Local\n  class << self\n    def write_entry = true\n    alias upsert write_entry\n  end\n  module Nested; end\nend\n",
      "module Local\n  class << self\n    def write_entry = true\n    alias upsert write_entry\n  end\nend\nmodule Other; end\n"
    ]
    alternatives.each { |bad| expect(alias_grounded?(source: bad)).to be(false) }
  end

  it 'does not reuse heredoc, string or comment alias text as evidence' do
    decoys = [
      "module Local\n  class << self\n    def write_entry = true\n    # alias upsert write_entry\n  end\nend\n",
      "module Local\n  class << self\n    def write_entry = true\n  end\nend\n# alias upsert write_entry\n",
      "module Local\n  DOCS = <<~TXT\n    alias upsert write_entry\n  TXT\n  class << self\n    def write_entry = true\n  end\nend\n",
      "module Local\n  NAME = 'alias upsert write_entry'\n  class << self\n    def write_entry = true\n  end\nend\n"
    ]
    decoys.each { |bad| expect(alias_grounded?(source: bad)).to be(false) }
  end

  it 'requires a module-wrapped client call with proper receiver and no arguments, blocks or dynamic names' do
    bad_clients = [
      'Local.upsert',
      "module Local\n  def self.write = Local.upsert\nend\n",
      "module Client\n  def self.write = Other.upsert\nend\n",
      "module Client\n  def self.write = Local.write_entry\nend\n",
      "module Client\n  def self.write = Local.upsert(1)\nend\n",
      "module Client\n  def self.write = Local.upsert { true }\nend\n",
      "module Client\n  def self.write(x:) = Local.upsert\nend\n",
      "module Client\n  def self.method_missing = Local.upsert\nend\n",
      "module Client\n  def self.write = Local::upsert\nend\n"
    ]
    bad_clients.each do |bad_code|
      bad_facts = facts.merge(code: bad_code)
      bad_before = before.merge(evidence: before[:evidence].merge(sibling_client: bad_code))
      bad_after = after.merge(evidence: after[:evidence].merge(sibling_client: bad_code))
      expect(described_class.declaration_delta?(before: bad_before, after: bad_after, declaration: declaration, facts: bad_facts)).to be(false)
    end
  end

  it 'rejects siblings with mismatched path or extra keys' do
    [{ path: 'local.rb', source: source },
     { path: 'lib/Other.rb', source: source },
     { path: 'lib/local.rb', source: source, sha256: 'extra' }].each do |sibling|
      bad_facts = facts.merge(siblings: [sibling])
      expect(described_class.declaration_delta?(before: before, after: after, declaration: declaration, facts: bad_facts)).to be(false)
    end
  end

  it 'rejects aliasing to an inherited Ruby module method name' do
    renamed_source = source.sub('upsert', 'name')
    renamed_client = client.sub('upsert', 'name')
    renamed_facts = { code: renamed_client, siblings: [{ path: 'lib/local.rb', source: renamed_source }] }
    renamed_proj = Legion::Extensions::MindGrowth::Helpers::SiblingRepairEvidence.project(**renamed_facts)
    renamed_before = { objective: before[:objective], counterexample: before[:counterexample],
                       evidence: renamed_proj.merge(sibling_client: renamed_client) }
    renamed_api = renamed_before.dig(:evidence, :sibling_api).sub("def write_entry = true\n") do
      "def write_entry = true\nalias name write_entry\n"
    end
    renamed_after = renamed_before.merge(evidence: renamed_before[:evidence].merge(sibling_api: renamed_api))
    expect(described_class.declaration_delta?(before: renamed_before, after: renamed_after,
                                              declaration: 'alias name write_entry', facts: renamed_facts)).to be(false)
  end
end
