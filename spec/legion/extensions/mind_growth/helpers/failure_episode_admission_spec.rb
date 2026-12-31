# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/helpers/contract_preparation'
require 'legion/extensions/mind_growth/helpers/growth_scheduler'
require_relative '../../../../support/sibling_literal_qualification'

RSpec.describe 'Authenticated failure episode admission' do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:catalog) { Legion::Extensions::MindGrowth::Contract::TemplateCatalog }
  let(:original) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling::DEFINITION }
  let(:held) { { reason: :continuation_rejected, reference: { kind: 'verification', id: 'f' * 64, record_sha256: 'e' * 64 } } }
  let(:job) { { canary: {}, local_adoption: { feature_set: 'mind_growth_context_v1' } } }
  let(:route) { { provider: 'vllm', instance: 'independent-control', model: 'fixed-model' } }
  let(:limits) { { output_tokens: 2048, max_revisions: 1, max_recovery_attempts: 0 } }
  let(:readers) do
    trigger = original.fetch(:diagnostic_triggers).first.merge(failures: 1, evidence_ids: ['a' * 64])
    { review_outcomes: { measured: true, checks: [trigger] } }
  end

  before do
    entries = catalog.entries.select { |entry| entry[:id] == original[:id] }
    stub_const('Legion::Extensions::MindGrowth::Contract::TemplateCatalog::ENTRIES', entries)
  end

  around do |example|
    Dir.mktmpdir('failure-episode-admission-') do |directory|
      @root = File.realpath(directory)
      example.run
    end
  end

  def install_literal_recipe
    roles = original.fetch(:roles).to_h do |role, recipe|
      [role, recipe.merge(SiblingLiteralQualificationFixture::RECIPES.fetch(role),
                          objective: 'Exclude heredoc text from the declared API without losing actual methods.')]
    end
    definition = original.merge(id: 'test-sibling-heredoc', failure_episode: 'heredoc-declarations-v1', roles: roles)
    builder = Module.new
    builder.extend(Legion::Extensions::MindGrowth::Contract::Templates::PinnedMaterials)
    builder.const_set(:DEFINITION, helpers::ApprovedSourceSet.deep_freeze(definition))
    entry = definition.slice(:id, :feature_set, :repository, :features).merge(builder: builder)
    stub_const('Legion::Extensions::MindGrowth::Contract::TemplateCatalog::ENTRIES', (catalog.entries + [entry]).freeze)
  end

  it 'admits independently reproduced work after a consumed operation while preserving its package and closure across restart' do
    preparation = helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: @root)
    legacy = preparation.diagnose(readers: readers)
    observed = readers.merge(review_diagnostics: legacy)
    candidates = helpers::GrowthScheduler.observations(job: job, root: @root, held: held, readers: observed)
    target = candidates.find { |candidate| candidate[:identity][1] == original.dig(:features, 'context', :owner) }
    expect(target).not_to be_nil
    prepared = preparation.reconcile(candidates: [target], contracts: [], route: route, limits: limits)
    expect(prepared.fetch(:records).first).to include(status: :ready)
    contract = prepared.fetch(:contracts).fetch(0)
    package = Dir.glob(File.join(contract.fetch(:package_path), '**', '*')).select { |path| File.file?(path) }.to_h do |path|
      [path, File.binread(path)]
    end

    scheduled = helpers::GrowthScheduler.reconcile(job: job, root: @root, held: held, readers: observed, registered_ids: [target[:id]])
    expect(scheduled.dig(:state, :reserved, :id)).to eq(target[:id])
    closed = { target[:id] => { status: :closed, reason: :continuation_rejected, reference: { kind: 'repair', id: 'b' * 64 } } }
    helpers::GrowthScheduler.reconcile(job: job, root: @root, held: held, readers: observed, registered_ids: [target[:id]], dispositions: closed)
    legacy_receipts = Dir.glob(File.join(@root, 'contract-diagnostics', '*.json')).to_h { |path| [path, File.binread(path)] }

    install_literal_recipe
    diagnostic = preparation.diagnose(readers: readers, contracts: [contract])
    expect(diagnostic).to include(measured: true)
    row = diagnostic.fetch(:checks).find { |check| check.key?(:failure_episode) }
    expect(row).not_to be_nil, -> { diagnostic.inspect }
    identity = preparation.verified_episode_identity(row: row)
    expect(identity.take(4)).to eq(target[:identity])
    expect(identity.size).to eq(5)

    restarted = helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: @root)
    replayed = restarted.diagnose(readers: readers, contracts: [contract])
    expect(replayed.fetch(:checks)).to eq(diagnostic.fetch(:checks))
    fresh = helpers::GrowthScheduler.observations(job: job, root: @root, held: held,
                                                  readers: readers.merge(review_diagnostics: replayed))
    same_operation = fresh.select { |candidate| candidate[:identity].take(4) == target[:identity] }
    expect(same_operation.map { |candidate| candidate[:identity] }).to eq([identity])
    expect(same_operation.first[:id]).not_to eq(target[:id])
    expect(legacy_receipts.to_h { |path, _bytes| [path, File.binread(path)] }).to eq(legacy_receipts)
    expect(package.to_h { |path, _bytes| [path, File.binread(path)] }).to eq(package)

    unbound = row.merge(failure_episode: row.fetch(:failure_episode).merge(key: 'a-renamed-retry'))
    expect(restarted.verified_episode_identity(row: unbound)).to be_nil
    expect(restarted.verified_episode_identity(row: row.merge(evidence_ids: ['c' * 64]))).to be_nil
    Dir.mktmpdir('other-episode-root-') do |other|
      expect(helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: File.realpath(other)).verified_episode_identity(row: row)).to be_nil
    end
    forged = helpers::GrowthScheduler.observations(job: job, root: @root, held: held,
                                                   readers: { review_diagnostics: { measured: true, checks: [unbound] } })
    expect(forged).to be_empty
    expect(Dir.glob(File.join(@root, '**', 'repair-*.json'))).to be_empty
  end
end
