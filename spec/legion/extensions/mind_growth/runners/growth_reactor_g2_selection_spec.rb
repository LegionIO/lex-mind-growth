# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/growth_reactor'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::GrowthReactor, 'G2 selection wiring' do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:job) { { canary: {}, local_verification: { request: {}, repair: { scope: {} } } } }
  let(:g0_proposal) { { reference: { kind: 'repair_generation', generation_id: 'c' * 64 }, store: '/tmp/g0' } }
  let(:g1_proposal) { { reference: { kind: 'repair_generation', generation_id: 'd' * 64 }, store: '/tmp/g1' } }
  let(:policy) { { canary: {}, cases: [{}], repair: { scope: {} }, request: {} } }

  around do |example|
    Dir.mktmpdir('growth-reactor-g2') do |dir|
      @root = dir
      Legion::Settings.with_overlay(extensions: { mind_growth: { local_verification: { successor: policy } } }) { example.run }
    end
  end

  # ROUTING coverage only: winner selection and G2 handoff routing are stubbed;
  # independent production approval and model quality require a live run.
  it 'routes only the winning G1 proposal through independent approval into G2 selection' do
    comparison = instance_double(helpers::SuccessorComparison)
    allow(helpers::SuccessorComparison).to receive(:new).and_return(comparison)
    allow(comparison).to receive(:compare).and_return(success: true, status: 'win', promotable: true,
                                                      decision: { status: 'win' }, scorecard: { status: 'scored' })

    outcome = instance_double(helpers::SuccessorOutcome)
    allow(helpers::SuccessorOutcome).to receive(:new).and_return(outcome)
    allow(outcome).to receive(:record).and_return(success: true, status: 'win', promotable: true)

    verifier = instance_double(helpers::CandidateVerification)
    allow(helpers::CandidateVerification).to receive(:new).and_return(verifier)
    allow(verifier).to receive(:verify_comparison).and_return(
      success: true, qualified: true, approved: true, verification_id: 'e' * 64
    )

    adoption = instance_double(helpers::LocalAdoption)
    allow(helpers::LocalAdoption).to receive(:new).and_return(adoption)
    allow(adoption).to receive(:select).with(verification_id: 'e' * 64).and_return(
      success: true, status: :selected, generation_id: 'f' * 64
    )

    result = described_class.new(root: @root).compare(
      job: job, parent: parent, proposals: { g0: g0_proposal, g1: g1_proposal }, policy: policy
    )

    expect(result).to include(success: true, status: 'win', promotable: true)
    expect(verifier).to have_received(:verify_comparison).with(
      parent: parent, reference: g1_proposal[:reference], store: g1_proposal[:store]
    )
    expect(verifier).not_to have_received(:verify_comparison).with(
      parent: parent, reference: g0_proposal[:reference], store: g0_proposal[:store]
    )
    expect(adoption).to have_received(:select).with(verification_id: 'e' * 64)
  end
end
