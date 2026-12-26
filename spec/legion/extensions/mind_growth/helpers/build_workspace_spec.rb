# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'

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
      def self.remote_invocable? = true
      def self.mcp_tools? = true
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

  it 'requires explicit owner approval or a passing evaluation before a verified local build' do
    expect(Legion::Extensions::MindGrowth::Runners::Builder).not_to receive(:scaffold_stage)
    expect(client.build_approved_extension(proposal_id: 'missing')).to eq(success: false, error: :not_found)
    expect(client.build_approved_extension(proposal_id: proposal_id, approved: true, force: true)).to include(error: :not_approved)
    allow(proposer).to receive(:llm_connected?).and_return(false)
    expect(client.evaluate_proposal(proposal_id: proposal_id)[:approved]).to be(true)
    held = client.build_approved_extension(proposal_id: proposal_id, manual_decision: :approved, require_verifier: false)
    expect(held).to include(success: false, error: :owner_approval_required, proposal: include(status: :approved))
    expect(held[:pipeline][:errors]).to contain_exactly(include(step: :preflight))
    client.approve_proposal(proposal_id: proposal_id)
    hide_const('Legion::Extensions::Exec')
    expect(client.build_approved_extension(proposal_id: proposal_id, require_verifier: false)).to include(error: :exec_unavailable)
    expect(client.build_status(proposal_id: proposal_id)).to include(status: :approved)
  end

  it 'rejects a write targeting the current checkout but preserves validation-only review' do
    approve
    Dir.mkdir(File.join(project, '.git'))
    nested = File.join(project, 'lib')
    Dir.mkdir(nested)
    expect(Legion::Extensions::MindGrowth::Runners::Builder).not_to receive(:scaffold_stage)
    Dir.chdir(nested) do
      expect(client.build_extension(proposal_id: proposal_id)).to include(error: :base_path_in_working_tree)
      expect(client.build_approved_extension(proposal_id: proposal_id)).to include(error: :base_path_in_working_tree)
      expect(inspect_project).to include(valid: true)
    end
    expect(client.build_status(proposal_id: proposal_id)).to include(status: :approved)
    expect(Dir.children(nested)).to be_empty
  end

  it 'detects a changed working directory after approval and before writing' do
    approve
    plan = described_class.new
    proposal = proposer.get_proposal_object(proposal_id)
    expect(plan.prepare(proposal: proposal, writing: true, require_review: true)).to include(success: true)
    proposal.transition!(:building)
    expect(plan).to be_writable
    Dir.chdir(project) { expect(plan).not_to be_writable }
    expect(Dir.children(project)).to be_empty
  end

  it 'protects the actual checkout on the older direct build path without Exec' do
    approve
    hide_const('Legion::Extensions::Exec')
    expect(Legion::Extensions::MindGrowth::Runners::Builder).not_to receive(:scaffold_stage)
    Dir.chdir(project) do
      expect(client.build_extension(proposal_id: proposal_id, base_path: @root)).to include(error: :base_path_in_working_tree)
    end
    expect(client.build_status(proposal_id: proposal_id)).to include(status: :approved)
  end

  it 'uses the configured destination and honors withdrawn operation approval before writing a model response' do
    hide_const('Legion::Extensions::Codegen') if defined?(Legion::Extensions::Codegen)
    client.approve_proposal(proposal_id: proposal_id)
    target = File.join(project, 'lib', 'runners', 'test.rb')
    previous = "def review = :waiting\n"
    builder = Legion::Extensions::MindGrowth::Runners::Builder
    allow(builder).to receive(:scaffold_stage) do
      FileUtils.mkdir_p(File.dirname(target))
      File.write(target, previous)
      File.write(File.join(project, 'Gemfile'), "source 'https://rubygems.org'\n")
      File.write(File.join(project, 'Gemfile.lock'), "unit dependency fixture\n")
      { success: true, stage: :scaffold, path: project }
    end
    allow(verifier).to receive(:prepare_project) do
      { success: true, created_lock: false,
        gemfile_sha256: Digest::SHA256.file(File.join(project, 'Gemfile')).hexdigest,
        lock_sha256: Digest::SHA256.file(File.join(project, 'Gemfile.lock')).hexdigest }
    end
    allow(builder).to receive(:llm_connected?).and_return(true)
    allow(builder).to receive(:model_text) do
      client.reject_proposal(proposal_id: proposal_id)
      'def review = :changed'
    end
    expect(verifier).not_to receive(:verify_project)
    result = client.build_approved_extension(proposal_id: proposal_id, base_path: Dir.pwd)
    expect(result[:pipeline][:errors]).to contain_exactly(include(stage: :implement, reason: :not_approved))
    expect(result).to include(success: false, error: :not_approved)
    expect(result[:proposal]).to include(status: :rejected)
    expect(File.read(target)).to eq(previous)
  end

  it 'selects the approved project by name and never consumes a supplied path or test result' do
    approve
    result = inspect_project(path: @root, base_path: @root, rspec: { success: false }, rubocop: { clean: false })
    expect(verifier).to have_received(:verify_project).once.with(path: project)
    expect(result).to include(valid: true, project: include(stage: :test, rspec: suite[:parsed], rubocop: lint[:parsed]))
    expect(client.build_status(proposal_id: proposal_id)).to include(status: :approved)
    expect(Dir.children(project)).to be_empty
  end

  it 'uses the approved operation and project scope when both fleet exposure settings are enabled' do
    expect(inspect_project[:project]).to include(success: false, error: :not_approved)
    expect(verifier).not_to have_received(:verify_project)
    approve
    expect(inspect_project[:project]).to include(success: true, path: project)
    expect(verifier).to have_received(:verify_project).once.with(path: project)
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
    allow(builder).to receive_messages(scaffold_stage: { success: true, files: 1 }, implement_stage: { success: true, files_implemented: 1 })
    expect(builder).not_to receive(:validate_stage)
    expect(builder).not_to receive(:register_stage)
    allow(verifier).to receive(:verify_project).and_return(success: false, error: :invalid_project)
    result = client.build_extension(proposal_id: proposal_id)
    expect(verifier).to have_received(:verify_project).once.with(path: project)
    expect(result[:pipeline][:errors]).to contain_exactly(include(stage: :test, reason: :invalid_project))
    expect(result[:proposal]).to include(status: :build_failed)
  end
end
