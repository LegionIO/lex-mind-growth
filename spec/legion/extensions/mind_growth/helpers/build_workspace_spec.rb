# frozen_string_literal: true

require 'tmpdir'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::BuildWorkspace do
  let(:client) { Legion::Extensions::MindGrowth::Client.new }
  let(:proposer) { Legion::Extensions::MindGrowth::Runners::Proposer }
  let(:verifier) { Legion::Extensions::Exec::Runners::Bundler }
  let(:proposal_id) do
    client.propose_concept(name: 'lex-reviewable', category: :communication, description: 'Review a project', enrich: false).dig(:proposal, :id)
  end
  let(:project) { File.join(@root, 'lex-reviewable') }
  let(:suite) do
    { success: true, exit_code: 0, parsed: { examples: 3, failures: 0, pending: 1, passed: true, errors_outside_of_examples: 0 } }
  end
  let(:lint) { { success: true, exit_code: 0, parsed: { files: 5, offenses: 0, clean: true } } }
  let(:evidence) { { success: true, rspec: suite, rubocop: lint } }

  around do |example|
    Dir.mktmpdir('approved-workspace-', Etc.systmpdir) do |root|
      @root = File.realpath(root)
      Dir.mkdir(project)
      Legion::Settings.with_overlay(extensions: { mind_growth: { base_path: @root, autonomous_build: false } }) do
        example.run
      end
    end
  end

  before do
    proposer.instance_variable_get(:@proposal_store).set(nil)
    stub_const('Legion::Extensions::Exec', Module.new do
      def self.remote_invocable? = false
      def self.mcp_tools? = false
      def self.settings = { enabled: true }
    end)
    stub_const('Legion::Extensions::Exec::Runners::Bundler', Module.new)
    allow(verifier).to receive(:verify_project).and_return(evidence)
    expect(verifier).not_to receive(:install)
    expect(verifier).not_to receive(:exec_rspec)
    expect(verifier).not_to receive(:exec_rubocop)
  end

  def approve
    scores = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |name| [name, 0.8] }
    expect(client.evaluate_proposal(proposal_id: proposal_id, scores: scores)).to include(approved: true)
  end

  def inspect_project(**)
    client.validate_proposal(proposal_id: proposal_id, verify_project: true, **)
  end

  it 'keeps metadata validation read-only for ordinary callers and untrusted task fields' do
    approve
    expect(client.validate_proposal(proposal_id: proposal_id)).to include(valid: true)
    result = Legion::Extensions::MindGrowth::Runners::Validator.validate_proposal(proposal_id: proposal_id, verify_project: true, path: @root)
    expect(result).to include(valid: true)
    expect(result).not_to have_key(:project)
    expect(verifier).not_to have_received(:verify_project)
  end

  it 'preserves the required proposal ID and forwards existing metadata keywords' do
    expect { client.validate_proposal }.to raise_error(ArgumentError, /proposal_id/)
    expect(Legion::Extensions::MindGrowth::Runners::Validator).to receive(:validate_proposal)
      .with(proposal_id: proposal_id, task_id: 19, trace_id: 'fixture').and_call_original
    result = client.validate_proposal(proposal_id: proposal_id, task_id: 19, trace_id: 'fixture')
    expect(result).to include(valid: true, proposal_id: proposal_id)
    expect(verifier).not_to have_received(:verify_project)
  end

  it 'requires approval before a build or a local check' do
    expect(inspect_project[:project]).to include(success: false, error: :not_approved)
    expect(client.build_extension(proposal_id: proposal_id, approved: true)).to include(success: false, error: :not_approved)
    expect(client.build_status(proposal_id: proposal_id)).to include(status: :proposed)
    expect(verifier).not_to have_received(:verify_project)
    expect(Dir.children(project)).to be_empty
  end

  it 'selects the approved project by name and never consumes a supplied path or test result' do
    approve
    result = inspect_project(path: @root, base_path: @root, rspec: { success: false }, rubocop: { clean: false })
    expect(verifier).to have_received(:verify_project).once.with(path: project)
    expect(result).to include(valid: true, project: include(stage: :test, rspec: suite[:parsed], rubocop: lint[:parsed]))
    expect(client.build_status(proposal_id: proposal_id)).to include(status: :approved)
    expect(Dir.children(project)).to be_empty
  end

  it 'requires local-only execution and disabled MCP exposure' do
    approve
    allow(Legion::Extensions::Exec).to receive(:remote_invocable?).and_return(true)
    expect(inspect_project[:project]).to include(error: :local_only)
    allow(Legion::Extensions::Exec).to receive(:remote_invocable?).and_return(false)
    allow(Legion::Extensions::Exec).to receive(:mcp_tools?).and_return(true)
    expect(inspect_project[:project]).to include(error: :local_only)
    expect(verifier).not_to have_received(:verify_project)
  end

  it 'honors Exec being disabled on a local host' do
    approve
    allow(Legion::Extensions::Exec).to receive(:settings).and_return(enabled: false)
    expect(inspect_project[:project]).to include(error: :disabled)
    expect(verifier).not_to have_received(:verify_project)
  end

  it 'declines an absent or disallowed workspace' do
    approve
    [{ base_path: nil }, { base_path: Dir.pwd }, { enabled: false }].each do |policy|
      Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
        expect(inspect_project[:project]).to include(success: false)
      end
    end
    expect(verifier).not_to have_received(:verify_project)
  end

  it 'keeps a project symlink from selecting another directory' do
    approve
    link = client.propose_concept(name: 'lex-linked', category: :communication, description: 'Link', enrich: false).dig(:proposal, :id)
    client.approve_proposal(proposal_id: link)
    File.symlink(project, File.join(@root, 'lex-linked'))
    check = client.validate_proposal(proposal_id: link, verify_project: true)
    expect(check[:project]).to include(success: false, error: :invalid_project)
    expect(verifier).not_to have_received(:verify_project)
  end

  it 'fails a timed-out suite before lint and preserves the reason' do
    approve
    allow(verifier).to receive(:verify_project).and_return(success: false, rspec: { success: false, error: :timeout }, error: :timeout)
    result = inspect_project
    expect(result).to include(success: false, valid: false, project: include(success: false, reason: :timeout))
    expect(result.dig(:project, :rspec)).to include(error: :timeout)
    expect(result[:project]).not_to have_key(:rubocop)
    expect(verifier).to have_received(:verify_project).once
  end

  it 'does not credit missing, truncated, contradictory or empty evidence' do
    approve
    [nil, evidence.except(:rspec), evidence.except(:rubocop), evidence.merge(success: false), evidence.merge(rspec: suite.merge(truncated: true)),
     evidence.merge(truncated: true),
     evidence.merge(rspec: suite.merge(exit_code: 1)),
     evidence.merge(rspec: suite.merge(parsed: suite[:parsed].except(:errors_outside_of_examples))),
     evidence.merge(rspec: suite.merge(parsed: suite[:parsed].merge(errors_outside_of_examples: 1))),
     evidence.merge(rspec: suite.merge(parsed: suite[:parsed].merge(pending: 3))),
     evidence.merge(rubocop: lint.merge(parsed: lint[:parsed].merge(files: 0)))].each do |report|
      allow(verifier).to receive(:verify_project).and_return(report)
      expect(inspect_project).to include(valid: false, project: include(success: false, reason: :unverified_checks))
    end
    allow(verifier).to receive(:verify_project).and_return(evidence.merge(error: :timeout))
    expect(inspect_project).to include(valid: false, project: include(success: false, reason: :timeout))
  end

  it 'rejects a stale result when the proposal is revoked during the check' do
    approve
    allow(verifier).to receive(:verify_project) do
      client.reject_proposal(proposal_id: proposal_id, reason: 'withdrawn')
      evidence
    end
    expect(inspect_project).to include(success: false, project: include(error: :stale_verification))
    expect(client.build_status(proposal_id: proposal_id)).to include(status: :rejected)
  end

  it 'uses the same verifier in an approved build and stops before registration on the first refused check' do
    approve
    builder = Legion::Extensions::MindGrowth::Runners::Builder
    allow(builder).to receive(:scaffold_stage).and_return(success: true, files: 1)
    allow(builder).to receive(:implement_stage).and_return(success: true, files_implemented: 1)
    expect(builder).not_to receive(:validate_stage)
    expect(builder).not_to receive(:register_stage)
    allow(verifier).to receive(:verify_project).and_return(success: false, error: :invalid_project)
    result = client.build_extension(proposal_id: proposal_id)
    expect(verifier).to have_received(:verify_project).once.with(path: project)
    expect(result[:pipeline][:errors]).to contain_exactly(include(stage: :test, reason: :invalid_project))
    expect(result[:proposal]).to include(status: :build_failed)
  end
end
