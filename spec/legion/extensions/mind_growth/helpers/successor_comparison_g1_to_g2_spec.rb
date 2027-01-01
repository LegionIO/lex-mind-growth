# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/successor_comparison'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorComparison, 'G1 to G2 wiring' do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:selected) { { worker_id: 'selected', generation_id: 'c' * 64, selection_id: 'd' * 64, manifest_sha256: 'e' * 64 } }
  let(:request) { { mode: 'baseline', path: 'target.rb', run_id: 'template', source_root: '/selected' } }
  let(:source) { "module Example\n  def transform(input)\n    item = input.strip\n    item.size\n  end\nend\n" }
  let(:scope) do
    { path: 'target.rb', source_sha256: sha(source), task: 'Preserve input',
      statements: [{ method: 'transform', line: 4, sha256: sha('item.size') }],
      local_context: { span: { first_line: 2, last_line: 5 }, structural_symbol_keys: true } }
  end
  let(:controls) do
    %w[first second third].map do |id|
      { case_id: id, source_file: { path: File.join(@root, id), sha256: Digest::SHA256.hexdigest(id) } }
    end
  end
  let(:policy) { { request: request, repair: { provider: 'local', instance: 'local-one', model: 'unit' }, cases: controls } }
  let(:driver) { described_class.new(root: @root, policy: policy, parent: parent) }
  let(:inputs) do
    { g0: { statement: 'item.size', retained_checks: %w[one two] },
      g1: { statement: 'item.size', retained_checks: %w[one two], context: ['item = input.strip'] } }
  end
  let(:pair) do
    %i[g0 g1].to_h do |role|
      arm = driver.arm(role: role).fetch(:enrollment).fetch(:arm_id)
      reference = { kind: 'repair_generation', arm_id: arm, parent: parent, generation_id: sha(arm),
                    admission_sha256: sha("admit-#{arm}"), artifact_sha256: sha("propose-#{arm}") }
      [role, { reference: reference, request_id: "request-#{arm}", candidate_sha256: sha("source-#{role}"),
               input_sha256: sha(Legion::JSON.dump(inputs[role])) }]
    end
  end

  around do |example|
    Dir.mktmpdir('successor-comparison-g1-g2') do |dir|
      @root = File.realpath(dir)
      Legion::Settings.with_overlay(extensions: { mind_growth: { base_path: @root } }) { example.run }
    end
  end

  def sha(text) = Digest::SHA256.hexdigest(text)

  def proof
    @proof ||= parent.merge(request: request.merge(run_id: 'derived', selected_baseline: selected),
                            repair: policy[:repair].merge(scope: scope), sources: { 'target.rb' => source },
                            limits: { input_bytes: 4096, output_tokens: 8192 })
  end

  def admission(role:, proposal:)
    input = proposal[:input_sha256]
    mechanism = {}
    mechanism[:location_input] = { input_sha256: sha('state'), output_sha256: input, sha256: sha(role.to_s) }
    mechanism[:request_input] = { output_sha256: input, sha256: sha('builder') }
    mechanism[:feedback_input] = { sha256: sha('feedback'), direct_grade: parent[:id], feedback_digest: parent[:id],
                                   feedback_sha256: sha('checks'), external_feedback_sha256: sha('checks') }
    mechanism[:permitted_local_context] = { facts_sha256: sha(Legion::JSON.dump(facts)) }
    { comparison_input: Legion::JSON.dump(inputs[role]), input_sha256: input, input_mechanism: mechanism,
      parent: parent, instructions_sha256: sha('instructions'),
      comparison_execution: { producer_pid: role == :g1 ? 2 : 1, loaded: { reference: role == :g1 ? selected : nil } } }
  end

  def unit_native_metadata_for(role:)
    { request_id: pair.fetch(role).fetch(:request_id),
      routing: policy[:repair].merge(model_revision: 'unscored-control-1'),
      output_limit: { requested_max_tokens: 8192, effective_max_tokens: 8192 },
      tokens: { output: 32 }, stop: { reason: 'end_turn' } }
  end

  def facts
    point = helpers::CandidateRepairScope.new.descriptors(sources: { 'target.rb' => source }, scope: scope).first
    helpers::PermittedLocalContext.new.build(source: source, path: 'target.rb', source_sha256: sha(source),
                                             method_name: point[:method], statement: point[:statement],
                                             input_byte_limit: 4096, **scope[:local_context])
  end

  before do
    allow(helpers::CheckComparisonAttempt).to receive(:new).and_wrap_original do |original, *args, **kwargs|
      attempt = original.call(*args, **kwargs)
      allow(attempt).to receive(:authenticated_parent).with(reference: parent).and_return(proof)
      allow(attempt).to receive(:proposer_baseline).with(parent: proof).and_return(reference: nil)
      attempt
    end
    baseline = instance_double(helpers::ComparisonBaseline)
    allow(helpers::ComparisonBaseline).to receive(:new).with(root: @root, parent: parent).and_return(baseline)
    allow(baseline).to receive(:prepare) do |control:|
      digest = control[:source_file][:sha256]
      { success: true, reference: { kind: 'comparison_baseline', case_id: control[:case_id], id: digest, parent: parent },
        raw_source_sha256: digest, common_pins: helpers::CheckComparisonAttempt.new.common_pins(parent: proof),
        reset_sha256: helpers::CheckComparisonAttempt.new.reset_sha256(parent: proof), prior_positive_check_ids: ['retained'] }
    end
    reader = instance_double(helpers::CheckComparisonExecutionReader)
    allow(reader).to receive(:call)
    allow(helpers::CheckComparisonExecutionReader).to receive(:new).and_return(reader)
    allow(reader).to receive(:proposal) do |reference:, **, &block|
      role, proposal = pair.find { |_, row| row[:reference] == reference }
      block&.call(admission(role: role, proposal: proposal), unit_native_metadata_for(role: role))
      { proof: proposal.slice(:request_id, :input_sha256).merge(implementation_sha256: proposal[:candidate_sha256]) }
    end

    transfer = instance_double(helpers::CheckComparisonTransfer)
    allow(helpers::CheckComparisonTransfer).to receive(:new).and_return(transfer)
    allow(transfer).to receive(:freeze).and_return(status: 'sealed', plan_id: sha('plan'), record_sha256: sha('plan-record'))

    @slot_calls = []
    repair = instance_double(helpers::TransferRepair)
    allow(helpers::TransferRepair).to receive(:new).and_return(repair)
    allow(repair).to receive(:advance) do |arm_id:, case_id:, **|
      @slot_calls << [arm_id, case_id]
      { success: true, reference: { kind: 'transfer_repair', arm_id: arm_id, case_id: case_id,
                                    parent: parent, artifact_sha256: sha("#{arm_id}-#{case_id}") } }
    end
    allow(repair).to receive(:read) do |reference:|
      { proof: { request_id: "transfer-#{reference[:arm_id]}-#{reference[:case_id]}",
                 input_sha256: sha('transfer-input'), implementation_sha256: sha(reference[:arm_id]) } }
    end
    allow(transfer).to receive(:evaluate).and_return(status: 'assessed', reason: nil)
    allow(transfer).to receive(:score) do |plan_id:, **|
      trial = Legion::Extensions::Eval::Helpers::ComparisonStore.read_only(
        root: File.join(@root, 'comparison-private'), bytes: 4_194_304
      ).read(name: 'trial.json').fetch(:payload)
      { status: 'scored', plan_id: plan_id, scorecard_id: sha('scorecard'),
        record_sha256: sha('scorecard-record'), scores: trial[:arms].to_h { |arm| [arm, arm == trial[:ids][:g1] ? 3 : 1] },
        lost_prior_positives: trial[:arms].to_h { |arm| [arm, []] } }
    end
    allow(transfer).to receive(:decide) do |plan_id:, **|
      trial = Legion::Extensions::Eval::Helpers::ComparisonStore.read_only(
        root: File.join(@root, 'comparison-private'), bytes: 4_194_304
      ).read(name: 'trial.json').fetch(:payload)
      { status: 'win', reason: nil, plan_id: plan_id, scorecard_id: sha('scorecard'),
        decision_id: sha('decision'), record_sha256: sha('decision-record'), subject_arm_id: trial[:ids][:g1] }
    end
  end

  it 'binds the G1 B request to the loaded G1 method and seals three arms over three cases' do
    verifier = instance_double(helpers::CandidateVerification)
    allow(helpers::CandidateVerification).to receive(:new).and_return(verifier)
    allow(verifier).to receive(:qualify_comparison) do |reference:, **|
      { success: true, approved: true, qualified: true, verification_id: sha(reference[:arm_id]) }
    end

    first = driver.compare(proposals: pair)
    second = driver.compare(proposals: pair)
    sealed = driver.compare(proposals: pair)

    expect(first).to include(status: 'pending')
    expect(second).to include(status: 'pending')
    result = sealed
    10.times do
      break unless result[:status].to_s == 'pending'

      result = driver.compare(proposals: pair)
    end
    expect(result).to include(success: true, status: 'win')
    expect(@slot_calls.size).to eq(9)
    expect(@slot_calls.group_by(&:first).values.map(&:size)).to all(eq(3))
    expect(result.dig(:scorecard, :scores).values.max).to eq(3)
    expect(File).to exist(File.join(@root, 'recursion-evidence.json'))

    trial = Legion::Extensions::Eval::Helpers::ComparisonStore.read_only(
      root: File.join(@root, 'comparison-private'), bytes: 4_194_304
    ).read(name: 'trial.json').fetch(:payload)
    private_comparison = Legion::Extensions::Eval::Helpers::ComparisonStore.read_only(
      root: File.join(@root, 'comparison-private'), bytes: 4_194_304
    ).read(name: 'comparison.json').fetch(:payload)
    plan = private_comparison.fetch(:plan)

    expect(trial.fetch(:arms).size).to eq(3)
    expect(plan.fetch(:arms)).to eq(trial.fetch(:arms))
    expect(plan.fetch(:cases).size).to eq(3)
    expect(plan.fetch(:order).size).to eq(9)
    expect(plan.fetch(:order).map { |slot| slot[:arm_id] }.uniq.size).to eq(3)
    expect(plan.fetch(:order).map { |slot| slot[:case_id] }.uniq.size).to eq(3)
    expect(private_comparison.fetch(:reveal).fetch(:implementation_digests).keys.map(&:to_s).sort).to eq(trial.fetch(:arms).sort)
    expect(File).to exist(File.join(@root, 'comparison-private', 'comparison.json'))
    expect(File).not_to exist(File.join(@root, 'comparison', 'scorecard.json'))

    g0 = pair.fetch(:g0)
    g1 = pair.fetch(:g1)
    expect(admission(role: :g0, proposal: g0).dig(:comparison_execution, :loaded, :reference)).to be_nil
    expect(admission(role: :g1, proposal: g1).dig(:comparison_execution, :loaded, :reference)).to eq(selected)
    expect(admission(role: :g0, proposal: g0).dig(:input_mechanism, :location_input, :sha256)).not_to eq(
      admission(role: :g1, proposal: g1).dig(:input_mechanism, :location_input, :sha256)
    )
  end
end
