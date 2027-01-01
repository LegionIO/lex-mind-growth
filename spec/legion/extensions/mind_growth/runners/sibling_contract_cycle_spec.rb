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
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_visibility'
require 'legion/extensions/mind_growth/helpers/sibling_visibility_comparison_input'
require_relative '../../../../support/sibling_visibility_case_controls'
require_relative '../../../../support/sibling_literal_case_controls'
require_relative '../../../../support/nondefault_sibling_catalog'
require_relative '../../../../support/native_structured_transport'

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
    @native_transport = NativeStructuredTransport.new(route: route, limit: limit) do |arguments|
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
    allow(Legion::LLM).to receive(:structured).and_wrap_original do |native, **arguments|
      @native_transport.invoke(arguments: arguments) { native.call(**arguments) }
    end
  end

  after { @native_transport&.close }

  def reply(data:, id:)
    { data: data, fixture_id: id }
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
    result = described_class.run_growth_cycle(source_root: CodegenSourceProject.root)
    detail = result.slice(:status, :success, :reason, :error, :verification, :adoption)
    detail[:steps] = result.dig(:trace, :steps)&.map { |step| step.slice(:step, :status, :reason, :diagnostics) }
    detail[:preparation] = result.dig(:trace, :steps)&.find { |step| step[:step] == :contract_preparation }&.fetch(:records, [])&.map do |row|
      row.slice(:status, :reason, :diagnostics, :weakness_id)
    end
    expect(result[:success]).to be(true), -> { detail.inspect }
    result
  end

  it 'selects no scripted outcome when submitted message content is missing' do
    expect(@native_transport).to receive(:submitted_arguments).once.and_wrap_original do |validate, wire:|
      validate.call(wire: wire.merge(messages: []))
    end
    schema = { name: 'wire_control', strict: true, schema: { type: 'object', properties: { answer: { type: 'string' } } } }

    expect do
      Legion::LLM.structured(messages: [{ role: :user, content: 'The admitted wire-content control.' }],
                             schema: schema, **route, maximum_attempts: 1, max_tokens: limit, include_metadata: true)
    end.to raise_error(Legion::LLM::Errors::RoutingRejected)

    expect(reviews).to be_empty
    expect(requests).to be_empty
    expect(transfers).to be_empty
    expect(@native_transport.request_ids).to be_empty
  end

  it 'diagnoses, freezes and dispatches one new operation, cold-invokes both roles and releases a real tie' do
    pending 'Step07 positive comparison remains held until public canonical chat reports the selected serving revision'

    expect(trigger[:checks].size).to eq(1)
    original_hold = File.binread(@hold_path)
    expect(Dir.children(@root)).to eq(['successor-a-held.json'])
    first = tick
    expect(first[:verification]).to include(status: :baseline_recorded, assessment_status: :failed, replayed: false)
    expect(requests).to be_empty
    preparation = helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: @root)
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
      closure = followup.dig(:scheduler, :report, :history).find { |row| row[:weakness_id] == contract[:weakness_id] }
      parent = closure.fetch(:disposition).fetch(:retained_parent)
      expect(parent).to include(kind: 'active_g1', root: expectation, feature_set: contract[:feature_set])
      expect(parent.dig(:reference, :generation_id)).to eq(approval.dig(:adoption, :generation_id))
      tree = helpers::RetainedRepairUse.source_root(descriptor: parent, feature_set: contract[:feature_set], current: true)
      expect(tree).to eq(File.join(expectation, 'local-adoption', parent.dig(:reference, :worker_id), "generation-#{approval.dig(:adoption, :generation_id)}"))
      altered = parent.merge(outcome_sha256: '0' * 64)
      expect(helpers::RetainedRepairUse.source_root(descriptor: altered, feature_set: contract[:feature_set], current: true)).to be_nil
      expect(helpers::RetentionDecision.gain_reported?(root: expectation)).to include(reported: false)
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
      pending 'Step07 positive comparison remains held until public canonical chat reports the selected serving revision'

      first = tick
      expect(first[:verification]).to include(status: :baseline_recorded, assessment_status: :failed), -> { first.slice(:status, :reason, :trace).inspect }
      contract = helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: @root).registered_contracts.fetch(0)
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

      # A trial-only win must continue from the restoration invocation, not G2.
      decision = helpers::RetentionDecision.read(root: trial_root)
      expect(decision).not_to be_nil
      expect(decision[:decision]).to eq('deferred')
      expect(File).not_to exist(File.join(trial_root, helpers::RetentionDecision::USE_RECEIPT))

      descriptor = helpers::RetainedRepairUse.restored_parent_descriptor(root: trial_root)
      expect(descriptor).not_to be_nil
      expect(descriptor[:kind]).to eq('restored_g1')
      expect(descriptor[:feature_set]).to eq(NondefaultSiblingCatalog::FEATURE_SET)

      g1_ref = descriptor[:reference]
      expect(g1_ref[:generation_id]).to eq(recovery.dig(:rollback, :generation_id))
      expect(g1_ref[:generation_id]).not_to eq(recovery.dig(:successor, :reference, :generation_id))
      restoration = Legion::JSON.load(File.binread(recovery.dig(:restoration, :invocation)))
      expect(g1_ref).to eq(restoration.fetch(:reference))

      parent_tree = helpers::RetainedRepairUse.source_root(descriptor: descriptor, feature_set: descriptor[:feature_set], current: true)
      expect(parent_tree).not_to be_nil
      restored = helpers::RetainedRepairUse.authenticate_parent(descriptor: descriptor, feature_set: descriptor[:feature_set])
      expect(restored).not_to be_nil
      g1_sources = restored.fetch(:snapshot).fetch(:sources)

      # Make the nondefault visibility template available for the next episode.
      stub_const('Legion::Extensions::MindGrowth::Contract::TemplateCatalog::ENTRIES', NondefaultSiblingCatalog.visibility_entries)
      vis_definition = NondefaultSiblingCatalog::VISIBILITY_BUILDER.const_get(:DEFINITION, false)

      baseline = tick
      expect(baseline[:success]).to be(true), lambda {
        { status: baseline[:status], reason: baseline[:reason],
          verification: baseline[:verification]&.then { |v| { status: v[:status], reason: v[:reason] } },
          steps: baseline.dig(:trace, :steps)&.map { |s| s.slice(:step, :status, :reason) } }.inspect
      }
      vis_contract = helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: @root).registered_contracts.find do |entry|
        entry.dig(:manifest, :preparation, :template_id) == vis_definition[:id]
      end
      expect(vis_contract).not_to be_nil
      expect(vis_contract[:feature_set]).to eq(NondefaultSiblingCatalog::FEATURE_SET)
      expect(vis_contract[:gem_root]).to eq(parent_tree)
      vis_trial = File.join(File.dirname(@root), "validated-#{vis_contract[:weakness_id]}")
      expect(vis_trial).not_to eq(trial_root)
      vis_manifest = vis_contract.fetch(:manifest)
      expect(vis_manifest.fetch(:retained_parent)).to include(kind: 'restored_g1', reference: g1_ref)
      vis_pins = vis_manifest.fetch(:input_comparison).fetch(:source_files).to_h { |pin| [pin[:path], pin[:sha256]] }
      %i[context feedback].each do |role|
        path = vis_definition.fetch(:features).fetch(role.to_s).fetch(:path)
        source = g1_sources.fetch(path)
        parent_file = vis_manifest.fetch(role).fetch(:parent_file)
        expect(parent_file[:sha256]).to eq(Digest::SHA256.hexdigest(source))
        expect(vis_pins.fetch(path)).to eq(parent_file[:sha256])
        expect(File.binread(File.join(vis_contract[:package_path], parent_file[:path]))).to eq(source)
      end
      scope = Legion::JSON.load(File.binread(File.join(vis_contract[:package_path], vis_manifest.dig(:context, :scope_file, :path))))
      expect(scope.fetch(:sibling_evidence)).to eq(vis_definition.fetch(:causal).fetch(:fixture).slice(:code, :siblings))

      # The cold baseline runs via start_episode; nested statuses are strings.
      expect(baseline[:verification]).to include(status: 'baseline_recorded', assessment_status: 'failed'),
                                         -> { baseline[:verification]&.slice(:status, :reason, :assessment_status).inspect }
      worker_pid = baseline.dig(:episode_worker, :pid)
      expect(worker_pid).to be_a(Integer)
      expect(worker_pid).not_to eq(Process.pid)
      expect(baseline.dig(:episode_worker, :adoption, :reference)).to eq(g1_ref)
      expect(helpers::RetentionDecision.gain_reported?(root: trial_root)).to include(reported: false)
      expect(requests.size).to eq(3)
      expect(transfers.size).to eq(9)
      expect(reviews.size).to eq(3)
    end
  end

  context 'with a distinct literal failure after the accessor attempt closed' do
    let(:builder) { growth::Contract::Templates::CodegenSiblingLiterals }

    before do
      preparation = helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: @root)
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

    def linked_cycle_diagnostics(result:)
      { status: result[:status], reason: result[:reason],
        verification: result[:verification]&.slice(:status, :reason, :assessment_status),
        steps: result.dig(:trace, :steps)&.map do |step|
          step.slice(:step, :status, :reason).merge(
            records: Array(step[:records]).map { |record| record.slice(:status, :reason, :weakness_id) }
          )
        end }
    end

    def linked_cycle_tick
      result = described_class.run_growth_cycle(source_root: CodegenSourceProject.root)
      expect(result[:success]).to be(true), -> { linked_cycle_diagnostics(result: result).inspect }
      result
    end

    it 'cold-loads the negative observation, qualifies both proposals and confirms the native winner without reopening history' do
      pending 'Step07 positive comparison remains held until public canonical chat reports the selected serving revision'

      first = tick
      expect(first[:verification]).to include(status: :baseline_recorded, assessment_status: :failed), -> { first.inspect }
      contract = helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: @root).registered_contracts.find do |entry|
        entry.dig(:manifest, :preparation, :template_id) == definition[:id]
      end
      expect(contract).not_to be_nil
      trial_root = File.join(File.dirname(@root), "validated-#{contract[:weakness_id]}")

      # Make the visibility template available while the literal trial still
      # occupies the scheduler slot. This models a new supported fault appearing
      # mid-trial. The scheduler must not freeze a visibility package against
      # installed checkout bytes; only the retained parent is a valid base.
      visibility_builder = growth::Contract::Templates::CodegenSiblingVisibility
      visibility_definition = visibility_builder.const_get(:DEFINITION, false)
      vis_entry = visibility_definition.slice(:id, :feature_set, :repository, :features).merge(builder: visibility_builder)
      catalog = growth::Contract::TemplateCatalog
      stub_const('Legion::Extensions::MindGrowth::Contract::TemplateCatalog::ENTRIES', catalog.entries + [vis_entry])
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

      # The visibility template was available throughout the literal trial,
      # but no package should have been frozen against installed checkout bytes.
      # Only a retained parent provides the correct base for the next episode.
      installed_packages = Dir.glob(File.join(@root, 'prepared-contracts', '*', 'manifest.json'))
      installed_visibility = installed_packages.filter_map do |manifest_path|
        manifest = Legion::JSON.load(File.binread(manifest_path))
        manifest_path if manifest.dig(:preparation, :template_id) == visibility_definition[:id]
      end
      expect(installed_visibility).to be_empty

      retained = helpers::RetainedRepairUse.authenticate(root: trial_root)
      expect(retained).not_to be_nil
      descriptor = helpers::RetainedRepairUse.parent_descriptor(root: trial_root)
      reference = retained.fetch(:snapshot).fetch(:reference)
      activation = retained.fetch(:activation)
      expect(reference).to include(**activation.slice(:generation_id, :selection_id, :manifest_sha256))
      expect(reference[:generation_id]).to eq(recovery.dig(:successor, :reference, :generation_id))
      parent_tree = helpers::RetainedRepairUse.source_root(descriptor: descriptor, feature_set: contract[:feature_set], current: true)
      expect(parent_tree).not_to be_nil
      literal_manifest = File.binread(contract.fetch(:manifest_path))

      baseline = linked_cycle_tick
      expect(baseline[:verification]).to include(status: 'baseline_recorded', assessment_status: 'failed', replayed: false),
                                         -> { linked_cycle_diagnostics(result: baseline).inspect }
      expect(requests.size).to eq(3)
      expect(reviews.size).to eq(3)
      expect(transfers.size).to eq(69)
      expect(helpers::RetentionDecision.gain_reported?(root: trial_root)).to include(reported: false, reason: :use_not_confirmed)
      next_contract = helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: @root).registered_contracts.find do |registered|
        registered.dig(:manifest, :preparation, :template_id) == visibility_definition[:id]
      end
      expect(next_contract).not_to be_nil, -> { linked_cycle_diagnostics(result: baseline).inspect }
      expect(next_contract[:weakness_id]).not_to eq(contract[:weakness_id])
      expect(next_contract[:gem_root]).to eq(parent_tree)
      manifest = next_contract.fetch(:manifest)
      expect(manifest.fetch(:retained_parent)).to eq(descriptor)
      next_root = File.join(File.dirname(@root), "validated-#{next_contract[:weakness_id]}")
      expect(next_root).not_to eq(trial_root)
      sources = retained.fetch(:snapshot).fetch(:sources)
      pins = manifest.fetch(:input_comparison).fetch(:source_files).to_h { |pin| [pin[:path], pin[:sha256]] }
      %i[context feedback].each do |role|
        path = visibility_definition.fetch(:features).fetch(role.to_s).fetch(:path)
        source = sources.fetch(path)
        parent = manifest.fetch(role).fetch(:parent_file)
        expect(parent[:sha256]).to eq(Digest::SHA256.hexdigest(source))
        expect(pins.fetch(path)).to eq(parent[:sha256])
        expect(File.binread(File.join(next_contract[:package_path], parent[:path]))).to eq(source)
      end
      feature = visibility_definition.fetch(:features).fetch('context')
      recipe = visibility_builder.recipe_for_parent(role: :context, parent: sources.fetch(feature[:path]))
      scope = Legion::JSON.load(File.binread(File.join(next_contract[:package_path], manifest.dig(:context, :scope_file, :path))))
      facts = visibility_definition.fetch(:causal).fetch(:fixture).slice(:code, :siblings)
      expect(scope.fetch(:sibling_evidence)).to eq(facts)

      # The old dispatch guards remain in force until native preparation has
      # independently admitted this distinct operation on the current bytes.
      @native_transport.responder = lambda do |arguments|
        case arguments.dig(:caller, :operation).to_s
        when 'local_verification_repair'
          requests << arguments
          raise 'linked A was dispatched more than once' unless requests.size == 4

          expect(arguments).to include(**route, maximum_attempts: 1, max_tokens: limit)
          document = Legion::JSON.load(arguments.fetch(:messages).first.fetch(:content))
          selector = document.fetch(:evidence).fetch(:editable_statements).fetch(0)
          expect(selector).to include(path: feature[:path], text: recipe[:original])
          expect(document.dig(:evidence, :public_obligations).size).to eq(recipe.fetch(:checks).size)
          expect(document.dig(:evidence, :sibling_client)).to eq(facts[:code])
          expect(document.dig(:evidence, :sibling_api)).to include(visibility_definition.dig(:causal, :expected_fact, :declaration))
          expect(document.dig(:evidence, :missing_methods)).to be_empty
          expect(helpers::RetentionDecision.gain_reported?(root: trial_root)).to include(reported: false, reason: :use_not_confirmed)
          reply(data: { edits: [{ path: feature[:path], before: selector[:text], after: recipe.fetch(:controls).fetch(:known_good) }] },
                id:   'unscored-linked-visibility-repair')
        when 'local_verification_transfer_repair'
          transfer_reply(arguments: arguments)
        else
          reviews << arguments
          raise 'linked A was reviewed more than once' unless requests.size == 4 && reviews.size == 4

          expect(arguments).to include(**route, maximum_attempts: 1, max_tokens: limit)
          reply(data: { recommendation: 'approve', confidence: 1.0, issues: [], explanation: 'Deterministic transport control.' },
                id:   'independent-linked-visibility-review')
        end
      end

      dispatched = linked_cycle_tick
      expect(dispatched[:verification]).to include(status: 'revision_generated'),
                                           -> { linked_cycle_diagnostics(result: dispatched).inspect }
      expect(requests.size).to eq(4)
      expect(reviews.size).to eq(3)
      expect(transfers.size).to eq(69)
      worker_pids = [baseline, dispatched].map { |result| result.dig(:episode_worker, :pid) }
      expect(worker_pids).to all(be_a(Integer))
      expect(worker_pids.uniq.size).to eq(2)
      expect(worker_pids).not_to include(Process.pid)
      [baseline, dispatched].each do |result|
        expect(result.dig(:episode_worker, :adoption)).to include(reference: reference, worker_store_path: retained[:store_root])
      end
      parent_id = baseline.fetch(:verification).fetch(:evaluation_id)
      parent_record = Legion::JSON.load(File.binread(File.join(next_root, "evaluation-record-#{parent_id}.json")))
      expect(parent_record.dig(:binding, :selected_baseline, :reference)).to eq(reference)
      artifact_path = File.join(next_root, "repair-#{parent_id}.json")
      artifact_bytes = File.binread(artifact_path)
      proposal = Legion::JSON.load(artifact_bytes)
      expect(proposal[:generation_id]).to eq(dispatched.dig(:verification, :generation_id))
      expect(proposal.dig(:binding, :selected_baseline, :reference)).to eq(reference)
      expect(proposal.dig(:binding, :selected_baseline, :source_digests).transform_keys(&:to_s)).to eq(pins)
      mechanism = proposal.fetch(:binding).fetch(:input_mechanism)
      expect(mechanism.fetch(:sibling_evidence)).to include(
        facts_sha256: Digest::SHA256.hexdigest(Legion::JSON.dump(facts))
      )
      %i[context feedback].each do |role|
        target = visibility_definition.fetch(:features).fetch(role.to_s)
        call = mechanism.fetch(target.fetch(:method).to_sym)
        expect(call).to include(
          owner: target[:owner], method: target[:method], pid: worker_pids.last,
          path: File.join(parent_tree, target[:path]), sha256: pins.fetch(target[:path])
        )
      end
      use_path = File.join(trial_root, 'retention-use-confirmed.json')
      expect(File).to exist(use_path), -> { linked_cycle_diagnostics(result: dispatched).inspect }
      use_bytes = File.binread(use_path)
      use = Legion::JSON.load(use_bytes)
      feedback_path = visibility_definition.fetch(:features).fetch('feedback').fetch(:path)
      expect(use).to include(
        success: true, status: 'confirmed', retained_generation_id: reference[:generation_id],
        next_repair_parent_generation_id: reference[:generation_id], next_repair_generation_id: proposal[:generation_id],
        next_root: next_root, artifact_path: artifact_path, artifact_sha256: Digest::SHA256.hexdigest(artifact_bytes),
        native_request_id: @native_transport.request_ids.fetch('unscored-linked-visibility-repair'), feedback_target: feedback_path,
        retained_candidate_sha256: activation[:candidate_sha256], retained_source_digest: pins.fetch(feedback_path),
        invocation_sha256: mechanism.fetch(:defined_method_names).fetch(:sha256)
      )
      expect(helpers::RetentionDecision.gain_reported?(root: trial_root)).to include(reported: true, reason: :confirmed)
      expect(File).not_to exist(File.join(next_root, 'retention-use-confirmed.json'))

      # Resume the saved publication through its independent review and real
      # selection. Do not tick again into a new B comparison or transfer panel.
      resumed = linked_cycle_tick
      expect(resumed[:verification]).to include(qualified: true, approved: true), -> { linked_cycle_diagnostics(result: resumed).inspect }
      correction = resumed.fetch(:trace).fetch(:steps).find { |step| step[:step] == :local_correction }
      expect(correction).to include(generation_id: proposal[:generation_id], replayed: true)
      child = resumed.fetch(:adoption)
      expect(child).to include(parent_generation_id: reference[:generation_id], producer_generation_id: proposal[:generation_id])
      expect(resumed.dig(:handoff, :status)).to eq(:restart_required)
      selected = Legion::JSON.load(File.binread(child.fetch(:selection_path)))
      expect(selected).to include(generation_id: child[:generation_id], selection_id: child[:selection_id])
      child_manifest = Legion::JSON.load(File.binread(child.fetch(:selected_manifest_path)))
      expect(child_manifest[:parent_generation_id]).to eq(reference[:generation_id])
      expect(child_manifest.dig(:source_set, :transition, :parent_reference)).to eq(reference)
      expect(child[:source_digests].transform_keys(&:to_s).fetch(feedback_path)).to eq(pins.fetch(feedback_path))
      expect(requests.size).to eq(4)
      expect(reviews.size).to eq(4)
      expect(transfers.size).to eq(69)
      expect(File.binread(artifact_path)).to eq(artifact_bytes)
      expect(File.binread(use_path)).to eq(use_bytes)
      expect(File.binread(contract.fetch(:manifest_path))).to eq(literal_manifest)
      expect(File.binread(@legacy_contract.fetch(:manifest_path))).to eq(@legacy_manifest)
    end
  end

  context 'with a distinct visibility failure after both earlier episodes closed' do
    let(:builder) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingVisibility }

    before do
      @prior_episodes = [Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling,
                         Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingLiterals].map do |template|
        close_prior_visibility_episode(template: template)
      end
      entry = definition.slice(:id, :feature_set, :repository, :features).merge(builder: builder)
      stub_const('Legion::Extensions::MindGrowth::Contract::TemplateCatalog::ENTRIES', growth::Contract::TemplateCatalog.entries + [entry])
    end

    def prepare_prior_visibility_episode(template:)
      prior = template.const_get(:DEFINITION, false)
      catalog = Legion::Extensions::MindGrowth::Contract::TemplateCatalog
      unless catalog.entries.any? { |entry| entry[:id] == prior[:id] }
        entry = prior.slice(:id, :feature_set, :repository, :features).merge(builder: template)
        stub_const('Legion::Extensions::MindGrowth::Contract::TemplateCatalog::ENTRIES', catalog.entries + [entry])
      end
      preparation = helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: @root)
      readers = { review_outcomes: trigger }
      contracts = preparation.registered_contracts
      readers[:review_diagnostics] = preparation.diagnose(readers: readers, contracts: contracts)
      job = manager.dig(:local_verification, :enrollment, :job)
      candidates = helpers::GrowthScheduler.observations(job: job, root: @root, held: hold, readers: readers)
      feature = prior.fetch(:features).fetch('context')
      identity = ['operation', feature[:owner], feature[:method], prior[:repository]]
      identity << prior[:failure_episode] if prior[:failure_episode]
      target = candidates.find { |candidate| candidate[:identity] == identity }
      expect(target).not_to be_nil
      prepared = preparation.reconcile(candidates: [target], contracts: contracts, route: route, limits: manager.fetch(:canary_limits))
      expect(prepared.fetch(:records).first).to include(status: :ready)
      contract = prepared.fetch(:contracts).find { |row| row[:weakness_id] == target[:id] }
      expect(contract).not_to be_nil
      [contract, target, job, readers]
    end

    def close_prior_visibility_episode(template:)
      contract, target, job, readers = prepare_prior_visibility_episode(template: template)
      package = Dir.glob(File.join(contract.fetch(:package_path), '**', '*')).select { |path| File.file?(path) }.to_h do |path|
        [path, File.binread(path)]
      end
      helpers::GrowthScheduler.reconcile(job: job, root: @root, held: hold, readers: readers, registered_ids: [target[:id]])
      closed = { target[:id] => { status: :closed, reason: :continuation_rejected, reference: { kind: 'repair', id: 'b' * 64 } } }
      helpers::GrowthScheduler.reconcile(job: job, root: @root, held: hold, readers: readers,
                                         registered_ids: [target[:id]], dispositions: closed)
      { contract: contract, package: package }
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
      expect(document.dig(:evidence, :public_obligations).size).to eq(recipe.fetch(:checks).size)
      expect(arguments).to include(**route, maximum_attempts: 1, max_tokens: limit)
      replacement = recipe.fetch(:controls).fetch(:known_good)
      if role == :feedback && document.dig(:evidence, :sibling_api).include?(definition.dig(:causal, :expected_fact, :declaration))
        replacement = 'names = text.scan(/^ *def (?:self\.)?([a-z_]\w*[?!]?)/).flatten.reject { |name| name == \'reserve\' }'
      end
      reply(data: { edits: [{ path: feature[:path], before: selector[:text], after: replacement }] },
            id:   "unscored-visibility-repair-#{requests.size}")
    end

    def transfer_reply(arguments:)
      transfers << arguments
      raise 'spent transfer was dispatched again' if transfers.size > 69

      document = Legion::JSON.load(arguments.fetch(:messages).first.fetch(:content))
      cases = definition.fetch(:cases) + definition.fetch(:confirmation_cases)
      control = cases.find { |row| row.dig(:files, :source_file, :bytes) == document.fetch(:code) }
      raise 'unrecognized public visibility transfer source' unless control

      body = SiblingVisibilityCaseControls.body(case_id: control.fetch(:case_id),
                                                correct: !document.fetch(:evidence).fetch(:missing_methods).empty?)
      expect(arguments).to include(**route, maximum_attempts: 1, max_tokens: limit)
      reply(data: { body: body }, id: "unscored-visibility-transfer-#{transfers.size}")
    end

    it 'delivers the admitted difference to the adapter, completes cold comparison and confirmation, and preserves both closures' do
      pending 'Step07 positive comparison remains held until public canonical chat reports the selected serving revision'

      original_hold = File.binread(@hold_path)
      first = tick
      expect(first[:verification]).to include(status: :baseline_recorded, assessment_status: :failed)
      contract = helpers::ContractPreparation.new(source_root: CodegenSourceProject.root, root: @root).registered_contracts.find do |entry|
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
      comparator = Legion::Extensions::MindGrowth::Helpers::SiblingVisibilityComparisonInput
      declaration = definition.dig(:causal, :expected_fact, :declaration)
      expect(comparator.declaration_delta?(before: before, after: after, declaration: declaration)).to be(true)
      expect(comparator.unavailable_visibility_call?(declaration: declaration, facts: definition.dig(:causal, :fixture))).to be(true)
      native = Legion::Extensions::Eval::Helpers::ComparisonStore.read_only(root: File.join(trial_root, 'comparison'), bytes: 4_194_304)
      expect(native.read(name: 'decision.json').dig(:payload, :status)).to eq('win')
      expect(native.read(name: 'scorecard.json').dig(:payload, :lost_prior_positives).values).to all(be_empty)
      recovery = Legion::JSON.load(File.binread(File.join(trial_root, 'successor-recovery.json')))
      expect(recovery).to include(terminal: true, status: 'recovered', reason: 'original_behavior_restored')
      pids = %i[activation restart restoration].map { |key| recovery.fetch(key).fetch(:pid) }
      expect(pids.uniq.size).to eq(3)
      expect(pids).not_to include(Process.pid)
      expect(recovery.dig(:activation, :behavior)).to eq(recovery.dig(:restart, :behavior))
      expect(recovery.dig(:restoration, :behavior)).to eq(recovery.dig(:original, :behavior))
      expect(recovery.dig(:activation, :behavior)).not_to eq(recovery.dig(:original, :behavior))
      expect(helpers::RetentionDecision.gain_reported?(root: trial_root)).to include(reported: false, reason: :use_not_confirmed)
      scheduler = Legion::JSON.load(File.binread(File.join(@root, 'growth-scheduler.json')))
      @prior_episodes.each do |prior|
        expect(prior[:package].to_h { |path, _bytes| [path, File.binread(path)] }).to eq(prior[:package])
        closure = scheduler.fetch(:history).find { |row| row[:weakness_id] == prior[:contract][:weakness_id] }
        expect(closure.fetch(:disposition)).to include(status: 'closed', reason: 'continuation_rejected')
      end
      expect(File.binread(@hold_path)).to eq(original_hold)
    end
  end
end
