# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'legion/extensions/eval/canary/helpers/technical_event'
require 'legion/extensions/mind_growth/helpers/contract_preparation'
require 'legion/extensions/mind_growth/helpers/growth_scheduler'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ContractPreparation do
  let(:scheduler) { Legion::Extensions::MindGrowth::Helpers::GrowthScheduler }
  let(:registry) { Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial }
  let(:route) { { provider: 'vllm', instance: 'test-route', model: 'test-model' } }
  let(:limits) { { max_revisions: 1, max_recovery_attempts: 0, output_tokens: 2048 } }
  let(:repository) { 'LegionIO/lex-factory' }
  let(:revision) { 'd' * 40 }
  let(:target) do
    { repository: repository, revision: revision,
      owner: 'Legion::Extensions::Factory::Runners::Factory', method: 'run_pipeline',
      path: 'lib/legion/extensions/factory/runners/factory.rb' }
  end
  let(:job) do
    { canary:             { repository: 'LegionIO/lex-mind-growth' },
      local_adoption:     { feature_set: 'mind_growth_context_v3' },
      local_verification: { request: { trial_id: 'growth-v3-e9e0f4fc71247d6d',
                                       path:     'lib/legion/extensions/mind_growth/helpers/verification_request_input.rb' } } }
  end
  let(:held) { { reason: :continuation_rejected, reference: { kind: 'repair', id: 'a' * 64, record_sha256: 'b' * 64 } } }

  around do |example|
    Dir.mktmpdir('native-contract-preparation-') do |directory|
      @root = File.realpath(directory)
      @held_path = File.join(@root, 'successor-a-held.json')
      File.binwrite(@held_path, Legion::JSON.dump(held))
      @original_hold = File.binread(@held_path)
      example.run
    end
  end

  def finding(number: 41, failed: 1)
    source_id = "github:#{repository}:pull:#{number}"
    event = { source: 'github', repository: repository, kind: 'merged_pull_request', state: 'MERGED',
              number: number, title: 'Retain pipeline result', occurred_at: '2026-12-27T19:00:00Z',
              source_id: source_id, revision: revision, event_id: "#{source_id}:#{revision}",
              url: "https://github.com/#{repository}/pull/#{number}", closes: [], head_sha: 'e' * 40,
              origin_status: 'screened', changed_paths: [target[:path]],
              checks: { passed: 4, failed: failed, pending: 0, skipped: 0 } }
    Legion::Extensions::Eval::Canary::Helpers::TechnicalEvent.new.evaluate(repository: repository, events: [event], title_bytes: 256)
  end

  def observations(row:, targets: [])
    readers = { review_changes: { measured: true, reason: :observed, checks: [row], historical_checks: [] } }
    scheduler.observations(job: job, held: held, readers: readers, operation_targets: targets)
  end

  it 'preserves unsupported change evidence once across restart and wakes on a different change' do
    first_observation = observations(row: finding)
    first = described_class.new(source_root: CodegenSourceProject.root, root: @root).reconcile(candidates: first_observation, contracts: [], route: route,
                                                                                               limits: limits)
    expect(first).to include(success: true, contracts: [])
    expect(first.fetch(:records).first).to include(status: :awaiting_preparation, reason: :independent_template_required)
    expect(first[:records].first.dig(:observation, :evidence, :review_changes, :changed_paths)).to eq([target[:path]])
    path = Dir.glob(File.join(@root, 'contract-preparation', '*.json')).fetch(0)
    bytes = File.binread(path)
    inode = File.stat(path).ino

    replay = described_class.new(source_root: CodegenSourceProject.root, root: @root).reconcile(candidates: first_observation, contracts: [], route: route,
                                                                                                limits: limits)
    expect(replay[:records].first[:record_sha256]).to eq(first[:records].first[:record_sha256])
    expect(File.binread(path)).to eq(bytes)
    expect(File.stat(path).ino).to eq(inode)

    later = described_class.new(source_root: CodegenSourceProject.root, root: @root).reconcile(candidates: observations(row: finding(number: 42)),
                                                                                               contracts: [], route: route, limits: limits)
    expect(later[:records].first[:weakness_id]).not_to eq(first[:records].first[:weakness_id])
    expect(later[:records].first.dig(:observation, :evidence, :review_changes, :number)).to eq(42)
    expect(File.binread(path)).to eq(bytes)
    expect(File.binread(@held_path)).to eq(@original_hold)
    expect(File).not_to exist(File.join(@root, 'prepared-contracts'))
  end

  it 'joins only the exact screened revision to its registered operation' do
    row = finding
    candidates = observations(row: row, targets: [target])
    expect(candidates.fetch(0)[:identity]).to eq(['operation', target[:owner], target[:method], repository])
    expect(candidates.first.dig(:evidence, :review_changes, :evidence_id)).to eq(row[:evidence_id])
    expect(observations(row: row, targets: [target.merge(revision: 'f' * 40)]).first[:identity]).to eq(['change', repository, 41])
    expect(observations(row: row, targets: [target, target.merge(method: 'another_operation')]).first[:identity])
      .to eq(['change', repository, 41])
    expect(observations(row: finding(failed: 0), targets: [target])).to eq([])
  end

  it 'does not reopen a spent operation by adding the repository to its old identity' do
    contracts = registry.registered_contracts
    original = contracts.find { |contract| contract[:feature_set] == 'factory_context_v1' }
    expect(original).not_to be_nil
    candidates = observations(row: finding, targets: [target])
    expect(candidates.first[:id]).not_to eq(original[:weakness_id])

    result = described_class.new(source_root: CodegenSourceProject.root, root: @root).reconcile(candidates: candidates, contracts: contracts, route: route,
                                                                                                limits: limits)
    expect(result).to include(success: true, records: [], contracts: [])
    expect(File).not_to exist(File.join(@root, 'prepared-contracts'))
    expect(File.binread(@held_path)).to eq(@original_hold)
  end

  it 'does not create contracts from unconfirmed, recovered or identity-substituted observations' do
    observed = observations(row: finding).fetch(0)
    candidates = [observed.merge(confirmed: false), observed.merge(recovered: true), observed.merge(id: 'f' * 16)]
    result = described_class.new(source_root: CodegenSourceProject.root, root: @root).reconcile(candidates: candidates, contracts: [], route: route,
                                                                                                limits: limits)
    expect(result).to include(success: true, records: [], contracts: [])
    expect(File).not_to exist(File.join(@root, 'prepared-contracts'))
    expect(File.binread(@held_path)).to eq(@original_hold)
  end

  it 'does not prepare on installed bytes when a prior rollback cannot be authenticated' do
    family = 'codegen_sibling_v1'
    feature = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: family).fetch('context')
    finding = { runner_class: feature[:owner], function: feature[:method], failures: 3, evidence_ids: %w[first second] }
    readers = { review_outcomes: { measured: true, checks: [finding] } }
    candidates = scheduler.observations(job: job, held: held, readers: readers)
    preparation = described_class.new(source_root: CodegenSourceProject.root, root: @root, unavailable_feature_sets: [family])

    result = preparation.reconcile(candidates: candidates, contracts: [], route: route, limits: limits)
    expect(result.fetch(:records).first).to include(status: :awaiting_preparation, reason: :retained_parent_unavailable)
    expect(result.fetch(:contracts)).to be_empty
    expect(File).not_to exist(File.join(@root, 'prepared-contracts'))
  end

  it 'releases the preparation lock during materialization and holds an interrupted exact fingerprint' do
    feature = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'codegen_sibling_v1').fetch('context')
    trigger = { runner_class: feature[:owner], function: feature[:method], failures: 2, evidence_ids: ['a' * 64] }
    candidates = scheduler.observations(job: job, held: held, readers: { review_outcomes: { measured: true, checks: [trigger] } })
    selected = candidates.find { |candidate| candidate[:identity].size == 4 && candidate[:identity][1] == feature[:owner] }
    preparation = described_class.new(source_root: CodegenSourceProject.root, root: @root)
    allow(preparation).to receive(:materialize_template) do
      File.open(File.join(@root, 'contract-preparation', 'prepare.lock'), File::RDONLY | File::NOFOLLOW) do |file|
        expect(file.flock(File::LOCK_EX | File::LOCK_NB)).to be_truthy
      end
      peer = described_class.new(source_root: CodegenSourceProject.root, root: @root).reconcile(candidates: [selected], contracts: [], route: route,
                                                                                                limits: limits)
      expect(peer[:records].first).to include(status: :awaiting_preparation, reason: :preparation_return_unavailable)
      raise SystemExit, 1
    end

    expect { preparation.reconcile(candidates: [selected], contracts: [], route: route, limits: limits) }.to raise_error(SystemExit)
    replay = described_class.new(source_root: CodegenSourceProject.root, root: @root).reconcile(candidates: [selected], contracts: [], route: route,
                                                                                                limits: limits)
    expect(replay[:records].first).to include(status: :awaiting_preparation, reason: :preparation_return_unavailable)
    expect(preparation).to have_received(:materialize_template).once
  end

  it 'yields contradictory packages before reserving a valid nondefault historical fixture' do
    failures = { 'factory_context_v1' => 4, 'mind_growth_context_v2' => 3, 'mind_growth_context_v3' => 2 }
    contracts = registry.registered_contracts.select { |contract| failures.key?(contract[:feature_set]) }
    rows = contracts.map do |contract|
      { runner_class: contract[:weakness][:owner], function: contract[:weakness][:method],
        failures: failures.fetch(contract[:feature_set]), evidence_ids: %w[fixture-first fixture-second] }
    end
    readers = { review_outcomes: { measured: true, reason: :observed, checks: rows, recoveries: [] } }
    closed_job = {
      canary:             { repository: 'LegionIO/lex-mind-growth' },
      local_adoption:     { feature_set: 'mind_growth_context_v1' },
      local_verification: { request: { path: 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb' } }
    }
    candidates = scheduler.observations(job: closed_job, held: held, readers: readers)
    factory = contracts.find { |contract| contract[:feature_set] == 'factory_context_v1' }
    governance = contracts.find { |contract| contract[:feature_set] == 'mind_growth_context_v2' }
    runnable = contracts.find { |contract| contract[:feature_set] == 'mind_growth_context_v3' }
    expect(candidates.first[:id]).to eq(factory[:weakness_id])
    configured = { enabled: true, autonomous_build: true, local_verification: { input_action: 'preview' } }
    preparation = described_class.new(source_root: CodegenSourceProject.root, root: @root)
    dispositions = preparation.assess_registered(contracts: contracts, candidates: candidates, configured: configured)
    expect(dispositions.fetch(factory[:weakness_id])).to include(status: :awaiting_preparation, reason: :invalid_successor_contract)
    expect(dispositions.fetch(governance[:weakness_id])).to include(status: :awaiting_preparation, reason: :invalid_successor_contract)
    expect(dispositions).not_to have_key(runnable[:weakness_id])

    scheduled = scheduler.reconcile(job: closed_job, root: @root, held: held, readers: readers, dispositions: dispositions,
                                    registered_ids: contracts.map { |contract| contract[:weakness_id] })
    expect(scheduled.dig(:state, :reserved, :id)).to eq(runnable[:weakness_id])
    expect(scheduled.dig(:state, :reserved, :rank)).to eq(3)
    repeated = described_class.new(source_root: CodegenSourceProject.root, root: @root).assess_registered(contracts: contracts.reverse, candidates: candidates,
                                                                                                          configured: configured)
    expect(repeated).to eq(dispositions)
    expect(File.binread(@held_path)).to eq(@original_hold)
    expect(Dir.glob(File.join(@root, '**', 'repair-*.json'))).to eq([])
  end

  it 'does not suppress an unspent four-part original when a distinct five-part episode exists for the same owner' do
    sibling_def = Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling::DEFINITION
    feature = sibling_def.fetch(:features).fetch('context')
    episode_weakness = { owner: feature[:owner], method: feature[:method], failure_episode: 'heredoc_pseudo_declaration_v1' }
    episode_contract = { weakness_id: 'episode00000001', feature_set: 'codegen_sibling_v1', weakness: episode_weakness }
    trigger = { runner_class: feature[:owner], function: feature[:method], failures: 2, evidence_ids: ['a' * 64, 'b' * 64] }
    readers = { review_outcomes: { measured: true, checks: [trigger] } }
    candidates = scheduler.observations(job: job, held: held, readers: readers)
    original = candidates.find { |c| c[:identity].size == 4 && c[:identity][1] == feature[:owner] }
    expect(original).not_to be_nil

    preparation = described_class.new(source_root: CodegenSourceProject.root, root: @root)
    result = preparation.reconcile(candidates: [original], contracts: [episode_contract], route: route, limits: limits)
    expect(result).to include(success: true)
    expect(result.fetch(:records).first).to include(weakness_id: original[:id])
    expect(result.fetch(:records).first[:reason]).not_to eq(:independent_template_required)
    expect(File.binread(@held_path)).to eq(@original_hold)
  end

  it 'stops preparation when a registered eligible contract is encountered in rank order' do
    feature = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'codegen_sibling_v1').fetch('context')
    trigger = { runner_class: feature[:owner], function: feature[:method], failures: 3, evidence_ids: ['c' * 64, 'd' * 64] }
    readers = { review_outcomes: { measured: true, checks: [trigger] } }
    candidates = scheduler.observations(job: job, held: held, readers: readers)
    registered = candidates.find { |c| c[:identity].size == 4 && c[:identity][1] == feature[:owner] }
    expect(registered).not_to be_nil

    change_row = finding(number: 99)
    lower_candidates = observations(row: change_row)
    expect(lower_candidates).not_to be_empty

    known_contract = { weakness_id: registered[:id], feature_set: 'codegen_sibling_v1',
                       weakness: { owner: feature[:owner], method: feature[:method] } }
    combined = [registered] + lower_candidates
    preparation = described_class.new(source_root: CodegenSourceProject.root, root: @root)
    result = preparation.reconcile(candidates: combined, contracts: [known_contract], route: route, limits: limits)
    expect(result).to include(success: true)
    expect(result.fetch(:records)).to be_empty
    expect(File).not_to exist(File.join(@root, 'prepared-contracts'))
    expect(File.binread(@held_path)).to eq(@original_hold)
  end

  it 'returns a durable refusal when parent features are unavailable during registered preflight' do
    contracts = registry.registered_contracts
    runnable = contracts.find { |contract| contract[:feature_set] == 'mind_growth_context_v3' }
    expect(runnable).not_to be_nil
    candidates = [{ id: runnable.fetch(:weakness_id) }]
    configured = { enabled: true, autonomous_build: true, local_verification: { input_action: 'preview' } }
    preparation = described_class.new(source_root: CodegenSourceProject.root, root: @root, unavailable_feature_sets: [runnable[:feature_set]])
    dispositions = preparation.assess_registered(contracts: [runnable], candidates: candidates, configured: configured)
    expect(dispositions.fetch(runnable[:weakness_id])).to include(status: :awaiting_preparation, reason: :restored_parent_unavailable)
    expect(dispositions.dig(runnable[:weakness_id], :reference, :id)).to match(/\A[0-9a-f]{64}\z/)
    repeated = described_class.new(source_root: CodegenSourceProject.root, root: @root, unavailable_feature_sets: [runnable[:feature_set]])
                              .assess_registered(contracts: [runnable], candidates: candidates, configured: configured)
    expect(repeated).to eq(dispositions)
    expect(File.binread(@held_path)).to eq(@original_hold)
  end

  it 'does not enroll a package prepared against a different implementation tree' do
    original = registry.registered_contracts.find { |contract| contract[:feature_set] == 'mind_growth_context_v3' }
    historical = original.merge(gem_root: @root)
    id = original.fetch(:weakness_id)
    result = described_class.new(source_root: CodegenSourceProject.root, root: @root).assess_registered(contracts: [historical], candidates: [{ id: id }],
                                                                                                        configured: {})

    expect(result.fetch(id)).to include(status: :awaiting_preparation, reason: :stale_parent)
    expect(File).not_to exist(File.join(@root, "growth-contract-validation-#{id}.json"))
  end

  it 'skips blocked candidates and yields past them to eligible lower-ranked work' do
    feature = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'codegen_sibling_v1').fetch('context')
    trigger = { runner_class: feature[:owner], function: feature[:method], failures: 5, evidence_ids: ['e' * 64] }
    readers = { review_outcomes: { measured: true, checks: [trigger] } }
    candidates = scheduler.observations(job: job, held: held, readers: readers)
    higher = candidates.find { |c| c[:identity].size == 4 && c[:identity][1] == feature[:owner] }
    expect(higher).not_to be_nil

    lower_row = finding(number: 50)
    lower_candidates = observations(row: lower_row)
    expect(lower_candidates).not_to be_empty

    combined = [higher] + lower_candidates
    blocked = [higher[:id]]
    preparation = described_class.new(source_root: CodegenSourceProject.root, root: @root)
    result = preparation.reconcile(candidates: combined, contracts: [], route: route, limits: limits, blocked_ids: blocked)
    expect(result).to include(success: true)
    expect(result.fetch(:records)).not_to be_empty
    expect(result[:records].first[:weakness_id]).to eq(lower_candidates.first[:id])
    expect(File.binread(@held_path)).to eq(@original_hold)
  end

  it 'reproduces a dependency fault on the installed parent from a carried native wakeup alone' do
    preparation = described_class.new(source_root: CodegenSourceProject.root, root: @root)
    entry = Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling::DEFINITION
    trigger = entry.fetch(:diagnostic_triggers).first.merge(failures: 2, evidence_ids: ['a' * 64], carried: true)
    expect(preparation.diagnose(readers: {}, triggers: { 'nonexistent-template-id' => trigger })).to be_nil
    result = preparation.diagnose(readers: {}, triggers: { entry.fetch(:id) => trigger })
    feature = entry.fetch(:features).fetch('context')
    expect(result.fetch(:checks)).to contain_exactly(include(runner_class: feature[:owner], function: feature[:method], repository: entry[:repository]))
    expect(result.fetch(:diagnostics)).to contain_exactly(include(status: :reproduced))
    expect(File.binread(@held_path)).to eq(@original_hold)
  end
end
