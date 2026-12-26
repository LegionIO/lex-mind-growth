# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'legion/extensions/mind_growth/helpers/operator_build_command'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::OperatorBuildCommand do
  let(:helper) { described_class.new }
  let(:proposer) { Legion::Extensions::MindGrowth::Runners::Proposer }
  let(:governance) { Legion::Extensions::MindGrowth::Runners::Governance }
  let(:declaration) do
    { name: 'lex-owner-comms', category: 'communication', description: 'An inert owner utility.', helpers: [],
      runner_methods: [{ name: 'call', params: [] }] }
  end
  let(:request) do
    sign({ request_id: 'scaffold-one', intent: 'scaffold_operator_project', declaration: declaration,
           implementation: nil, scaffold_ref: nil, review: { decision: 'approved', scope_sha256: '' } })
  end

  def canonical(value)
    case value
    when Hash then value.sort_by { |key, _| key.to_s }.to_h.transform_values { |item| canonical(item) }
    when Array then value.map { |item| canonical(item) }
    else value
    end
  end

  def sign(value)
    scope = value.slice(:intent, :declaration, :implementation, :scaffold_ref)
    value[:review][:scope_sha256] = Digest::SHA256.hexdigest(Legion::JSON.dump(canonical(scope)))
    value
  end

  def build_request(scaffold, changes: {})
    files = scaffold[:files_sha256].merge(changes)
    implementation = { mode: 'operator_supplied', files_sha256: files,
                       project_sha256: Digest::SHA256.hexdigest(Legion::JSON.dump(canonical(files))) }
    sign({ request_id: 'build-one', intent: 'build_operator_supplied', declaration: declaration, implementation: implementation,
           scaffold_ref: { request_id: scaffold[:request_id], record_sha256: scaffold[:record_sha256] },
           review: { decision: 'approved', scope_sha256: '' } })
  end

  def with_request(value, &)
    Legion::Settings.with_overlay(extensions: { mind_growth: { approved_build: { request: value } } }, &)
  end

  before do
    @store = Legion::Extensions::MindGrowth::Helpers::ProposalStore.new(rehydrate: false)
    allow(proposer).to receive(:proposal_store) { @store }
    allow(proposer).to receive(:check_redundancy).and_return(redundant: false)
    allow(governance).to receive(:tally_votes).and_return(success: true, verdict: :pending)
    stub_const('Legion::Context', Module.new)
    allow(Legion::Context).to receive(:current_task_context) { @operation_context }
    stub_const('Legion::Runner', Class.new)
    stub_const('Legion::Extensions::Codegen::Runners::Generate', Class.new)
    allow(Legion::Runner).to receive(:run) do |**args|
      project = File.join(args[:args][:base_path], "lex-#{args[:args][:name]}")
      files = { 'Gemfile' => "source 'https://rubygems.org'\n", 'lib/legion/extensions/owner_comms.rb' => "module OwnerComms; end\n",
                'lib/legion/extensions/owner_comms/runners/main.rb' => "module Main; end\n", 'spec/original_spec.rb' => "# existing check\n" }
      files.each do |path, body|
        FileUtils.mkdir_p(File.dirname(File.join(project, path)))
        File.write(File.join(project, path), body)
      end
      { success: true, result: { success: true, path: project, files_created: files.size } }
    end
  end

  it 'creates and manually reviews a real proposal then calls normal Codegen Runner once' do
    result = helper.run
    proposal = proposer.get_proposal_object(result[:proposal_id])
    expect(result).to include(success: true, status: 'task.completed', intent: 'scaffold_operator_project')
    expect(proposal).to have_attributes(status: :approved, manual_decision: :approved)
    expect(result[:files_sha256].size).to eq(4)
    expect(result[:record_sha256]).to match(/\A[0-9a-f]{64}\z/)
    expect(helper.run).to include(status: 'task.skipped', replayed: true, proposal_id: result[:proposal_id])
    expect(Legion::Runner).to have_received(:run).with(include(function: :scaffold_extension, generate_task: false)).once
    expect(@store.all.size).to eq(1)
  end

  it 'keeps governance pending with the same UUID until real API ballots satisfy quorum' do
    declaration[:category] = 'cognition'
    sign(request)
    allow(governance).to receive(:tally_votes).and_call_original
    allow(proposer).to receive(:propose_concept).and_call_original
    first = helper.run
    expect(first).to include(success: false, status: 'task.delayed', error: :governance_required)
    expect(proposer.get_proposal_object(first[:proposal_id]).manual_decision).to be_nil
    expect(Legion::Runner).not_to have_received(:run)
    @store = Legion::Extensions::MindGrowth::Helpers::ProposalStore.new(rehydrate: false)
    expect(helper.run).to include(status: 'task.delayed', proposal_id: first[:proposal_id])
    %w[test_reviewer_one test_reviewer_two test_reviewer_three].each do |voter|
      governance.vote_on_proposal(proposal_id: first[:proposal_id], vote: :approve, agent_id: voter)
    end
    expect(helper.run).to include(success: true, proposal_id: first[:proposal_id])
    expect(proposer).to have_received(:propose_concept).once
  end

  it 'rehydrates the scaffold UUID for strict supplied build without reproposing or claiming another Codegen call' do
    scaffold = helper.run
    @store = Legion::Extensions::MindGrowth::Helpers::ProposalStore.new(rehydrate: false)
    allow(Legion::Extensions::MindGrowth::Runners::Orchestrator).to receive(:build_approved_proposal).and_return(success: true)
    with_request(build_request(scaffold)) do
      result = helper.run
      expect(result).to include(success: true, proposal_id: scaffold[:proposal_id])
    end
    expect(@store.all.map(&:id)).to eq([scaffold[:proposal_id]])
    expect(Legion::Runner).to have_received(:run).once
    expect(Legion::Extensions::MindGrowth::Runners::Orchestrator).to have_received(:build_approved_proposal)
      .with(proposal_id: scaffold[:proposal_id], implementation: include(proposal_id: scaffold[:proposal_id]))
  end

  it 'rejects replacement of scaffold Gemfile, original specs or entrypoint before review/build' do
    scaffold = helper.run
    expect(Legion::Extensions::MindGrowth::Runners::Orchestrator).not_to receive(:build_approved_proposal)
    %w[Gemfile spec/original_spec.rb lib/legion/extensions/owner_comms.rb].each do |path|
      value = build_request(scaffold, changes: { path => '0' * 64 })
      value[:request_id] = "changed-#{Digest::SHA256.hexdigest(path)}"
      with_request(value) { expect(helper.run).to include(error: :implementation_outside_scaffold) }
    end
  end

  it 'keeps a cold build-intent pending snapshot and rechecks the same UUID' do
    scaffold = helper.run
    value = build_request(scaffold)
    allow(Legion::Extensions::MindGrowth::Runners::RiskAssessor).to receive(:assess_risk).and_return(success: true, recommendation: :governance)
    allow(governance).to receive(:tally_votes).and_call_original
    allow(Legion::Extensions::MindGrowth::Runners::Orchestrator).to receive(:build_approved_proposal).and_return(success: true)
    with_request(value) do
      expect(helper.run).to include(status: 'task.delayed', proposal_id: scaffold[:proposal_id])
      key = Digest::SHA256.hexdigest(value[:request_id])
      expect(File).to exist(File.join(@root, 'operator-builds', "#{key}-proposal.json"))
      @store = Legion::Extensions::MindGrowth::Helpers::ProposalStore.new(rehydrate: false)
      expect(helper.run).to include(status: 'task.delayed', proposal_id: scaffold[:proposal_id])
      %w[test_cold_one test_cold_two test_cold_three].each do |voter|
        governance.vote_on_proposal(proposal_id: scaffold[:proposal_id], vote: :approve, agent_id: voter)
      end
      expect(helper.run).to include(success: true, proposal_id: scaffold[:proposal_id])
    end
    expect(Legion::Runner).to have_received(:run).once
  end

  it 'rejects review drift, blocked or human-only risk without approving or scaffolding' do
    request[:review][:scope_sha256] = '0' * 64
    expect(helper.run).to include(error: :operator_review_scope_mismatch)
    sign(request)
    allow(Legion::Extensions::MindGrowth::Runners::RiskAssessor).to receive(:assess_risk).and_return(success: true, recommendation: :blocked)
    expect(helper.run).to include(error: :blocked)
    expect(@store.all.first.manual_decision).to be_nil
    request[:request_id] = 'human-only'
    allow(Legion::Extensions::MindGrowth::Runners::RiskAssessor).to receive(:assess_risk).and_return(success: true, recommendation: :human_required)
    expect(helper.run).to include(error: :human_required)
    declaration[:description] = 'Changed owner input.'
    sign(request)
    expect(helper.run).to include(error: :operator_request_drift)
    expect(Legion::Runner).not_to have_received(:run)
  end

  it 'records an explicit owner rejection without fabricating a pending approval or doing work' do
    declaration[:category] = 'cognition'
    request[:review][:decision] = 'rejected'
    sign(request)
    result = helper.run
    expect(result).to include(success: false, error: :operator_build_not_approved)
    expect(proposer.get_proposal_object(result[:proposal_id]).manual_decision).to eq(:rejected)
    expect(Legion::Runner).not_to have_received(:run)
  end

  it 'holds a nonempty destination instead of claiming existing files were generated' do
    project = File.join(@root, declaration[:name])
    FileUtils.mkdir_p(project)
    File.write(File.join(project, 'existing.rb'), '# owner file')
    expect(helper.run).to include(error: :scaffold_destination_not_empty)
    expect(File.read(File.join(project, 'existing.rb'))).to eq('# owner file')
    expect(Legion::Runner).not_to have_received(:run)
  end

  it 'binds existing operation identity without accepting identity from arguments or another caller' do
    @operation_context = { principal_id: 'owner-a', principal_type: :human, worker_id: 'worker-one', task_id: 'first-task' }
    first = helper.run(principal_id: 'unrelated-payload')
    expect(first[:operation_binding]).to include(identity_state: 'current_context',
                                                 identity:       { principal_id: 'owner-a', principal_type: 'human', worker_id: 'worker-one' })
    @operation_context = { principal_id: 'owner-b', principal_type: :human, worker_id: 'worker-one' }
    expect(helper.run).to include(error: :operator_identity_mismatch)
    @operation_context = nil
    expect(helper.run).to include(error: :operator_identity_mismatch)
    @operation_context = { principal_id: 'owner-a', principal_type: :human, worker_id: 'worker-one', task_id: 'cold-task' }
    expect(helper.run).to include(status: 'task.skipped', proposal_id: first[:proposal_id])
    expect(Legion::Runner).to have_received(:run).once
  end

  it 'refuses another operation identity while the real proposal is governance-pending' do
    declaration[:category] = 'cognition'
    sign(request)
    @operation_context = { principal_id: 'owner-a', principal_type: :human }
    first = helper.run
    expect(first).to include(status: 'task.delayed')
    @operation_context = { principal_id: 'owner-b', principal_type: :human }
    expect(helper.run).to include(error: :operator_identity_mismatch)
    expect(@store.all.map(&:id)).to eq([first[:proposal_id]])
    expect(proposer.get_proposal_object(first[:proposal_id]).manual_decision).to be_nil
    expect(Legion::Runner).not_to have_received(:run)
  end

  it 'does not let an identified operation inherit an unbound approval or scaffold reference' do
    scaffold = helper.run
    expect(scaffold[:operation_binding]).to include(identity_state: 'unbound', identity: nil)
    @operation_context = { principal_id: 'owner-a', principal_type: :human }
    expect(helper.run).to include(error: :operator_identity_mismatch)
    expect(Legion::Extensions::MindGrowth::Runners::Orchestrator).not_to receive(:build_approved_proposal)
    with_request(build_request(scaffold)) { expect(helper.run).to include(error: :invalid_scaffold_reference) }
    expect(Legion::Runner).to have_received(:run).once
  end

  around do |example|
    Dir.mktmpdir('operator-build', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      growth = { enabled: true, autonomous_build: true, base_path: @root, canary: nil,
                 local_verification: { enabled: false }, approved_build: { enabled: true, request: request } }
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end
  end
end
