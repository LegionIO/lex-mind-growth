# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/codegen/helpers/sibling_validation'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/helpers/retained_repair_use'
require 'legion/extensions/mind_growth/helpers/sibling_repair_evidence'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:feature) { helpers::ApprovedSourceSet.features(feature_set: 'codegen_sibling_v1').fetch('feedback') }
  let(:source_path) { Legion::Extensions::Codegen::Helpers::SiblingValidation.instance_method(:defined_method_names).source_location.first }
  let(:source_sha256) { Digest::SHA256.file(source_path).hexdigest }
  let(:reference) { { generation_id: 'a' * 64, selection_id: 'b' * 64, manifest_sha256: 'c' * 64, worker_id: 'retained-sibling' } }
  let(:loaded) do
    { pid: Process.pid, feature_set: 'codegen_sibling_v1', reference: reference, generation_id: reference[:generation_id],
      loaded_sources: { feature[:path] => feature.slice(:owner, :method).merge(path: source_path, sha256: source_sha256) } }
  end
  let(:retained) do
    { feature: feature, snapshot: { reference: reference }, activation: { candidate_sha256: source_sha256 } }
  end
  let(:facts) do
    { code:     'Pool.lease_limit + Pool.flush',
      siblings: [{ path: 'lib/pool.rb', source: "module Pool\n  attr_reader :lease_limit\n  def flush = true\nend\n" }] }
  end
  let(:reply) do
    edits = [{ path: 'lib/client.rb', before: 'Pool.retire', after: 'Pool.flush' }]
    { raw: Legion::JSON.dump({ edits: edits }), data: { edits: edits },
      metadata: { request_id: 'retained-use-fixture', routing: { provider: 'fixture' }, tokens: { output: 8 }, stop: { reason: 'end_turn' } } }
  end

  around do |example|
    Dir.mktmpdir('retained-sibling-use-') do |directory|
      @root = File.realpath(directory)
      @next_root = File.join(@root, 'next')
      Dir.mkdir(@next_root)
      example.run
    end
  end

  before do
    # Upstream selection and independent retention are fixtures. The method
    # invocation, public consumer, outgoing projection and observation are real.
    allow(helpers::LocalAdoption).to receive(:loaded).and_return(loaded)
    allow(described_class).to receive(:inherited_root).and_return(@root)
    allow(described_class).to receive(:authenticate).with(root: @root).and_return(retained)
  end

  def native_packet
    projection = Legion::Extensions::MindGrowth::Helpers::SiblingRepairEvidence.project(**facts)
    { success: true, input: Legion::JSON.dump({ evidence: projection.merge(sibling_client: facts[:code]) }), mechanism: {} }
  end

  def proposal_for(packet:)
    { native_metadata: reply[:metadata], raw: reply[:raw], edits: reply[:data][:edits],
      binding: { input_mechanism: packet[:mechanism], input_sha256: Digest::SHA256.hexdigest(packet[:input]) } }
  end

  it 'binds the real Array-returning method and its consumed projection to the next proposal' do
    observation = described_class.new
    invocation = helpers::SiblingRepairInvocation.new
    packet = observation.capture_input(invocation: invocation) do
      invocation.capture(facts: facts) { native_packet }
    end
    delivered = Legion::JSON.load(packet.fetch(:input))
    expect(delivered.dig(:evidence, :missing_methods)).to eq(['lease_limit'])
    observation.observe_reply(reply: reply)
    evidence = observation.evidence(proposal: proposal_for(packet: packet), next_root: @next_root)

    expect(evidence).to include(pid: Process.pid, retained: retained)
    expect(evidence[:invocation]).to include(owner: feature[:owner], method: feature[:method], sha256: source_sha256,
                                             output_sha256: Digest::SHA256.hexdigest(Legion::JSON.dump(['flush'])))
    expect(evidence[:invocation][:output_sha256]).not_to eq(Digest::SHA256.hexdigest(packet[:input]))
  end

  it 'refuses a serialized observation even when a real method ran in the current window' do
    observation = described_class.new
    invocation = helpers::SiblingRepairInvocation.new
    packet = observation.capture_input(invocation: invocation) do
      live = invocation.capture(facts: facts) { native_packet }
      Legion::JSON.load(Legion::JSON.dump(live))
    end
    observation.observe_reply(reply: reply)

    expect(observation.evidence(proposal: proposal_for(packet: packet), next_root: @next_root)).to be_nil
  end

  it 'refuses an earlier live packet when this repair did not invoke the retained method' do
    invocation = helpers::SiblingRepairInvocation.new
    earlier = invocation.capture(facts: facts) { native_packet }
    observation = described_class.new
    packet = observation.capture_input(invocation: invocation) { earlier }
    observation.observe_reply(reply: reply)

    expect(observation.evidence(proposal: proposal_for(packet: packet), next_root: @next_root)).to be_nil
  end

  it 'refuses a changed outgoing request after observing the real producer' do
    observation = described_class.new
    invocation = helpers::SiblingRepairInvocation.new
    packet = observation.capture_input(invocation: invocation) do
      invocation.capture(facts: facts) { native_packet }
    end
    observation.observe_reply(reply: reply)
    discarded = proposal_for(packet: packet)
    discarded[:binding][:input_sha256] = Digest::SHA256.hexdigest('different request')

    expect(observation.evidence(proposal: discarded, next_root: @next_root)).to be_nil
  end

  it 'does not reuse evidence after a failed recapture' do
    invocation = helpers::SiblingRepairInvocation.new
    prior = invocation.capture(facts: facts) { native_packet }
    invocation.capture(facts: {}) { raise 'invalid facts must not invoke the producer' }

    expect(invocation.evidence(packet: prior, feature: feature)).to be_nil
  end
end
