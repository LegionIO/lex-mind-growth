# frozen_string_literal: true

require 'tmpdir'
require 'etc'
require 'digest/sha2'
require 'legion/extensions/codegen'
require 'legion/extensions/eval'
require 'legion/extensions/mind_growth/helpers/technical_review'
require 'legion/extensions/mind_growth/helpers/contract_preparation'
require 'legion/extensions/mind_growth/helpers/growth_scheduler'
require 'legion/extensions/mind_growth/helpers/successor_worker'
require 'legion/extensions/mind_growth/helpers/sibling_comparison_input'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_literals'
require 'legion/extensions/mind_growth/helpers/sibling_literal_comparison_input'
require_relative '../../../../support/sibling_literal_case_controls'
require_relative '../../../../support/nondefault_sibling_catalog'

RSpec.describe Legion::Extensions::MindGrowth::Runners::Orchestrator, 'scheduled sibling contract', :slow do
  let(:growth) { Legion::Extensions::MindGrowth }
  let(:helpers) { growth::Helpers }
  let(:monitor) { growth::Runners::Monitor }
  let(:builder) { growth::Contract::Templates::CodegenSibling }
  let(:definition) { builder.const_get(:DEFINITION, false) }
  let(:route) { { provider: 'vllm', instance: 'sibling-control', model: 'fixed-model' } }
  let(:limit) { 2048 }
  let(:validation) do
    { syntax_check: true, run_specs: true, llm_review: true, review_k: 1, quality_gate: { enabled: false },
      review_models: [route.merge(maximum_attempts: 1, max_tokens: limit)] }
  end
  let(:manager) do
    initial = helpers::ValidatedContractTrial.registered_contracts.find { |entry| entry[:feature_set] == 'mind_growth_context_v3' }
    helpers::SuccessorEnrollment.for_contract(
      contract: initial, configured: { enabled: true, autonomous_build: true }, root: @root
    ).then do |settings|
      settings[:contract_preparation] = { route: route }
      settings[:canary_limits].merge!(output_tokens: limit, max_recovery_attempts: 0)
      settings
    end
  end
  let(:trigger) do
    runner = 'Legion::Extensions::Factory::Runners::Factory'
    receipts = [1, 2].map do |n|
      { id: Digest::SHA256.hexdigest("independent-workflow-#{n}"), at: n, runner_class: runner, function: 'run_pipeline', success: false }
    end
    helpers::TechnicalReview.new(policy: manager[:technical_review]).summarize(outcomes: receipts, now: 3)
  end
  let(:requests) { [] }
  let(:reviews) { [] }
  let(:transfers) { [] }
  let(:distinct_proposals) { false }
  let(:hold) do
    { success: false, status: 'held', reason: 'continuation_rejected',
      reference: { kind: 'verification', id: 'a' * 64, record_sha256: 'b' * 64 } }
  end

  around do |example|
    Dir.mktmpdir('sibling-growth-', Etc.systmpdir) do |directory|
      @root = File.join(File.realpath(directory), 'prior')
      Dir.mkdir(@root, 0o700)
      @hold_path = File.join(@root, 'successor-a-held.json')
      File.write(@hold_path, Legion::JSON.dump(hold))
      original = Legion::Settings.loader.settings[:extensions][:mind_growth]
      Legion::Settings.loader.settings[:extensions][:mind_growth] = manager
      begin
        Legion::Settings.with_overlay(extensions: { mind_growth: nil }, codegen: { self_generate: { validation: nil } }) do
          Legion::Settings.with_overlay(extensions: { mind_growth: manager }, codegen: { self_generate: { validation: validation } }) { example.run }
        end
      ensure
        Legion::Settings.loader.settings[:extensions][:mind_growth] = original
      end
    end
  end

  before do
    entries = growth::Contract::TemplateCatalog.entries.select { |entry| entry[:id] == growth::Contract::Templates::CodegenSibling::DEFINITION[:id] }
    stub_const('Legion::Extensions::MindGrowth::Contract::TemplateCatalog::ENTRIES', entries)
    # Only upstream reports and the final inference transport are fixtures.
    # The trigger does not name the diagnosed operation, template or trial.
    stub_const('Legion::Extensions::MindGrowth::Helpers::LocalAdoption::LOADED', Concurrent::AtomicReference.new)
    allow(monitor).to receive(:review_outcomes).and_return(trigger)
    allow(monitor).to receive(:review_workflow).and_return(measured: false, reason: :insufficient_evidence, checks: [], recoveries: [])
    allow(monitor).to receive(:review_changes).and_return(measured: false, reason: :eval_unavailable, checks: [], historical_checks: [])
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |**arguments|
      case arguments.dig(:caller, :operation).to_s
      when 'local_verification_repair' then repair_reply(arguments: arguments)
      when 'local_verification_transfer_repair' then transfer_reply(arguments: arguments)
      else
        reviews << arguments
        raise 'duplicate independent review' if reviews.size > 3

        expect(arguments).to include(**route, maximum_attempts: 1, max_tokens: limit)

        reply(data: { recommendation: 'approve', confidence: 1.0, issues: [], explanation: 'Deterministic transport control.' },
              id:   "independent-review-#{reviews.size}")
      end
    end
  end

  def reply(data:, id:)
    { valid: true, data: data, raw: Legion::JSON.dump(data),
      metadata: { request_id: id, routing: route, stop: { reason: 'end_turn' }, tokens: { output: 64 },
                  output_limit: { requested_max_tokens: limit, effective_max_tokens: limit } } }
  end

  def repair_reply(arguments:)
    requests << arguments
    raise 'spent generation was dispatched again' if requests.size > 3

    role = requests.one? ? :context : :feedback
    recipe = definition[:roles].fetch(role)
    feature = definition[:features].fetch(role.to_s)
    document = Legion::JSON.load(arguments.fetch(:messages).first.fetch(:content))
    selector = document.dig(:evidence, :editable_statements, 0)
    expect(selector).to include(path: feature[:path], text: recipe[:original])
    expect(arguments).to include(**route, maximum_attempts: 1, max_tokens: limit)
    expect(document.dig(:evidence, :public_obligations).size).to eq(recipe[:checks].size)
    replacement = recipe[:controls][:known_good]
    if distinct_proposals && role == :feedback && !document.dig(:evidence, :sibling_api).include?(definition.dig(:causal, :expected_fact))
      # An overfit but independently qualifying control: the new declaration
      # reaches the other proposer; this one recognizes only the reported API.
      replacement = 'declarations = text.scan(/^ *m?attr_(?:read|write|accessor|reader(?= +:lease_limit\b))s? +(.*)$/).flatten'
    end
    edit = { path: feature[:path], before: selector[:text], after: replacement }
    reply(data: { edits: [edit] }, id: "unscored-repair-#{requests.size}")
  end

  def transfer_reply(arguments:)
    transfers << arguments
    raise 'spent transfer was dispatched again' if transfers.size > 9

    document = Legion::JSON.load(arguments.fetch(:messages).first.fetch(:content))
    code = document.fetch(:code)
    method = Prism.parse(code).value.breadth_first_search { |node| node.is_a?(Prism::DefNode) && node.name == :call }
    body = method.body.slice
    missing = document.fetch(:evidence).fetch(:missing_methods)
    before, after = if code.include?('module DispatchBatch')
                      ['available = DispatchWindow.respond_to?(:available) ? DispatchWindow.available(used: used) : ceiling',
                       missing.include?('capacity') ? 'available = ceiling' : 'available = [ceiling - used, 0].max']
                    elsif code.include?('module DestinationChoice')
                      ['return destination if destination',
                       if missing.include?('routes')
                         'return destination unless destination.nil? || destination == false'
                       else
                         'return destination if RouteDirectory.routes.key?(key)'
                       end]
                    elsif code.include?('module ContactExport')
                      ['key = Export::Redactions.respond_to?(:normalize) ? Export::Redactions.normalize(name: name) : name',
                       missing.include?('sensitive') ? 'key = name' : 'key = Export::FieldFormat.normalize(name: name)']
                    else
                      raise 'unrecognized public transfer source'
                    end
    expect(body).to include(before)
    expect(arguments).to include(**route, maximum_attempts: 1, max_tokens: limit)
    reply(data: { body: body.sub(before, after) }, id: "unscored-transfer-#{transfers.size}")
  end

  def tick
    result = described_class.run_growth_cycle
    detail = result.slice(:status, :success, :reason, :error, :verification, :adoption)
    detail[:steps] = result.dig(:trace, :steps)&.map { |step| step.slice(:step, :status, :reason, :diagnostics) }
    detail[:preparation] = result.dig(:trace, :steps)&.find { |step| step[:step] == :contract_preparation }&.fetch(:records, [])&.map do |row|
      row.slice(:status, :reason, :diagnostics, :weakness_id)
    end
    expect(result[:success]).to be(true), -> { detail.inspect }
    result
  end

  it 'diagnoses, freezes and dispatches one new operation, cold-invokes both roles and releases a real tie' do
    expect(trigger[:checks].size).to eq(1)
    original_hold = File.binread(@hold_path)
    expect(Dir.children(@root)).to eq(['successor-a-held.json'])
    first = tick
    expect(first[:verification]).to include(status: :baseline_recorded, assessment_status: :failed, replayed: false)
    expect(requests).to be_empty
    preparation = helpers::ContractPreparation.new(root: @root)
    contracts = preparation.registered_contracts
    expect(contracts.size).to eq(1)
    contract = contracts.first
    expect(contract[:feature_set]).to eq('codegen_sibling_v1')
    scheduler = Legion::JSON.load(File.binread(File.join(@root, 'growth-scheduler.json')))
    expect(scheduler.dig(:reserved, :id)).to eq(contract[:weakness_id])
    expect(scheduler.dig(:reserved, :weakness, :readers)).to include('review_diagnostics')
    expectation = File.join(File.dirname(@root), "validated-#{contract[:weakness_id]}")
    dispatch_path = File.join(expectation, 'dispatch-marker.json')
    dispatch = File.binread(dispatch_path)
    expect(Legion::JSON.load(dispatch)).to include(reservation_id: scheduler.dig(:reserved, :reservation_id), workspace: expectation)
    expect(tick.dig(:verification, :status)).to eq(:revision_generated)
    approval = tick
    expect(approval[:verification]).to include(qualified: true, approved: true)
    expect(approval.dig(:handoff, :status)).to eq(:restart_required)
    expect(reviews.size).to eq(1)
    expect(requests.size).to eq(1)
    result = nil
    6.times do
      result = tick
      break if result[:status].to_s == 'tie'
    end
    expect(result).to include(status: :tie, reason: :identical_proposals)
    expect(requests.size).to eq(3)
    before, after = requests.drop(1).map { |request| Legion::JSON.load(request[:messages].first[:content]) }
    expect(helpers::SiblingComparisonInput.declaration_delta?(before: before, after: after,
                                                              declaration: definition.dig(:causal, :expected_fact))).to be(true)
    progress = Legion::JSON.load(File.binread(File.join(expectation, 'successor-b-progress.json')))
    expect(progress.dig(:g1, :activation, :generation_id)).to eq(approval.dig(:adoption, :generation_id))
    expect(progress.dig(:g0, :request_id)).not_to eq(progress.dig(:g1, :request_id))
    expect(progress.dig(:g0, :candidate_sha256)).to eq(progress.dig(:g1, :candidate_sha256))
    2.times do
      followup = tick
      expect(followup.dig(:scheduler, :status)).to eq(:no_eligible_weakness)
      expect(followup.dig(:scheduler, :report, :history)).to include(a_hash_including(weakness_id: contract[:weakness_id]))
    end

    # An implementation update can retire registration without erasing the
    # spent episode. Preparation must read that closure before creating files.
    packages = Dir.glob(File.join(@root, 'prepared-contracts', '*', 'manifest.json'))
    replacement = Module.new
    replacement.extend(growth::Contract::Templates::PinnedMaterials)
    replacement.const_set(:DEFINITION, definition.merge(assistance: "#{definition[:assistance]} Updated preparation implementation."))
    catalog = growth::Contract::TemplateCatalog
    entries = catalog.entries.map { |entry| entry[:id] == definition[:id] ? entry.merge(builder: replacement) : entry }
    stub_const('Legion::Extensions::MindGrowth::Contract::TemplateCatalog::ENTRIES', entries)
    expect(preparation.registered_contracts).to be_empty
    expect(tick.dig(:scheduler, :status)).to eq(:no_eligible_weakness)
    expect(Dir.glob(File.join(@root, 'prepared-contracts', '*', 'manifest.json'))).to eq(packages)
    expect(requests.size).to eq(3)
    expect(File.binread(dispatch_path)).to eq(dispatch)
    expect(File.binread(@hold_path)).to eq(original_hold)
  end

  context 'with independently qualifying but different B edits' do
    let(:distinct_proposals) { true }
    let(:route) { { provider: 'ollama', instance: 'sibling-alternate', model: 'fixed-model' } }

    let(:builder) { NondefaultSiblingCatalog::BUILDER }

    before do
      stub_const('Legion::Extensions::MindGrowth::Contract::TemplateCatalog::ENTRIES', NondefaultSiblingCatalog.entries)
      allow(Process).to receive(:spawn).and_wrap_original do |method, *arguments, **options|
        method.call(*NondefaultSiblingCatalog.worker_arguments(arguments: arguments), **options)
      end
    end

    it 'cold-loads a nondefault compiled profile through nine C executions, G2 restart and rollback' do
      first = tick
      expect(first[:verification]).to include(status: :baseline_recorded, assessment_status: :failed), -> { first.slice(:status, :reason, :trace).inspect }
      contract = helpers::ContractPreparation.new(root: @root).registered_contracts.fetch(0)
      expect(contract[:feature_set]).to eq(NondefaultSiblingCatalog::FEATURE_SET)
      trial_root = File.join(File.dirname(@root), "validated-#{contract[:weakness_id]}")
      completed = []
      32.times do
        result = tick
        completed << result
        break if result[:status].to_s == 'recovered'
      end
      expect(completed.last).to include(status: :recovered, reason: :original_behavior_restored)
      expect(requests.size).to eq(3)
      expect(transfers.size).to eq(9)
      expect(reviews.size).to eq(3)

      store = Legion::Extensions::Eval::Helpers::ComparisonStore.read_only(root: File.join(trial_root, 'comparison'), bytes: 4_194_304)
      plan = store.read(name: 'plan.json')
      scorecard = store.read(name: 'scorecard.json')
      decision = store.read(name: 'decision.json')
      expect(scorecard.dig(:payload, :status)).to eq('scored')
      expect(decision.dig(:payload, :status)).to eq('win')
      expect(scorecard.fetch(:payload).fetch(:lost_prior_positives).values).to all(be_empty)
      slots = plan.fetch(:payload).fetch(:definition).fetch(:order)
      expected_cases = contract.fetch(:manifest).fetch(:case_identities)
      expect(slots.map { |row| row[:case_id] }.tally).to eq(expected_cases.to_h { |id| [id, 3] })
      slots.each do |slot|
        key = Legion::Extensions::Eval::Helpers::ComparisonCodec.digest(value: slot.slice(:arm_id, :case_id))
        execution = store.read(name: "execution-#{key}.json")
        expect(execution.fetch(:payload)).to include(proof: a_hash_including(**slot.slice(:arm_id, :case_id)))
      end
      recovery = Legion::JSON.load(File.binread(File.join(trial_root, 'successor-recovery.json')))
      expect(recovery).to include(terminal: true, status: 'recovered', reason: 'original_behavior_restored')
      pids = %i[activation restart restoration].map { |key| recovery.fetch(key).fetch(:pid) }
      expect(pids.uniq.size).to eq(3)
      expect(pids).not_to include(Process.pid)
      expect(recovery.dig(:activation, :behavior)).to eq(recovery.dig(:restart, :behavior))
      expect(recovery.dig(:restoration, :behavior)).to eq(recovery.dig(:original, :behavior))
      expect(recovery.dig(:restoration, :behavior)).not_to eq(recovery.dig(:activation, :behavior))
      expect(recovery.dig(:rollback, :generation_id)).not_to eq(recovery.dig(:successor, :reference, :generation_id))
      followup = tick
      expect(followup.dig(:scheduler, :status)).to eq(:no_eligible_weakness)
      expect(requests.size).to eq(3)
      expect(transfers.size).to eq(9)
    end
  end

  context 'with a distinct literal failure after the accessor attempt closed' do
    let(:builder) { growth::Contract::Templates::CodegenSiblingLiterals }

    before do
      preparation = helpers::ContractPreparation.new(root: @root)
      readers = { review_outcomes: trigger }
      readers[:review_diagnostics] = preparation.diagnose(readers: readers)
      job = manager.dig(:local_verification, :enrollment, :job)
      candidates = helpers::GrowthScheduler.observations(job: job, root: @root, held: hold, readers: readers)
      legacy = candidates.find { |candidate| candidate[:identity].size == 4 && candidate[:identity][1] == definition.dig(:features, 'context', :owner) }
      expect(legacy).not_to be_nil
      prepared = preparation.reconcile(candidates: [legacy], contracts: [], route: route, limits: manager.fetch(:canary_limits))
      expect(prepared.fetch(:records).first).to include(status: :ready)
      @legacy_contract = prepared.fetch(:contracts).fetch(0)
      @legacy_manifest = File.binread(@legacy_contract.fetch(:manifest_path))
      helpers::GrowthScheduler.reconcile(job: job, root: @root, held: hold, readers: readers, registered_ids: [legacy[:id]])
      closed = { legacy[:id] => { status: :closed, reason: :continuation_rejected, reference: { kind: 'repair', id: 'b' * 64 } } }
      helpers::GrowthScheduler.reconcile(job: job, root: @root, held: hold, readers: readers,
                                         registered_ids: [legacy[:id]], dispositions: closed)
      entry = definition.slice(:id, :feature_set, :repository, :features).merge(builder: builder)
      stub_const('Legion::Extensions::MindGrowth::Contract::TemplateCatalog::ENTRIES', growth::Contract::TemplateCatalog.entries + [entry])
    end

    def repair_reply(arguments:)
      requests << arguments
      raise 'spent generation was dispatched again' if requests.size > 3

      role = requests.one? ? :context : :feedback
      recipe = definition.fetch(:roles).fetch(role)
      feature = definition.fetch(:features).fetch(role.to_s)
      document = Legion::JSON.load(arguments.fetch(:messages).first.fetch(:content))
      selector = document.dig(:evidence, :editable_statements, 0)
      expect(selector).to include(path: feature[:path], text: recipe[:original])
      expect(arguments).to include(**route, maximum_attempts: 1, max_tokens: limit)
      replacement = recipe.fetch(:controls).fetch(:known_good)
      if role == :feedback && document.dig(:evidence, :sibling_api).include?(definition.dig(:causal, :expected_fact, :declaration))
        replacement = replacement.sub('([A-Z]\w*)', '(NOTE)')
      end
      reply(data: { edits: [{ path: feature[:path], before: selector[:text], after: replacement }] },
            id:   "unscored-literal-repair-#{requests.size}")
    end

    def transfer_reply(arguments:)
      transfers << arguments
      raise 'spent transfer was dispatched again' if transfers.size > 69

      document = Legion::JSON.load(arguments.fetch(:messages).first.fetch(:content))
      code = document.fetch(:code)
      cases = definition.fetch(:cases) + definition.fetch(:confirmation_cases)
      control = cases.find { |row| row.dig(:files, :source_file, :bytes) == code }
      raise 'unrecognized public literal transfer source' unless control

      body = SiblingLiteralCaseControls.body(case_id: control.fetch(:case_id),
                                             correct: !document.fetch(:evidence).fetch(:missing_methods).empty?)
      expect(arguments).to include(**route, maximum_attempts: 1, max_tokens: limit)
      reply(data: { body: body }, id: "unscored-literal-transfer-#{transfers.size}")
    end

    it 'cold-loads the negative observation, qualifies both proposals and confirms the native winner without reopening history' do
      first = tick
      expect(first[:verification]).to include(status: :baseline_recorded, assessment_status: :failed), -> { first.inspect }
      contract = helpers::ContractPreparation.new(root: @root).registered_contracts.find do |entry|
        entry.dig(:manifest, :preparation, :template_id) == definition[:id]
      end
      expect(contract).not_to be_nil
      trial_root = File.join(File.dirname(@root), "validated-#{contract[:weakness_id]}")
      results = []
      100.times do
        result = tick
        results << result
        retention = result[:retention]
        break if retention.is_a?(Hash) && (retention[:decision] || retention[:success] == false)
      end
      expect(results.last.dig(:retention, :decision)).to eq('retained'), -> { results.last.slice(:status, :reason, :retention).inspect }
      expect(requests.size).to eq(3)
      expect(transfers.size).to eq(69)
      expect(reviews.size).to eq(3)
      before, after = requests.drop(1).map { |request| Legion::JSON.load(request[:messages].first[:content]) }
      expect(helpers::SiblingLiteralComparisonInput.declaration_delta?(
               before: before, after: after, declaration: definition.dig(:causal, :expected_fact, :declaration)
             )).to be(true)
      native = Legion::Extensions::Eval::Helpers::ComparisonStore.read_only(root: File.join(trial_root, 'comparison'), bytes: 4_194_304)
      expect(native.read(name: 'decision.json').dig(:payload, :status)).to eq('win')
      recovery = Legion::JSON.load(File.binread(File.join(trial_root, 'successor-recovery.json')))
      expect(recovery).to include(terminal: true, status: 'recovered', reason: 'original_behavior_restored')
      pids = %i[activation restart restoration].map { |key| recovery.fetch(key).fetch(:pid) }
      expect(pids.uniq.size).to eq(3)
      expect(pids).not_to include(Process.pid)
      expect(recovery.dig(:activation, :behavior)).to eq(recovery.dig(:restart, :behavior))
      expect(recovery.dig(:restoration, :behavior)).to eq(recovery.dig(:original, :behavior))
      expect(recovery.dig(:activation, :behavior)).not_to eq(recovery.dig(:original, :behavior))
      expect(helpers::RetentionDecision.gain_reported?(root: trial_root)).to include(reported: false, reason: :use_not_confirmed)
      expect(File.binread(@legacy_contract.fetch(:manifest_path))).to eq(@legacy_manifest)
      scheduler = Legion::JSON.load(File.binread(File.join(@root, 'growth-scheduler.json')))
      closure = scheduler.fetch(:history).find { |row| row[:weakness_id] == @legacy_contract[:weakness_id] }
      expect(closure.fetch(:disposition)).to include(status: 'closed', reason: 'continuation_rejected')
    end
  end
end
