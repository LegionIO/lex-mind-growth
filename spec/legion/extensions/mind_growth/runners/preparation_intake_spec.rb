# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/codegen'
require 'legion/extensions/eval'
require 'legion/extensions/mind_growth/helpers/technical_review'
require 'legion/extensions/mind_growth/helpers/successor_settings'
require 'legion/extensions/mind_growth/runners/monitor'

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator, 'ordinary preparation intake' do
  let(:growth) { Legion::Extensions::MindGrowth }
  let(:helpers) { growth::Helpers }
  let(:monitor) { growth::Runners::Monitor }
  let(:contract) { helpers::ValidatedContractTrial.registered_contracts.find { |item| item[:feature_set] == 'mind_growth_context_v3' } }
  let(:route) { contract.fetch(:route) }
  let(:limit) { contract.dig(:limits, :output_tokens) }
  let(:validation) { { syntax_check: true, run_specs: true, llm_review: true } }
  let(:configuration) do
    growth.default_settings.merge(base_path: @root, contract_preparation: { route: route })
  end
  let(:report) do
    receipts = [1, 2].map do |n|
      { id: Digest::SHA256.hexdigest("operation-#{n}"), at: n, runner_class: contract.dig(:weakness, :owner),
        function: contract.dig(:weakness, :method), success: false }
    end
    helpers::TechnicalReview.new(policy: configuration[:technical_review]).summarize(outcomes: receipts, now: 3)
  end

  around do |example|
    Dir.mktmpdir('ordinary-growth-') do |directory|
      @root = File.join(File.realpath(directory), 'controller')
      Legion::Settings.with_overlay(extensions: { mind_growth: nil }, codegen: { self_generate: { validation: nil } }) do
        Legion::Settings.with_overlay(extensions: { mind_growth: configuration }, codegen: { self_generate: { validation: validation } }) { example.run }
      end
    end
  end

  before do
    allow(monitor).to receive(:review_outcomes).and_return(report)
    allow(monitor).to receive(:review_workflow).and_return(measured: false, reason: :insufficient_evidence, checks: [])
    allow(monitor).to receive(:review_changes).and_return(measured: false, reason: :eval_unavailable, checks: [])
    expect(Legion::LLM).not_to receive(:structured)
  end

  def state
    Legion::JSON.load(File.binread(File.join(@root, 'growth-scheduler.json')))
  end

  it 'binds a real registered baseline on a fresh controller with no synthetic hold or caller-selected path' do
    alternate = File.join(File.dirname(@root), 'other')
    first = described_class.run_growth_cycle(base_path: alternate, force: true, contract: { weakness_id: '0' * 16 })
    expect(first.dig(:trace, :steps)).to include(include(step: :validated_trial_binding, success: true, existing: false))
    expect(File).not_to exist(alternate)
    expect(File.stat(@root).mode & 0o777).to eq(0o700)
    expect(File).not_to exist(File.join(@root, 'successor-a-held.json'))
    expect(state.keys).not_to include(:hold, :closed_identity)
    origin = state.fetch(:origin).fetch(:reference)
    expect(origin).to include(kind: 'contract_preparation')
    id = contract.fetch(:weakness_id)
    expect(state.fetch(:reserved)).to include(id: id, parent: origin)
    path = File.join(File.dirname(@root), "validated-#{id}", 'dispatch-marker.json')
    bytes = File.binread(path)
    expect(Legion::JSON.load(bytes)).to include(parent: origin, reservation_id: state.dig(:reserved, :reservation_id))
    status = described_class.growth_status.fetch(:reactor)
    trial = include(weakness_id: id, reserved: true, gain: { reported: false, reason: :no_decision }, model_invocations: include(count: 0))
    expect(status.fetch(:trials)).to contain_exactly(trial)
    expect(File.binread(path)).to eq(bytes)
  end

  it 'provisions the initial private controller before binding an explicitly enrolled baseline' do
    configured = { enabled: true, autonomous_build: true, base_path: @root, local_adoption: { enabled: true, worker_id: 'first-worker' },
                   local_verification: { enabled: true, enrollment: { trial_id: contract[:trial_id], route: route } } }
    manager = helpers::SuccessorEnrollment.new.build(configured: configured, defaults: growth.default_settings)
    stub_const('Legion::Extensions::MindGrowth::Helpers::LocalAdoption::LOADED', Concurrent::AtomicReference.new)
    Legion::Settings.with_overlay(extensions: { mind_growth: nil }) do
      Legion::Settings.with_overlay(extensions: { mind_growth: manager }) do
        expect(helpers::LocalAdoption.new.load_selected).to include(status: :baseline, loaded: false, worker_store_path: @root)
      end
    end
    expect(File.stat(@root).mode & 0o777).to eq(0o700)
    expect(File).not_to exist(File.join(@root, 'successor-a-held.json'))
  end

  it 'uses an actual fresh baseline worker when the host already has a different generation loaded' do
    host = { loaded: true, pid: Process.pid, generation_id: 'a' * 64, worker_id: 'other-worker' }
    stub_const('Legion::Extensions::MindGrowth::Helpers::LocalAdoption::LOADED', Concurrent::AtomicReference.new(host))
    result = described_class.run_growth_cycle
    worker = result.fetch(:episode_worker)
    expect(worker).to include(role: 'baseline', pid: be_a(Integer))
    expect(worker.fetch(:pid)).not_to eq(Process.pid)
    expect(result.dig(:verification, :status).to_s).to eq('baseline_recorded')
    expect(helpers::LocalAdoption.loaded).to eq(host)
    expect(state.dig(:reserved, :id)).to eq(contract[:weakness_id])
  end

  it 'leaves a disabled or explicitly mismatched independent reviewer unspent across ticks' do
    reviewer = route.merge(instance: 'different-worker', maximum_attempts: 1, max_tokens: limit)
    Legion::Settings.with_overlay(codegen: { self_generate: { validation: { review_models: [reviewer], review_k: 1 } } }) do
      2.times do
        result = described_class.run_growth_cycle
        expect(result.dig(:scheduler, :awaiting_preparation)).to include(include(awaiting_preparation: { reason: :unpinned_independent_review }))
        expect(state[:reserved]).to be_nil
      end
    end
    expect(Dir.glob(File.join(File.dirname(@root), 'validated-*'))).to be_empty
    expect(state[:history].size).to eq(1)
    Legion::Settings.with_overlay(codegen: { self_generate: { validation: { llm_review: false } } }) do
      expect(helpers::SuccessorSettings.review_policy(route: route, limit: limit)).to be_nil
    end
  end

  it 'persists reader unavailability separately from a measured empty backlog without preparing fictitious work' do
    allow(monitor).to receive(:review_outcomes).and_return(measured: false, reason: :insufficient_evidence, checks: [])
    expect(described_class.run_growth_cycle.dig(:scheduler, :reason)).to eq(:missing_evidence)
    expect(state.dig(:inputs, :review_changes, :status)).to eq('unavailable')
    allow(monitor).to receive(:review_changes).and_return(measured: true, reason: :observed, checks: [])
    expect(described_class.run_growth_cycle.dig(:scheduler, :reason)).to eq(:empty_backlog)
    expect(state[:reserved]).to be_nil
  end

  it 'does not authorize provisioning from an invalid route, a shared directory or disabled repairs' do
    Legion::Settings.with_overlay(extensions: { mind_growth: { contract_preparation: { route: { instance: '' } } } }) do
      expect(described_class.run_growth_cycle).to include(success: false, error: :invalid_preparation_route)
    end
    Legion::Settings.with_overlay(extensions: { mind_growth: { local_verification: { repair: { enabled: false } } } }) do
      expect(described_class.run_growth_cycle).to include(success: false, error: :repair_disabled)
    end
    File.chmod(0o755, File.dirname(@root))
    expect(described_class.run_growth_cycle).to include(success: false, error: :invalid_base_path)
    expect(File).not_to exist(@root)
  end
end
