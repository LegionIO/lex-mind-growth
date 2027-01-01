# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/helpers/contract_preparation'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling'
require 'legion/extensions/mind_growth/helpers/growth_scheduler'

RSpec.describe Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling do
  let(:definition) { described_class::DEFINITION }
  let(:editor) { Legion::Extensions::Codegen::Client.new }
  let(:codegen_root) { CodegenSourceProject.root }
  let(:source_a) { File.binread(File.join(codegen_root, 'lib/legion/extensions/codegen/helpers/sibling_context.rb')) }
  let(:source_b) { File.binread(File.join(codegen_root, 'lib/legion/extensions/codegen/helpers/sibling_validation.rb')) }

  let(:route) { { provider: 'vllm', instance: 'independent-control', model: 'fixed-model' } }
  let(:limits) { { output_tokens: 2048, max_revisions: 1, max_recovery_attempts: 0 } }

  it 'will not let a pipeline failure alone confirm a dependency defect or renew a diagnostic' do
    Dir.mktmpdir('sibling-author-') do |dir|
      preparation = Legion::Extensions::MindGrowth::Helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: File.realpath(dir))
      trigger = definition[:diagnostic_triggers].first.merge(failures: 2, evidence_ids: [])
      expect(preparation.diagnose(readers: { review_outcomes: { measured: true, checks: [trigger] } })).to be_nil
      trigger[:evidence_ids] = ['a' * 64, 'b' * 64]
      trigger[:observations] = trigger[:evidence_ids].each_with_index.map do |id, index|
        { id: id, outcome_code: 'generation_failed',
          task_reference: { task_id: index + 1, attempt_id: "attempt-#{index}", scope_sha256: 'e' * 64 } }
      end
      readers = { review_outcomes: { measured: true, checks: [trigger] } }
      result = preparation.diagnose(readers: readers)
      expect(result).to include(measured: true, reason: :observed), lambda {
        Dir.glob(File.join(dir, 'contract-diagnostics', '*.json')).map { |path| Legion::JSON.load(File.binread(path))[:diagnostics] }.inspect
      }
      finding = result.fetch(:checks).fetch(0)
      context = definition[:features].fetch('context')
      expect(finding).to include(runner_class: context[:owner], function: context[:method], failures: 1)
      expect(finding[:evidence_ids] & trigger[:evidence_ids]).to be_empty
      receipt = Dir.glob(File.join(dir, 'contract-diagnostics', '*.json')).find do |path|
        Legion::JSON.load(File.binread(path))[:record_sha256] == finding[:evidence_ids].first
      end
      expect(receipt).not_to be_nil
      before = File.binread(receipt)
      measured = Legion::JSON.load(before)
      expect(measured[:evidence].map { |row| row[:status] }).to contain_exactly('failed', 'passed', 'passed')
      expect(measured[:trigger][:evidence_ids]).to eq(trigger[:evidence_ids])
      expect(measured[:trigger][:observations]).to eq(trigger[:observations])
      restarted = Legion::Extensions::MindGrowth::Helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: File.realpath(dir))
      expect(restarted.diagnose(readers: readers)[:checks]).to eq(result[:checks])
      expect(File.binread(receipt)).to eq(before)
    end
  end

  it 'reproduces and admits a complete independently validated package without a hand-authored trial directory' do
    Dir.mktmpdir('sibling-preparation-') do |directory|
      root = File.realpath(directory)
      helpers = Legion::Extensions::MindGrowth::Helpers
      target = definition[:features].fetch('context')
      operation = { runner_class: target[:owner], function: target[:method], repository: definition[:repository],
                    failures: 2, evidence_ids: ['c' * 64, 'd' * 64] }
      readers = { review_outcomes: { measured: true, checks: [operation] } }
      observations = helpers::GrowthScheduler.observations(job: {}, held: {}, readers: readers)
      preparation = helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: root)
      result = preparation.reconcile(candidates: observations, contracts: [], route: route, limits: limits)
      record = result.fetch(:records).first
      expect(record).to include(status: :ready), -> { record&.slice(:status, :reason, :diagnostics).inspect }
      contract = result.fetch(:contracts).fetch(0)
      receipt = helpers::ValidatedContractTrial.validation_receipt(root: root, contract: contract)
      expect(receipt[:validation][:causal]).to include(status: 'established', difference_appears: true, protected_preserved: true,
                                                       difference_disappears: true)
      %i[context feedback].each do |role|
        assessment = receipt[:validation].fetch(role)
        expect(assessment.dig(:baseline, :status)).to eq('reproduced')
        expect(assessment.dig(:known_good_control, :status)).to eq('repaired')
        expect(assessment.dig(:wrong_control, :status)).to eq('rejected')
      end
      expect(contract[:weakness_id]).to eq(observations.first[:id])
      expect(helpers::ContractPreparation.new(root: root).registered_contracts).to eq([contract])
      expect(Dir.glob(File.join(root, '**', 'repair-*.json'))).to be_empty
    end
  end

  %i[context feedback].each do |role|
    it "refuses a non-operation edit for #{role} even if its source parses" do
      recipe = definition.fetch(:roles).fetch(role)
      feature = definition.fetch(:features).fetch(role.to_s)
      path = feature[:path]
      source = role == :context ? source_a : source_b
      line = source.lines.index { |text| text.strip == recipe[:original] }.succ
      sources = { path => source }
      scope = { path: path, source_sha256: recipe[:source_sha256], task: recipe[:objective],
                statements: [{ method: feature[:method], line: line, sha256: Digest::SHA256.hexdigest(recipe[:original]) }] }
      edit = { path: path, before: recipe[:original], after: 'banana' }
      candidate = editor.apply_proposal(sources: sources, edits: [edit]).fetch(:sources)
      expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new.allowed?(
               sources: sources, candidate: candidate, edits: [edit], scope: scope
             )).to be(false)
    end
  end
end
