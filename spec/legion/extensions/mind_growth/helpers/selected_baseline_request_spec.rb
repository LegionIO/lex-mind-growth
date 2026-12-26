# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/candidate_verification'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateVerification, 'selected baseline request contract' do
  let(:verifier) { described_class.new }
  let(:reference) { { worker_id: 'selected-worker', generation_id: 'a' * 64, selection_id: 'b' * 64, manifest_sha256: 'c' * 64 } }
  let(:request) do
    value = { mode: 'baseline', trial_id: 'next-job', run_id: 'new-run', source_root: '/private/operator/source',
              path: 'lib/example.rb', source_layout: 'canonical' }
    %i[scope spec prelude suite verification_dependencies].each do |name|
      value[:"#{name}_path"] = "/private/operator/#{name}"
      value[:"#{name}_sha256"] = 'd' * 64
    end
    value
  end

  it 'preserves G0 document requirements without a mandatory selected identity' do
    expect(verifier.send(:valid_request?, request: request)).to be(true)
    expect(verifier.send(:valid_request?, request: request.except(:verification_dependencies_path, :verification_dependencies_sha256))).to be(false)
  end

  it 'admits a selected reference with direct private snapshot inputs or a complete explicit document' do
    request[:selected_baseline] = reference
    expect(verifier.send(:valid_request?, request: request)).to be(true)
    direct = request.except(:verification_dependencies_path, :verification_dependencies_sha256)
    expect(verifier.send(:valid_request?, request: direct)).to be(true)
    expect(verifier.send(:valid_request?, request: request.except(:verification_dependencies_sha256))).to be(false)
  end

  it 'rejects partial, unpinned, path-bearing and alternate-mode references' do
    invalid = [nil, [reference], reference.except(:manifest_sha256), reference.merge(worker_id: '../other'),
               reference.merge(generation_id: 'unearned'), reference.merge(sources: {}), reference.merge(path: '/other')]
    invalid.each { |value| expect(verifier.send(:valid_request?, request: request.merge(selected_baseline: value))).to be(false) }
    flat = request.except(:source_layout, :verification_dependencies_path, :verification_dependencies_sha256)
    expect(verifier.send(:valid_request?, request: flat.merge(selected_baseline: reference))).to be(false)
  end
end
