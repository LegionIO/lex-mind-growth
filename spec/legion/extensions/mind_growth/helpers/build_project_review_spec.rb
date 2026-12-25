# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'legion/extensions/eval'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::BuildProjectReview do
  around do |example|
    Dir.mktmpdir('review-root-', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      Legion::Settings.with_overlay(extensions: { mind_growth: { base_path: @root } }) { example.run }
    end
  end

  let(:proposal) do
    Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
      name: 'lex-root-check', module_name: 'RootCheck', category: :cognition, description: 'Verify the configured project boundary.'
    )
  end

  it 'passes an approved canonical descendant to the real Eval client without granting an unrelated root' do
    path = File.join(@root, 'nested', 'lex-root-check')
    FileUtils.mkdir_p(path)
    sources = { 'lib/target.rb' => "module RootCheck; end\n" }
    expect(Legion::Extensions::Eval::Client).to receive(:new).with(project_roots: [path]).and_wrap_original do |constructor, **options|
      client = constructor.call(**options)
      expect(client).to receive(:review_project).with(path: path, sources: sources,
                                                      context: { source: 'mind_growth', proposal_id: proposal.id, project_path: path }).and_call_original
      client
    end
    # This incomplete project must still fail Eval's real bundle/spec gates.
    expect(described_class.new(proposal: proposal, path: path).call(sources: sources)).to include(success: false)
  end

  it 'refuses a sibling outside the configured root before constructing any trusted Eval client' do
    Dir.mktmpdir('unapproved-review-root-', Etc.systmpdir) do |directory|
      path = File.join(File.realpath(directory), 'lex-root-check')
      Dir.mkdir(path)
      expect(Legion::Extensions::Eval::Client).not_to receive(:new)
      expect(described_class.new(proposal: proposal, path: path).call(sources: {})).to include(success: false, reason: :invalid_project)
    end
  end
end
