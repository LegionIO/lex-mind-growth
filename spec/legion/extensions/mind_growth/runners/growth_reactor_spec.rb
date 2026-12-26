# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/growth_reactor'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::GrowthReactor do
  let(:root) { Dir.mktmpdir('growth-reactor') }
  let(:generation_id) { 'a' * 64 }
  let(:selection) do
    { status: :active, generation_id: generation_id, selection_id: 'b' * 64,
      verification_id: 'c' * 64, reference: { generation_id: generation_id } }
  end
  let(:trial) { { role: :g1, canary: {}, request: {}, repair: { enabled: true, scope: {} } } }

  around do |example|
    Dir.mktmpdir('growth-reactor-spec') do |directory|
      @root = directory
      Legion::Settings.with_overlay(
        extensions: { mind_growth: { local_verification: { successor: trial } } }
      ) { example.run }
    end
  end

  before do
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:loaded).and_return(
      loaded: true, pid: Process.pid, generation_id: generation_id
    )
  end

  it 'rejects a baseline selection terminally instead of starting successor work' do
    result = described_class.new(root: @root).advance(selection: selection.merge(status: :baseline, generation_id: nil))

    expect(result).to include(success: false, status: :terminal_rejection, reason: :baseline_generation_required)
  end

  it 'keeps a pending restart schedulable without loading in-process' do
    pending = selection.merge(status: :restart_required)
    result = described_class.new(root: @root).advance(selection: pending)

    expect(result).to include(success: true, status: :restart_required, selection: pending)
  end

  it 'uses the successor settings job and advances one proposer per tick' do
    job = { canary: {}, local_verification: { request: {}, repair: { enabled: true, scope: {} },
                                               enabled: true, input_action: 'dispatch' } }
    loaded = { loaded: true, pid: Process.pid, generation_id: generation_id }
    resolver = instance_double(Legion::Extensions::MindGrowth::Helpers::SelectedGrowthRequest)
    verifier = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification)
    comparison = instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorComparison)
    worker = instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorWorker)
    outcome = instance_double(Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome)
    parent = { kind: 'evaluation', id: 'd' * 64, record_sha256: 'e' * 64 }

    allow(Legion::Extensions::MindGrowth::Helpers::SelectedGrowthRequest).to receive(:new).and_return(resolver)
    allow(resolver).to receive(:successor).with(policy: trial, loaded: loaded).and_return(success: true, job: job)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    allow(verifier).to receive_messages(verify: { success: true, evaluation_id: parent[:id] }, execution_evidence: parent.merge(request: {}))
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorComparison).to receive(:new).and_return(comparison)
    allow(comparison).to receive(:arm) { |role:| { enrollment: { role: role }, store: File.join(@root, role.to_s) } }
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorWorker).to receive(:new).and_return(worker)
    allow(worker).to receive(:advance) do |role:, **|
      { success: true, status: :revision_ready, role: role, reference: { role: role }, store: File.join(@root, role.to_s) }
    end
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome).to receive(:new).and_return(outcome)
    allow(outcome).to receive(:record_activation).and_return(success: true, status: :recorded)

    reactor = described_class.new(root: @root)
    first = reactor.advance(selection: selection)
    second = reactor.advance(selection: selection)
    third = reactor.advance(selection: selection)

    expect(first).to include(success: true, status: :revision_ready, role: :g0)
    expect(second).to include(success: true, status: :revision_ready, role: :g1)
    expect(third).to include(success: true, status: :proposals_ready, parent: parent)
    expect(third[:proposals].keys).to contain_exactly(:g0, :g1)
    expect(worker).to have_received(:advance).twice
  end
end
