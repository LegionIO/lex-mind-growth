# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/candidate_verification'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateVerification, 'task context request contract' do
  let(:verifier) { described_class.new }
  let(:grant) do
    { path: 'lib/example.rb', source_sha256: 'd' * 64, selector: { method: 'call', line: 3, sha256: 'e' * 64 },
      span: { first_line: 2, last_line: 5 }, excerpt_sha256: 'f' * 64 }
  end
  let(:request) do
    value = { mode: 'baseline', trial_id: 'explicit-context', run_id: 'fresh-parent', source_root: '/private/operator/source',
              path: 'lib/example.rb', source_layout: 'canonical' }
    %i[scope spec prelude suite verification_dependencies].each do |name|
      value[:"#{name}_path"] = "/private/operator/#{name}"
      value[:"#{name}_sha256"] = 'c' * 64
    end
    value
  end

  it 'keeps absent context valid without implicitly creating a grant' do
    expect(verifier.send(:valid_request?, request: request)).to be(true)
    expect(request).not_to have_key(:task_context)
  end

  it 'rejects alternate paths, supplied source, root overrides, missing pins and multiple grants' do
    invalid = [nil, [grant], grant.merge(path: 'lib/other.rb'), grant.merge(path: '/private/other.rb'),
               grant.merge(text: 'unapproved source'), grant.merge(source_root: '/private/other'),
               grant.except(:excerpt_sha256), grant.merge(source_sha256: 'unearned'), grant.merge(excerpt_sha256: 'unearned')]
    invalid.each do |value|
      expect(verifier.send(:valid_request?, request: request.merge(task_context: value))).to be(false)
    end
  end

  it 'requires a pinned selected statement inside a complete ordered span' do
    invalid = [grant.merge(selector: { method: '', line: 3, sha256: 'e' * 64 }), grant.merge(selector: grant[:selector].except(:sha256)),
               grant.merge(selector: grant[:selector].merge(line: 0)), grant.merge(span: { first_line: 4, last_line: 2 }),
               grant.merge(span: { first_line: 4, last_line: 5 }), grant.merge(span: { first_line: 2, last_line: '5' }),
               grant.merge(span: grant[:span].merge(text: 'unapproved'))]
    invalid.each do |value|
      expect(verifier.send(:valid_request?, request: request.merge(task_context: value))).to be(false)
    end
  end

  it 'accepts one pinned visibility grant only on the existing canonical target' do
    expect(verifier.send(:valid_request?, request: request.merge(task_context: grant))).to be(true)
    flat = request.except(:source_layout, :verification_dependencies_path, :verification_dependencies_sha256)
    expect(verifier.send(:valid_request?, request: flat.merge(task_context: grant))).to be(false)
  end
end
