# frozen_string_literal: true

require 'digest/sha2'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/successor_outcome'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome, 'non-v1 loaded mechanism match' do
  let(:sha) { 'a' * 64 }
  let(:input_sha256) { 'b' * 64 }
  let(:v1_features) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v1') }
  let(:v2_features) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v2') }
  let(:v3_features) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v3') }

  def source_entry(feature:)
    { owner: feature[:owner], method: feature[:method], path: "/installed/#{feature[:path]}", sha256: sha }
  end

  def mechanism_entry(feature:, output_sha256: sha)
    { owner: feature[:owner], method: feature[:method], path: "/installed/#{feature[:path]}",
      sha256: sha, input_sha256: sha, output_sha256: output_sha256 }
  end

  def request_entry(input_sha256:)
    { sha256: sha, path: '/canary', input_sha256: sha, output_sha256: input_sha256 }
  end

  def build_loaded(features:, feature_set:)
    sources = features.to_h { |_role, feature| [feature[:path], source_entry(feature: feature)] }
    digests = features.to_h { |_role, feature| [feature[:path], sha] }
    { loaded: true, pid: Process.pid, feature_set: feature_set, source_set_sha256: sha,
               loaded_sources: sources, source_digests: digests }
  end

  around do |example|
    Dir.mktmpdir('outcome-nonv1-') do |directory|
      @root = directory
      example.run
    end
  end

  # ── v2 mechanism match ───────────────────────────────────────────

  it 'matches a valid v2 mechanism when loaded sources are covered' do
    loaded = build_loaded(features: v2_features, feature_set: 'mind_growth_context_v2')
    mechanism = { request_input:    request_entry(input_sha256: input_sha256),
                  governance_stats: mechanism_entry(feature: v2_features['context'], output_sha256: input_sha256),
                  stats:            mechanism_entry(feature: v2_features['feedback'], output_sha256: 'c' * 64) }
    outcome = described_class.new(root: @root)
    expect(outcome.send(:loaded_mechanisms_match?, loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(true)
  end

  # ── v1 backward compatibility ────────────────────────────────────

  it 'matches a valid v1 mechanism without feature_set (legacy)' do
    loaded = build_loaded(features: v1_features, feature_set: nil)
    loaded.delete(:feature_set)
    loaded.delete(:source_digests)
    mechanism = { request_input:  request_entry(input_sha256: input_sha256),
                  location_input: mechanism_entry(feature: v1_features['context'], output_sha256: input_sha256),
                  feedback_input: mechanism_entry(feature: v1_features['feedback'], output_sha256: 'c' * 64) }
    outcome = described_class.new(root: @root)
    expect(outcome.send(:loaded_mechanisms_match?, loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(true)
  end

  # ── v3 preparation method ───────────────────────────────────────

  it 'matches v3 when prepare_verification_input output differs from input' do
    loaded = build_loaded(features: v3_features, feature_set: 'mind_growth_context_v3')
    mechanism = { request_input:              request_entry(input_sha256: input_sha256),
                  prepare_verification_input: mechanism_entry(feature: v3_features['context'], output_sha256: 'c' * 64),
                  feedback_input:             mechanism_entry(feature: v3_features['feedback'], output_sha256: 'd' * 64),
                  location_input:             { owner: 'Other', method: 'location_input', path: '/other', sha256: sha,
                                    input_sha256: sha, output_sha256: input_sha256 } }
    outcome = described_class.new(root: @root)
    expect(outcome.send(:loaded_mechanisms_match?, loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(true)
  end

  # ── Wrong identity: fail closed ──────────────────────────────────

  it 'rejects when v2 loaded sources use v1 method names in the mechanism' do
    loaded = build_loaded(features: v2_features, feature_set: 'mind_growth_context_v2')
    mechanism = { request_input:  request_entry(input_sha256: input_sha256),
                  location_input: mechanism_entry(feature: v1_features['context']),
                  feedback_input: mechanism_entry(feature: v1_features['feedback']) }
    outcome = described_class.new(root: @root)
    expect(outcome.send(:loaded_mechanisms_match?, loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(false)
  end

  it 'rejects when feature_set is set but source_digests are missing (schema 2 strict)' do
    loaded = build_loaded(features: v2_features, feature_set: 'mind_growth_context_v2')
    loaded.delete(:source_digests)
    mechanism = { request_input:    request_entry(input_sha256: input_sha256),
                  governance_stats: mechanism_entry(feature: v2_features['context']),
                  stats:            mechanism_entry(feature: v2_features['feedback']) }
    outcome = described_class.new(root: @root)
    expect(outcome.send(:loaded_mechanisms_match?, loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(false)
  end

  it 'rejects when feature_set is unknown' do
    loaded = build_loaded(features: v1_features, feature_set: 'nonexistent_v99')
    mechanism = { request_input:  request_entry(input_sha256: input_sha256),
                  location_input: mechanism_entry(feature: v1_features['context']),
                  feedback_input: mechanism_entry(feature: v1_features['feedback']) }
    outcome = described_class.new(root: @root)
    expect(outcome.send(:loaded_mechanisms_match?, loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(false)
  end

  # ── probe_binding? feature_set enforcement ───────────────────────

  it 'rejects probe_binding when probe feature_set differs from loaded' do
    loaded = build_loaded(features: v2_features, feature_set: 'mind_growth_context_v2')
    loaded[:reference] = { generation_id: sha }
    probe = { pid: Process.pid, reference: { generation_id: sha }, source_set_sha256: sha,
              input_sha256: input_sha256, feature_set: 'mind_growth_context_v1',
              mechanism: { request_input:  request_entry(input_sha256: input_sha256),
                           location_input: mechanism_entry(feature: v1_features['context']),
                           feedback_input: mechanism_entry(feature: v1_features['feedback']) } }
    outcome = described_class.new(root: @root)
    expect(outcome.send(:probe_binding?, probe: probe, loaded: loaded)).to be(false)
  end

  it 'accepts probe_binding when both use v2 feature_set with matching sources' do
    loaded = build_loaded(features: v2_features, feature_set: 'mind_growth_context_v2')
    loaded[:reference] = { generation_id: sha }
    mechanism = { request_input:    request_entry(input_sha256: input_sha256),
                  governance_stats: mechanism_entry(feature: v2_features['context'], output_sha256: input_sha256),
                  stats:            mechanism_entry(feature: v2_features['feedback'], output_sha256: 'c' * 64) }
    probe = { pid: Process.pid, reference: { generation_id: sha }, source_set_sha256: sha,
              input_sha256: input_sha256, feature_set: 'mind_growth_context_v2', mechanism: mechanism }
    outcome = described_class.new(root: @root)
    expect(outcome.send(:probe_binding?, probe: probe, loaded: loaded)).to be(true)
  end
end
