# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/successor_probe'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorProbe, '.bound_mechanism?' do
  let(:sha) { 'a' * 64 }
  let(:input_sha256) { 'b' * 64 }
  let(:v1_features) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v1') }
  let(:v2_features) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v2') }
  let(:v3_features) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v3') }

  def source_entry(feature:, digest: sha)
    { owner: feature[:owner], method: feature[:method], path: "/installed/#{feature[:path]}", sha256: digest }
  end

  def mechanism_entry(feature:, output_sha256: sha)
    { owner: feature[:owner], method: feature[:method], path: "/installed/#{feature[:path]}",
      sha256: sha, input_sha256: sha, output_sha256: output_sha256 }
  end

  def build_loaded(features:, feature_set:)
    sources = features.to_h { |_role, feature| [feature[:path], source_entry(feature: feature)] }
    digests = features.to_h { |_role, feature| [feature[:path], sha] }
    { loaded: true, pid: Process.pid, feature_set: feature_set, source_set_sha256: sha,
               loaded_sources: sources, source_digests: digests }
  end

  def request_entry(input_sha256:)
    { sha256: sha, path: '/canary', input_sha256: sha, output_sha256: input_sha256 }
  end

  # ── v1 backward compatibility ────────────────────────────────────

  it 'accepts a valid v1 mechanism with explicit feature_set' do
    loaded = build_loaded(features: v1_features, feature_set: 'mind_growth_context_v1')
    mechanism = { request_input:  request_entry(input_sha256: input_sha256),
                  location_input: mechanism_entry(feature: v1_features['context'], output_sha256: input_sha256),
                  feedback_input: mechanism_entry(feature: v1_features['feedback'], output_sha256: 'c' * 64) }
    expect(described_class.bound_mechanism?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(true)
  end

  it 'accepts a v1 mechanism when feature_set is nil (legacy, no digest check)' do
    loaded = build_loaded(features: v1_features, feature_set: nil)
    loaded.delete(:source_digests)
    loaded.delete(:feature_set)
    mechanism = { request_input:  request_entry(input_sha256: input_sha256),
                  location_input: mechanism_entry(feature: v1_features['context'], output_sha256: input_sha256),
                  feedback_input: mechanism_entry(feature: v1_features['feedback'], output_sha256: 'c' * 64) }
    expect(described_class.bound_mechanism?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(true)
  end

  it 'rejects legacy v1 when location_input output does not match the delivered input' do
    loaded = build_loaded(features: v1_features, feature_set: nil)
    loaded.delete(:feature_set)
    # location_input output defaults to sha ('a'*64), not input_sha256 ('b'*64)
    mechanism = { request_input:  request_entry(input_sha256: input_sha256),
                  location_input: mechanism_entry(feature: v1_features['context'], output_sha256: 'a' * 64),
                  feedback_input: mechanism_entry(feature: v1_features['feedback']) }
    expect(described_class.bound_mechanism?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(false)
  end

  # ── v2 non-default target resolution ─────────────────────────────

  it 'accepts v2 when loaded sources are covered by mechanism entries' do
    loaded = build_loaded(features: v2_features, feature_set: 'mind_growth_context_v2')
    mechanism = { request_input:    request_entry(input_sha256: input_sha256),
                  governance_stats: mechanism_entry(feature: v2_features['context'], output_sha256: input_sha256),
                  stats:            mechanism_entry(feature: v2_features['feedback'], output_sha256: 'c' * 64) }
    expect(described_class.bound_mechanism?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(true)
  end

  # ── v3: preparation method output is NOT the delivered input ─────

  it 'accepts v3 even when prepare_verification_input output differs from input' do
    loaded = build_loaded(features: v3_features, feature_set: 'mind_growth_context_v3')
    # v3 context method (prepare_verification_input) output is feedback digest, not the input
    mechanism = { request_input:              request_entry(input_sha256: input_sha256),
                  location_input:             { owner: 'Legion::Extensions::MindGrowth::Helpers::CanaryPractice', method: 'location_input',
                                    path: '/other/canary_practice.rb', sha256: sha, input_sha256: sha, output_sha256: input_sha256 },
                  prepare_verification_input: mechanism_entry(feature: v3_features['context'], output_sha256: 'c' * 64),
                  feedback_input:             mechanism_entry(feature: v3_features['feedback'], output_sha256: 'd' * 64) }
    expect(described_class.bound_mechanism?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(true)
  end

  # ── Wrong identity: fail closed ──────────────────────────────────

  it 'rejects when feature_set is v2 but mechanism uses v1 method names' do
    loaded = build_loaded(features: v2_features, feature_set: 'mind_growth_context_v2')
    mechanism = { request_input:  request_entry(input_sha256: input_sha256),
                  location_input: mechanism_entry(feature: v1_features['context']),
                  feedback_input: mechanism_entry(feature: v1_features['feedback']) }
    expect(described_class.bound_mechanism?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(false)
  end

  it 'rejects when feature_set is v1 but mechanism uses v2 method names' do
    loaded = build_loaded(features: v1_features, feature_set: 'mind_growth_context_v1')
    mechanism = { request_input:    request_entry(input_sha256: input_sha256),
                  governance_stats: mechanism_entry(feature: v2_features['context']),
                  stats:            mechanism_entry(feature: v2_features['feedback']) }
    expect(described_class.bound_mechanism?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(false)
  end

  it 'rejects when loaded_sources owner does not match the registered feature' do
    loaded = build_loaded(features: v2_features, feature_set: 'mind_growth_context_v2')
    context_path = v2_features.fetch('context')[:path]
    loaded[:loaded_sources][context_path] = loaded[:loaded_sources][context_path].merge(owner: 'Fake::Owner')
    mechanism = { request_input:    request_entry(input_sha256: input_sha256),
                  governance_stats: mechanism_entry(feature: v2_features['context']),
                  stats:            mechanism_entry(feature: v2_features['feedback']) }
    expect(described_class.bound_mechanism?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(false)
  end

  it 'rejects when request_input output does not match input' do
    loaded = build_loaded(features: v1_features, feature_set: 'mind_growth_context_v1')
    mechanism = { request_input:  request_entry(input_sha256: input_sha256).merge(output_sha256: 'd' * 64),
                  location_input: mechanism_entry(feature: v1_features['context']),
                  feedback_input: mechanism_entry(feature: v1_features['feedback']) }
    expect(described_class.bound_mechanism?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(false)
  end

  it 'rejects when source_digests do not match loaded_sources sha256' do
    loaded = build_loaded(features: v2_features, feature_set: 'mind_growth_context_v2')
    context_path = v2_features.fetch('context')[:path]
    loaded[:source_digests][context_path] = 'e' * 64
    mechanism = { request_input:    request_entry(input_sha256: input_sha256),
                  governance_stats: mechanism_entry(feature: v2_features['context']),
                  stats:            mechanism_entry(feature: v2_features['feedback']) }
    expect(described_class.bound_mechanism?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(false)
  end

  it 'rejects when feature_set is set but source_digests is missing (schema 2 strict)' do
    loaded = build_loaded(features: v2_features, feature_set: 'mind_growth_context_v2')
    loaded.delete(:source_digests)
    mechanism = { request_input:    request_entry(input_sha256: input_sha256),
                  governance_stats: mechanism_entry(feature: v2_features['context']),
                  stats:            mechanism_entry(feature: v2_features['feedback']) }
    expect(described_class.bound_mechanism?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(false)
  end

  it 'rejects an unknown feature_set' do
    loaded = build_loaded(features: v1_features, feature_set: 'nonexistent_v99')
    mechanism = { request_input:  request_entry(input_sha256: input_sha256),
                  location_input: mechanism_entry(feature: v1_features['context']),
                  feedback_input: mechanism_entry(feature: v1_features['feedback']) }
    expect(described_class.bound_mechanism?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)).to be(false)
  end
end
