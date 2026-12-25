# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/candidate_verification'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateVerification, 'rejected history request contract' do
  let(:verifier) { described_class.new }
  let(:reference) { { kind: 'verification', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:request) do
    value = { mode: 'baseline', trial_id: 'separate-episode', run_id: 'fresh-parent', source_root: '/private/operator/source', path: 'lib/example.rb',
              source_layout: 'canonical' }
    %i[scope spec prelude suite verification_dependencies].each do |name|
      value[:"#{name}_path"] = "/private/operator/#{name}"
      value[:"#{name}_sha256"] = 'c' * 64
    end
    value
  end

  it 'keeps the old canonical and flat baseline request contracts valid when history is absent' do
    expect(verifier.send(:valid_request?, request: request)).to be(true)
    flat = request.except(:source_layout, :verification_dependencies_path, :verification_dependencies_sha256)
    expect(verifier.send(:valid_request?, request: flat)).to be(true)
  end

  it 'accepts exactly one pinned prior verification identity on a canonical baseline request' do
    request[:rejected_history] = reference

    expect(verifier.send(:valid_request?, request: request)).to be(true)
  end

  it 'does not grant history access to flat baselines or other request modes' do
    request[:rejected_history] = reference
    flat = request.except(:source_layout, :verification_dependencies_path, :verification_dependencies_sha256)
    expect(verifier.send(:valid_request?, request: flat)).to be(false)
    request[:mode] = 'operator_control'
    expect(verifier.send(:valid_request?, request: request)).to be(false)
  end

  it 'rejects unpinned, path-bearing, multiple, nested or incorrectly typed references' do
    invalid = [nil, [reference], reference.except(:record_sha256), reference.merge(root: '/private/other'),
               reference.merge(rejected_history: reference), reference.merge(kind: 'evaluation'),
               reference.merge(id: 'unearned'), reference.merge(record_sha256: 'changed'),
               reference.transform_keys(&:to_s)]

    invalid.each do |value|
      expect(verifier.send(:valid_request?, request: request.merge(rejected_history: value))).to be(false)
    end
  end
end
