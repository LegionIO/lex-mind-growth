# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'legion/extensions/mind_growth/helpers/successor_outcome'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateVerification, 'comparison repair verification' do
  let(:path) { Legion::Extensions::MindGrowth::Helpers::LocalAdoption::FEEDBACK_TARGET }
  let(:workspace) { Legion::Extensions::MindGrowth::Helpers::BuildWorkspace }
  let(:outcome) { Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome }
  let(:parent) { { kind: 'evaluation', id: sha('parent'), record_sha256: sha('parent-record') } }
  let(:candidate) { "module ComparisonFeedback\n  def self.feedback_input(context:)\n    context\n  end\nend\n" }
  let(:reference) do
    { kind: 'repair_generation', parent: parent, generation_id: sha('generation'), arm_id: 'arm-subject',
      admission_sha256: sha('admission'), artifact_sha256: sha('artifact') }
  end
  let(:winner) do
    { success: true, status: :win, promotable: true, plan_id: sha('plan'), scorecard_id: sha('scorecard'),
      decision_id: sha('decision'), qualification_id: sha('review'), candidate_sha256: sha(candidate), reference: reference }
  end
  let(:proof) do
    parent.merge(classification: 'independent_baseline', request: { mode: 'baseline', source_layout: 'canonical', path: path,
                                                                     selected_baseline: { worker_id: 'worker', generation_id: sha('selected'),
                                                                                          selection_id: sha('selection'), manifest_sha256: sha('manifest') } },
                 scope: {}, sources: { path => 'baseline' })
  end

  around do |example|
    Dir.mktmpdir('comparison-repair-verification', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      @arm = File.join(@root, 'comparison-arms', reference[:arm_id])
      FileUtils.mkdir_p(@arm, mode: 0o700)
      Legion::Settings.with_overlay(extensions: { mind_growth: { base_path: @root } }) { example.run }
    end
  end

  before do
    @marker = { binding: { parent: parent.slice(:kind, :id) }, call_id: 'a' * 24, started_at: Time.now.utc.iso8601 }
    @marker_bytes = Legion::JSON.dump(@marker)
    @proposal = { classification: 'model_generated_repair', status: 'proposed', qualified: false, approved: false,
                  generation_id: reference[:generation_id], admission_sha256: sha(@marker_bytes),
                  binding: { parent: parent.slice(:kind, :id), request: proof[:request],
                             comparison_execution: { arm_id: reference[:arm_id], parent: parent } },
                  candidate_sources: { path => candidate } }
    artifact = Legion::JSON.dump(@proposal)
    @persisted_proposal = Legion::JSON.load(artifact)
    reference[:artifact_sha256] = sha(artifact)
    reference[:admission_sha256] = sha(@marker_bytes)
    winner[:reference] = reference
    File.write(File.join(@arm, "repair-#{parent[:id]}.json"), artifact, mode: 'wb')
    File.write(File.join(@arm, "repair-attempt-#{parent[:id]}.json"), @marker_bytes, mode: 'wb')
    allow(Legion::Extensions::MindGrowth::Helpers::BuildWorkspace).to receive(:new).and_return(
      instance_double('workspace', resolve: { success: true, path: @root })
    )
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome).to receive(:new).and_return(
      instance_double('outcome', winner: winner)
    )
    allow_any_instance_of(described_class).to receive(:execution_evidence).and_return(proof)
    allow(subject).to receive(:prepare_repair_verification).and_return(success: true)
    allow(subject).to receive(:verify_restored_repair) do |restored:|
      @restored_call = restored
      { success: true, status: :verified, approved: true, qualified: true }
    end
  end

  subject(:verifier) { described_class.new }

  def sha(value) = Digest::SHA256.hexdigest(value)

  it 'restores an admitted arm for independent verification before scoring' do
    result = verifier.qualify_comparison(parent: parent, reference: reference, store: @arm, candidate_sha256: sha(candidate))

    expect(result).to include(success: true, status: :verified, approved: true)
    expect(@restored_call).to eq(
      generation: @persisted_proposal, artifact: "repair-#{parent[:id]}.json", artifact_sha256: reference[:artifact_sha256]
    )
  end

  it 'consumes the winning review after scoring without asking for a second review' do
    comparison = { reference: reference, candidate_sha256: sha(candidate), store: @arm }
    receipt = { verification_id: winner[:qualification_id], binding: { comparison: comparison }, approved: true, qualified: true }
    allow(verifier).to receive(:verified).with(verification_id: winner[:qualification_id]).and_return(receipt)
    result = verifier.verify_comparison(parent: parent, reference: reference, store: @arm)

    expect(result).to include(success: true, status: :verified, verification_id: winner[:qualification_id])
    expect(verifier).not_to have_received(:verify_restored_repair)
  end

  it 'holds a winner whose prior approval cannot be authenticated instead of renewing the budget' do
    result = verifier.verify_comparison(parent: parent, reference: reference, store: @arm)

    expect(result).to include(success: false, approved: false, reason: :missing_comparison_approval)
    expect(verifier).not_to have_received(:verify_restored_repair)
  end

  it 'rejects a losing or unpromotable comparison before opening an arm proposal' do
    allow(Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome).to receive(:new).and_return(
      instance_double(outcome, winner: winner.merge(status: :loss, promotable: false, success: false))
    )

    result = verifier.verify_comparison(parent: parent, reference: reference, store: @arm)

    expect(result).to include(success: false, status: :held, reason: :invalid_comparison_winner)
    expect(verifier).not_to have_received(:verify_restored_repair)
  end

  it 'rejects a replay through another arm store or substituted candidate' do
    wrong_store = File.join(@root, 'comparison-arms', 'arm-other')
    FileUtils.mkdir_p(wrong_store, mode: 0o700)
    result = verifier.verify_comparison(parent: parent, reference: reference, store: wrong_store)
    expect(result).to include(success: false, reason: :invalid_comparison_store)

    altered = reference.merge(artifact_sha256: sha('other-artifact'))
    result = verifier.verify_comparison(parent: parent, reference: altered, store: @arm)
    expect(result).to include(success: false, reason: :invalid_comparison_winner)
  end

  it 'rejects an assisted proposal even when its winner reference is rehashed' do
    altered = @proposal.merge(classification: 'assisted_mechanics_only')
    bytes = Legion::JSON.dump(altered)
    File.binwrite(File.join(@arm, "repair-#{parent[:id]}.json"), bytes)
    reference[:artifact_sha256] = sha(bytes)
    winner[:reference] = reference

    result = verifier.verify_comparison(parent: parent, reference: reference, store: @arm)

    expect(result).to include(success: false, status: :held, reason: :invalid_repair_custody)
    expect(verifier).not_to have_received(:verify_restored_repair)
  end
end
