# frozen_string_literal: true

require 'digest/sha2'
require 'open3'
require 'tmpdir'
require 'legion/json'
require 'legion/extensions/codegen/helpers/constants'
require 'legion/extensions/codegen/runners/generate'
require 'legion/extensions/codegen/runners/template'
require 'legion/extensions/codegen/runners/validate'
require 'legion/extensions/codegen/runners/from_gap'
require 'legion/extensions/codegen/runners/review_handler'
require 'legion/extensions/codegen/client'
require 'legion/extensions/mind_growth/contract'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

RSpec.describe Legion::Extensions::MindGrowth::Contract do
  let(:gem_root) { File.realpath(File.expand_path('../../../../..', __dir__)) }
  let(:v2_root) { File.join(gem_root, 'spec/support/growth_controls/growth-v2-709fbb0e391b39d4') }
  let(:manifest) { Legion::Extensions::MindGrowth::Contract::Author.verify_digests(root: v2_root) }
  let(:gov_path) { 'lib/legion/extensions/mind_growth/runners/governance.rb' }
  let(:parent_bytes) { File.binread(File.join(v2_root, 'parents/governance.rb')) }
  let(:a_spec) { File.binread(File.join(v2_root, 'a/spec.rb')) }
  let(:editor) { Legion::Extensions::Codegen::Client.new }

  let(:scope) do
    Legion::JSON.load(File.binread(File.join(v2_root, 'a/scope.json')))
  end

  let(:repair_control) do
    { line:     169,
      original: 'by_status = proposal_stats[:stats][:by_status]',
      code:     'by_status = proposal_stats[:stats][:by_status].then { |t| t.merge(pending: t[:evaluating] || 0) }' }
  end

  let(:known_good_control) do
    { line:     169,
      original: 'by_status = proposal_stats[:stats][:by_status]',
      code:     'by_status = proposal_stats[:stats][:by_status].then { |t| t.merge(pending: t.fetch(:evaluating, 0)) }' }
  end

  let(:wrong_control) do
    { line:     169,
      original: 'by_status = proposal_stats[:stats][:by_status]',
      code:     'by_status = { pending: 0, approved: 0, rejected: 0, expired: 0 }' }
  end

  describe 'package integrity' do
    it 'passes all digest checks' do
      result = manifest
      expect(result[:success]).to be(true), "digest errors: #{result[:errors]}"
      expect(result[:manifest][:schema_version]).to eq(2)
    end

    it 'records the correct weakness identity' do
      wid = Legion::Extensions::MindGrowth::Contract::Author.weakness_id(
        owner:  'Legion::Extensions::MindGrowth::Runners::Governance',
        method: 'governance_stats'
      )
      expect(manifest[:manifest][:weakness][:id]).to eq(wid)
      expect(wid).to eq('709fbb0e391b39d4')
    end

    it 'is distinct from both closed-trial targets' do
      distinct = manifest[:manifest][:weakness][:distinct_from]
      expect(distinct).to include('Legion::Extensions::MindGrowth::Helpers::CanaryPractice#location_input')
      expect(distinct).to include('Legion::Extensions::MindGrowth::Helpers::RevisionFeedback#feedback_input')
    end
  end

  describe 'authorship separation' do
    it 'records an independent author with assistance' do
      author = manifest[:manifest][:author]
      expect(author[:name]).to eq('independent-contract-author')
      expect(author[:assistance]).to include('omp-builder')
    end

    it 'forbids proposer authorship, alteration and selection' do
      policy = manifest[:manifest][:proposer_policy]
      expect(policy).to eq(may_author: false, may_alter: false, may_select: false)
    end

    it 'excludes sealed material from the proposer projection' do
      projection = Legion::Extensions::MindGrowth::Contract::Author.proposer_projection(
        manifest: manifest[:manifest]
      )
      json = Legion::JSON.dump(projection)
      expect(json).not_to include('sealed')
      expect(json).not_to include('sealed_data')
      manifest[:manifest][:cases].each do |row|
        expect(json).not_to include(row[:sealed_data_file][:sha256])
      end
    end
  end

  describe 'failing baseline on untouched parent' do
    it 'reproduces the governance_stats defect' do
      validation = Legion::Extensions::MindGrowth::Contract::Validation.new
      result = validation.baseline(a_spec: a_spec, parent_bytes: parent_bytes, gem_root: gem_root)
      expect(result[:status]).to eq(:reproduced), "baseline did not reproduce: #{result}"
    end
  end

  describe 'in-scope repair through the native editor' do
    it 'passes all A checks after the one-statement fix' do
      validation = Legion::Extensions::MindGrowth::Contract::Validation.new
      result = validation.repair(
        a_spec: a_spec, parent_bytes: parent_bytes, gem_root: gem_root,
        scope: scope, control: repair_control
      )
      expect(result[:status]).to eq(:repaired), "repair failed: #{result}"
    end
  end

  describe 'positive and negative controls' do
    it 'accepts a separate known-good control' do
      validation = Legion::Extensions::MindGrowth::Contract::Validation.new
      result = validation.repair(
        a_spec: a_spec, parent_bytes: parent_bytes, gem_root: gem_root,
        scope: scope, control: known_good_control
      )
      expect(result[:status]).to eq(:repaired), "known-good control rejected: #{result}"
    end

    it 'rejects a deliberately wrong control' do
      validation = Legion::Extensions::MindGrowth::Contract::Validation.new
      result = validation.repair(
        a_spec: a_spec, parent_bytes: parent_bytes, gem_root: gem_root,
        scope: scope, control: wrong_control
      )
      expect(result[:status]).to eq(:rejected), "wrong control was not rejected: #{result}"
    end
  end

  describe 'registry registration' do
    it 'registers the v2 feature set with two methods' do
      features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(
        feature_set: 'mind_growth_context_v2'
      )
      expect(features.keys.sort).to eq(%w[context feedback])
      expect(features['context'][:method]).to eq('governance_stats')
      expect(features['feedback'][:method]).to eq('stats')
    end

    it 'pins input comparison, route, limits, scorer, retention and case identities' do
      m = manifest[:manifest]
      expect(m[:input_comparison]).to be_a(Hash)
      expect(m[:route]).to eq(provider: 'vllm', instance: 'helios-0001', model: 'gemma-4-31b-it')
      expect(m[:limits]).to include(output_tokens: 65_536, max_revisions: 1)
      expect(m[:scorer]).to be_a(Hash)
      expect(m[:retention]).to be_a(Hash)
      expect(m[:case_identities]).to eq(%w[c45 c52 c68])
    end

    it 'does not alter the v1 feature set' do
      v1 = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(
        feature_set: 'mind_growth_context_v1'
      )
      expect(v1['context'][:method]).to eq('location_input')
      expect(v1['feedback'][:method]).to eq('feedback_input')
    end
  end
end
