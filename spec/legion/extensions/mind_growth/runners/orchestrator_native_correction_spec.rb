# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator, 'native correction dispatch' do
  let(:verifier) { instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification) }
  let(:repairer) { instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateRepair) }
  let(:parent) { { kind: 'evaluation', id: 'a' * 64 } }
  let(:generation_id) { 'b' * 64 }
  let(:baseline) do
    { success: true, status: :baseline_recorded, assessment_status: :failed, evaluation_id: parent[:id],
      replayed: false, qualified: false, approved: false }
  end
  let(:request) { { mode: 'baseline', run_id: 'native-correction' } }
  let(:repair_policy) { { enabled: true } }
  let(:limits) { { max_revisions: 1, output_tokens: 2048 } }
  let(:growth) do
    { enabled: true, autonomous_build: true, canary: nil, canary_limits: limits,
      local_verification: { enabled: true, request: request, repair: repair_policy },
      local_adoption: { enabled: true, worker_id: 'trial-worker', mode: 'verified_scope', scope_sha256: 'c' * 64 } }
  end

  around do |example|
    Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
  end

  before do
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
    allow(verifier).to receive(:verify).with(request: request, canary: nil).and_return(baseline)
    expect(Legion::Extensions::MindGrowth::Helpers::Canary).not_to receive(:new)
    expect(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).not_to receive(:new)
  end

  it 'publishes the first failed baseline without generating even when caller flags ask for a replay' do
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).not_to receive(:new)

    result = described_class.run_growth_cycle(force: true, replayed: true, repair: { enabled: true })

    expect(result).to include(success: true, verification: baseline)
    expect(result[:trace][:steps]).to contain_exactly(baseline.merge(step: :local_verification))
  end

  it 'passes the genuine cached evaluation identity to the actual correction entry point on a later job' do
    baseline[:replayed] = true
    proposal = { success: true, status: :revision_generated, generation_id: generation_id, qualified: false, approved: false }
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).to receive(:new).and_return(repairer)
    expect(repairer).to receive(:advance).with(parent: parent).and_return(proposal)

    result = described_class.run_growth_cycle

    expect(result).to include(success: true, verification: proposal)
    expect(result[:trace][:steps]).to eq([baseline.merge(step: :local_verification), proposal.merge(step: :local_correction)])
    expect(result).not_to have_key(:adoption)
  end

  it 'hands only the saved generation identity to the authoritative child verifier on a later job' do
    baseline[:replayed] = true
    restored = { success: true, status: :revision_ready, generation_id: generation_id,
                 generation: { raw: 'untrusted proposal data' }, qualified: false, approved: false }
    grade = { success: true, status: :revision_evaluated, assessment_status: :passed,
              generation_id: generation_id, qualified: true, approved: false }
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).to receive(:new).and_return(repairer)
    expect(repairer).to receive(:advance).with(parent: parent).and_return(restored)
    expect(verifier).to receive(:verify_repair).with(parent: parent, generation_id: generation_id).and_return(grade)

    result = described_class.run_growth_cycle

    expect(result).to include(success: true, verification: grade)
    expect(result[:trace][:steps].map { |step| step[:step] }).to eq(%i[local_verification local_correction local_verification])
    expect(result[:trace][:steps]).to all(satisfy { |step| !step.key?(:generation) })
    expect(result).not_to have_key(:adoption)
  end

  it 'previews only the authenticated failed parent from frozen settings without grading or selecting' do
    baseline[:replayed] = true
    preview = { success: true, status: :input_prepared, input_sha256: 'd' * 64, qualified: false, approved: false }
    growth[:local_verification][:input_action] = 'preview'
    expect(verifier).to receive(:verify).with(request: request, canary: nil, read_only: true).and_return(baseline)
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).to receive(:new).and_return(repairer)
    expect(repairer).to receive(:advance).with(parent: parent, inspect_only: true).and_return(preview)
    expect(verifier).not_to receive(:verify_repair)

    result = described_class.run_growth_cycle(inspect_only: false, input_action: 'dispatch')

    expect(result).to include(success: true, verification: preview)
    expect(result[:trace][:steps]).to eq([baseline.merge(step: :local_verification), preview.merge(step: :local_correction)])
    expect(result).not_to have_key(:adoption)
  end

  it 'does not create a missing baseline or dispatch correction when preview has no authenticated saved parent' do
    growth[:local_verification][:input_action] = 'preview'
    held = { success: false, status: :held, qualified: false, approved: false, reason: :missing_evaluation_record }
    expect(verifier).to receive(:verify).with(request: request, canary: nil, read_only: true).and_return(held)
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).not_to receive(:new)
    expect(verifier).not_to receive(:verify_repair)

    expect(described_class.run_growth_cycle).to include(success: false, verification: held)
  end

  it 'does not let job arguments change normal dispatch into a preview' do
    baseline[:replayed] = true
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).to receive(:new).and_return(repairer)
    expect(repairer).to receive(:advance).with(parent: parent).and_return(success: true, status: :revision_generated)

    expect(described_class.run_growth_cycle(inspect_only: true, input_action: 'preview')).to include(success: true)
  end

  it 'refuses an unknown startup input action before any repair call' do
    baseline[:replayed] = true
    growth[:local_verification][:input_action] = 'unknown'
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).to receive(:new).and_return(repairer)
    expect(repairer).not_to receive(:advance)

    expect { described_class.run_growth_cycle }.to raise_error(ArgumentError, /input_action/)
  end

  it 'pins selected metadata only within the existing thread-local job execution' do
    reference = { worker_id: 'source-worker', generation_id: 'd' * 64, selection_id: 'e' * 64, manifest_sha256: 'f' * 64 }
    effective = request.merge(selected_baseline: reference)
    metadata = { reference: reference, feature_set: 'mind_growth_context_v1', source_set_sha256: 'c' * 64, source_digests: {}, authorities: {} }
    resolver = instance_double(Legion::Extensions::MindGrowth::Helpers::SelectedGrowthRequest)
    allow(Legion::Extensions::MindGrowth::Helpers::SelectedGrowthRequest).to receive(:new).and_return(resolver)
    allow(resolver).to receive(:resolve).with(request: request).and_return(success: true, request: effective, selected_baseline: metadata)
    expect(verifier).to receive(:verify).with(request: effective, canary: nil) do
      expect(described_class.settings[:local_verification][:request]).to eq(effective)
      expect(Thread.new { described_class.settings[:local_verification][:request] }.value).not_to eq(effective)
      baseline
    end
    result = described_class.run_growth_cycle(selected_baseline: 'untrusted argument')
    expect(result[:trace][:steps].first).to eq(metadata.merge(step: :selected_baseline))
    expect(result).to include(success: true, verification: baseline)
    expect(described_class.settings[:local_verification][:request]).to eq(request)
  end

  it 'does not let force or task arguments replace the startup repair opt-in' do
    baseline[:replayed] = true
    repair_policy[:enabled] = false
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).not_to receive(:new)

    expect(described_class.run_growth_cycle(force: true, repair: { enabled: true })).to include(verification: baseline)
  end

  it 'does not let task arguments replace the admitted revision ceiling' do
    baseline[:replayed] = true
    limits[:max_revisions] = 0
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).not_to receive(:new)

    expect(described_class.run_growth_cycle(force: true, max_revisions: 1)).to include(verification: baseline)
  end

  it 'does not turn a passed or unassessed baseline or a refused review into a correction' do
    baseline[:replayed] = true
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).not_to receive(:new)
    outcomes = [{ status: :baseline_recorded, success: true, assessment_status: :passed },
                { status: :baseline_recorded, success: false, assessment_status: :unassessed },
                { status: :review_held, success: false, assessment_status: :failed }]

    outcomes.each do |outcome|
      baseline.merge!(outcome)
      expect(described_class.run_growth_cycle).to include(verification: baseline)
    end
  end

  it 'rejects an invalid parent identity before invoking correction' do
    baseline[:replayed] = true
    baseline[:evaluation_id] = 'not-a-native-evaluation'
    expect(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).not_to receive(:new)

    expect { described_class.run_growth_cycle }.to raise_error(ArgumentError, /saved evaluation identity/)
  end

  it 'rejects a ready proposal without a saved generation identity' do
    baseline[:replayed] = true
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).to receive(:new).and_return(repairer)
    allow(repairer).to receive(:advance).with(parent: parent).and_return(success: true, status: :revision_ready)

    expect { described_class.run_growth_cycle }.to raise_error(ArgumentError, /saved generation/)
  end

  it 'keeps later failed child grades anchored to the original admitted parent' do
    baseline[:replayed] = true
    ready = { success: true, status: :revision_ready, generation_id: generation_id }
    failed = { success: false, status: :revision_evaluated, evaluation_id: 'f' * 64, generation_id: generation_id,
               qualified: false, approved: false }
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).to receive(:new).and_return(repairer)
    expect(repairer).to receive(:advance).with(parent: parent).twice.and_return(ready)
    expect(verifier).to receive(:verify_repair).with(parent: parent, generation_id: generation_id).twice.and_return(failed)

    2.times { expect(described_class.run_growth_cycle).to include(success: false, verification: failed) }
  end
end
