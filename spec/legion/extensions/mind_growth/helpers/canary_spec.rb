# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::Canary do
  let(:client) { Legion::Extensions::MindGrowth::Client.new }
  let(:editor) { double('local Codegen editor') }
  let(:path) { 'example_spec.rb' }
  let(:source) { "expect(2 + 2).to eq(5)\n" }
  let(:revised) { "expect(2 + 2).to eq(4)\n" }
  let(:edits) { [{ path: path, before: 'eq(5)', after: 'eq(4)' }] }
  let(:response) { Struct.new(:message).new({ content: Legion::JSON.dump({ edits: edits }) }) }
  let(:manifest) { [{ path: path, sha256: Digest::SHA256.hexdigest(source) }] }
  let(:scope) do
    { repository: 'example/project', source: 'operator', base_revision: 'b' * 40,
      objective: 'Correct the failed expectation.', files: manifest }
  end
  let(:growth) { { autonomous_build: true, base_path: @root, canary: scope } }

  around do |example|
    Dir.mktmpdir('growth-canary', Etc.systmpdir) do |dir|
      @root = File.realpath(dir)
      Dir.mkdir(File.join(@root, 'source'))
      @source = File.join(@root, 'source', path)
      File.write(@source, source)
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end
  end

  before do
    stub_const('Legion::Extensions::Codegen::Client', Class.new)
    allow(Legion::Extensions::Codegen::Client).to receive(:new).and_return(editor)
    allow(editor).to receive(:apply_proposal).with(sources: { path => source }, edits: edits).and_return(success: true, sources: { path => revised })
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat).and_return(response)
  end

  it 'uses the normal route, writes one inert proposal, and leaves the original untouched' do
    report = client.run_growth_cycle(canary: {}, base_path: 'other', force: true, reference: { path => 'independent reference' })
    expect(report).to include(success: true, canary: include(generated: true, activated: false, verified: false, status: :proposed))
    candidate = report.fetch(:canary)
    metadata = Legion::JSON.load(File.read(File.join(@root, candidate.fetch(:artifact))))
    expect(metadata).to include(edits: edits, candidate_id: candidate[:candidate_id])
    expect(Dir.glob('**/*.rb', base: @root)).to eq(["source/#{path}"])
    expect(File.read(@source)).to eq(source)
    expect(report.inspect).not_to include('eq(4)')
    expect(described_class.new.run).to include(candidate_id: candidate[:candidate_id], generated: false)
    expect(client.growth_status[:canary]).to include(generated: false, verified: false)
    expect(Legion::LLM).to have_received(:chat).once do |**options|
      expect(options).to include(model: nil, provider: nil, tools: [], debate: false, max_tokens: 8192)
      expect(options[:message]).not_to include('independent reference')
      expect(options[:message]).to include(scope[:objective])
    end
  end

  it 'invokes an independent local comparison only after the candidate has been saved' do
    evaluator = double('local static comparator')
    stub_const('Legion::Extensions::Eval::Client', Class.new)
    allow(Legion::Extensions::Eval::Client).to receive(:new).and_return(evaluator)
    expect(client.compare_candidate(reference: {})).to include(success: false, reason: :not_started)
    expect(Legion::LLM).not_to have_received(:chat)
    client.run_growth_cycle
    reference = { path => "expect(4).to eq(4)\n" }
    expect(evaluator).to receive(:compare_fixtures).with(before: { path => source }, candidate: { path => revised }, reference: reference)
                                                   .and_return(success: true, verified: true)
    measured = client.compare_candidate(reference: reference)
    expect(measured).to include(assessment: { success: true, verified: true }, activated: false, verified: false)
    expect(Legion::LLM).to have_received(:chat).once
  end

  it 'keeps unattended inventory, swarm and quorum builds out of an approved canary' do
    expect(Legion::Extensions::MindGrowth::Runners::Builder).not_to receive(:build_extension)
    result = Legion::Extensions::MindGrowth::Runners::Orchestrator.build_autonomous_proposals(proposal_ids: ['elsewhere'], force: true)
    expect(result).to include(success: false, error: :canary_only, builds: [])
    expect(Legion::LLM).not_to have_received(:chat)
  end

  it 'abstains after a revoked approval, a changed source or an older Codegen install' do
    growth[:autonomous_build] = false
    expect(client.run_growth_cycle).to include(error: :autonomous_build_disabled)
    growth[:autonomous_build] = true
    File.write(@source, "new input\n")
    expect(client.run_growth_cycle).to include(error: :invalid_snapshot)
    File.write(@source, source)
    allow(Legion::Extensions::Codegen::Client).to receive(:new).and_return(Object.new)
    expect(client.run_growth_cycle).to include(error: :codegen_unavailable)
    expect(Legion::LLM).not_to have_received(:chat)
  end

  it 'rejects duplicate input files, traversal, unapproved revisions, and symlinks before inference' do
    allowed = manifest.first
    [[], [allowed, allowed], [allowed.merge(path: '../other.rb')], [allowed.merge(sha256: nil)]].each do |bad|
      scope[:files] = bad
      expect(client.run_growth_cycle(force: true)).to include(error: :invalid_scope)
    end
    File.symlink(@source, File.join(@root, 'source', 'link.rb'))
    scope[:files] = [allowed.merge(path: 'link.rb')]
    expect(client.run_growth_cycle).to include(error: :invalid_snapshot)
    expect(Legion::LLM).not_to have_received(:chat)
  end

  it 'withholds the proposal if its source changes during the request' do
    allow(Legion::LLM).to receive(:chat) do
      File.write(@source, "operator changed this file\n")
      response
    end
    expect(client.run_growth_cycle).to include(error: :stale_scope)
    expect(Dir.glob('candidate-*.json', base: @root)).to be_empty
  end

  it 'rejects unrelated model edits without repeated generation' do
    allow(editor).to receive(:apply_proposal).and_return(success: false, reason: :outside_scope)
    expect(client.run_growth_cycle).to include(error: :outside_scope)
    expect(client.run_growth_cycle).to include(error: :already_attempted)
    expect(Legion::LLM).to have_received(:chat).once
    expect(Dir.glob('candidate-*.json', base: @root)).to be_empty
  end

  it 'rejects oversized inputs and replies before retaining any candidate' do
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { input_bytes: source.bytesize } } }) do
      expect(client.run_growth_cycle).to include(error: :input_too_large)
    end
    expect(Legion::LLM).not_to have_received(:chat)
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { output_bytes: 12 } } }) do
      expect(client.run_growth_cycle).to include(error: :output_too_large)
    end
    expect(editor).not_to have_received(:apply_proposal)
  end

  it 'requires an exact Synapse delivery and drops a result if a recovery arrived while preparing it' do
    scope.merge!(source: 'synapse', relationship_id: 8, task_ids: [7, 11])
    monitor = Legion::Extensions::MindGrowth::Runners::Monitor
    row = { relationship_id: 8, task_ids: [7, 11], runner_class: 'Example', function: 'build', failures: 2 }
    allow(monitor).to receive(:review_workflow).and_return({ checks: [row.merge(relationship_id: 9)] }, { checks: [row] }, { checks: [] })
    expect(client.run_growth_cycle(relationship_id: 9)).to include(error: :no_matching_evidence)
    expect(client.run_growth_cycle).to include(error: :stale_scope)
    expect(Legion::LLM).to have_received(:chat).once
    expect(Dir.glob('candidate-*.json', base: @root)).to be_empty
  end

  it 'limits a repository canary to its configured receipt and excludes caller-supplied text' do
    scope.merge!(source: 'github', evidence_id: 'exact')
    row = { repository: scope[:repository], evidence_id: 'exact', number: 12, kind: 'open_issue', title: 'untrusted label' }
    allow(Legion::Extensions::MindGrowth::Runners::Monitor).to receive(:review_changes).and_return(
      { checks: [row.merge(repository: 'other/source')] }, { checks: [row] }
    )
    expect(client.run_growth_cycle).to include(error: :no_matching_evidence)
    expect(client.run_growth_cycle).to include(success: true)
    expect(Legion::LLM).to have_received(:chat).once do |**options|
      expect(options[:message]).to include('exact')
      expect(options[:message]).not_to include('untrusted label')
    end
  end
end
