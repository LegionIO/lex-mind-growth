# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator, 'scheduled local rollback' do
  let(:adopter) { instance_double(Legion::Extensions::MindGrowth::Helpers::LocalAdoption) }
  let(:expected_id) { 'e' * 64 }
  let(:rollback) { { enabled: true, expected_generation_id: expected_id } }
  let(:adoption) { { enabled: true, worker_id: 'trial-worker', verification_id: 'd' * 64, rollback: rollback } }
  let(:growth) { { enabled: true, autonomous_build: true, canary: { source: 'operator' }, local_adoption: adoption } }

  around do |example|
    Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
  end

  before do
    expect(Legion::Extensions::MindGrowth::Helpers::Canary).not_to receive(:new)
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).not_to receive(:new)
    expect(Legion::Extensions::MindGrowth::Runners::Proposer).not_to receive(:propose_concept)
  end

  it 'runs the exact startup request before verification and ignores task overrides' do
    outcome = { success: true, status: :rolled_back, rolled_back_from: expected_id, generation_id: nil }
    expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:new).and_return(adopter)
    expect(adopter).to receive(:rollback).with(expected_generation_id: expected_id).and_return(outcome)
    expect(adopter).not_to receive(:select)

    result = described_class.run_growth_cycle(expected_generation_id: 'f' * 64, force: true)

    expect(result).to include(success: true, rollback: outcome)
    expect(result[:trace][:steps]).to contain_exactly(outcome.merge(step: :local_rollback, requested_generation_id: expected_id))
    expect(result).not_to have_key(:verification)
  end

  it 'honors rollback before continuing an enrolled successor even when the scope is job-local' do
    outcome = { success: true, status: :rolled_back, rolled_back_from: expected_id }
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:new).and_return(adopter)
    allow(adopter).to receive(:rollback).with(expected_generation_id: expected_id).and_return(outcome)
    verification = { enrollment: { job: { canary: growth[:canary] } }, successor: {} }
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary: nil, local_verification: verification } }) do
      expect(described_class.run_growth_cycle).to include(success: true, rollback: outcome)
    end
  end

  it 'preserves a helper refusal instead of reporting a successful rollback' do
    outcome = { success: false, status: :held, reason: :adoption_rejected }
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:new).and_return(adopter)
    allow(adopter).to receive(:rollback).with(expected_generation_id: expected_id).and_return(outcome)

    expect(described_class.run_growth_cycle).to include(success: false, rollback: outcome)
  end

  it 'does not invoke rollback after the growth opt-in is revoked' do
    growth[:autonomous_build] = false
    expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).not_to receive(:new)

    expect(described_class.run_growth_cycle(force: true)).to include(success: false, error: :autonomous_build_disabled)
  end

  it 'keeps the default-enabled capability inert until an expected generation is explicit' do
    rollback[:expected_generation_id] = nil
    expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).not_to receive(:new)
    expect(described_class).to receive(:run_local_growth_request).and_return(success: true, status: :no_rollback_request)

    expect(described_class.run_growth_cycle).to include(success: true, status: :no_rollback_request)
  end

  it 'requires a scope instead of falling through into inventory generation' do
    growth[:canary] = nil
    expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).not_to receive(:new)

    expect(described_class.run_growth_cycle).to include(success: false, error: :rollback_scope_required)
  end

  it 'requires local adoption to be enabled' do
    adoption[:enabled] = false
    expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).not_to receive(:new)

    expect(described_class.run_growth_cycle).to include(success: false, error: :local_adoption_disabled)
  end

  it 'does not invoke rollback during shutdown' do
    expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).not_to receive(:new)

    Legion::Settings.with_overlay(client: { shutting_down: true }) do
      expect(described_class.run_growth_cycle).to include(success: false, error: :shutting_down)
    end
  end
end
