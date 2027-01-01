# frozen_string_literal: true

require 'English'
require 'tmpdir'
require 'fileutils'
require 'legion/extensions/mind_growth/helpers/diagnostic_observations'

# Minimal compiled builder for diagnostic observation testing.
# Mirrors the shape of real template DEFINITION without coupling to specific templates.
module DiagnosticTestBuilder
  DEFINITION = {
    id:                  'diag-test-v1',
    feature_set:         'diag_test_v1',
    repository:          'TestOrg/diag-repo',
    features:            {
      'context' => { path: 'lib/test/context.rb', feature: 'context',
                     owner: 'Test::Runners::Analyzer', method: 'analyze' }
    },
    diagnostic_triggers: [
      { runner_class: 'Test::Factory::Runners::Pipeline', function: 'run_pipeline' }
    ]
  }.freeze
end

RSpec.describe Legion::Extensions::MindGrowth::Helpers::DiagnosticObservations do
  let(:now) { Time.now.to_i }
  let(:catalog) do
    [{ id: 'diag-test-v1', feature_set: 'diag_test_v1', repository: 'TestOrg/diag-repo',
       features: DiagnosticTestBuilder::DEFINITION[:features], builder: DiagnosticTestBuilder }]
  end
  let(:change_target) do
    { repository: 'TestOrg/diag-repo', revision: 'd' * 40,
      owner: 'Test::Runners::Analyzer', method: 'analyze', path: 'lib/test/context.rb' }
  end

  around do |example|
    Dir.mktmpdir('diagnostic-obs-') do |dir|
      @root = File.realpath(dir)
      FileUtils.chmod(0o700, @root)
      example.run
    end
  end

  def instance(root: @root)
    described_class.new(root: root)
  end

  def technical_check(failures: 2, evidence_ids: nil, latest_at: nil, **extra)
    ids = evidence_ids || (1..failures).map { |n| n.to_s(16).rjust(64, '0') }
    { runner_class: 'Test::Factory::Runners::Pipeline', function: 'run_pipeline',
      failures: failures, evidence_ids: ids, latest_at: latest_at || now }.merge(extra)
  end

  def workflow_check(relationship_id: 5, task_ids: [17, 23], failures: 2, latest_at: nil, **extra)
    { runner_class: 'Test::Runners::Analyzer', function: 'analyze',
      failures: failures, latest_at: latest_at || now,
      review_task_id: 100, synapse_id: 10, relationship_id: relationship_id,
      task_ids: task_ids }.merge(extra)
  end

  def change_check(number: 42, **extra)
    { kind: 'merged_pull_request', verified: true, score: 0.0,
      success: false, status: 'task.failed', origin_status: 'screened',
      repository: 'TestOrg/diag-repo', revision: 'd' * 40, head_sha: 'e' * 40,
      evidence_id: "ev-#{number}", source_id: "src-#{number}", number: number,
      checks: { passed: 4, failed: 1, pending: 0, skipped: 0 },
      changed_paths: ['lib/test/context.rb'] }.merge(extra)
  end

  def outcomes(checks: [], recoveries: [])
    { measured: true, success: true, reason: :observed, checks: checks, recoveries: recoveries,
      invocation_count: checks.size, failure_count: checks.count { |c| c[:failures].to_i.positive? } }
  end

  def workflow(checks: [], recoveries: [])
    { measured: true, success: true, reason: :observed, checks: checks, recoveries: recoveries }
  end

  def changes(checks: [], historical_checks: [], eligibility: [])
    { measured: true, success: true, reason: :observed, checks: checks, recoveries: [],
      historical_checks: historical_checks, eligibility: eligibility }
  end

  def unavailable(reason: :unavailable)
    { measured: false, success: false, reason: reason, checks: [], recoveries: [] }
  end

  it 'selects a technical outcome trigger with the diagnostic_trigger-compatible shape' do
    check = technical_check
    readers = { review_outcomes: outcomes(checks: [check]) }
    result = instance.capture(readers: readers, catalog: catalog, operation_targets: [])

    expect(result).to have_key('diag-test-v1')
    row = result['diag-test-v1']
    expect(row[:trigger_type]).to eq('technical_outcome')
    expect(row[:reader]).to eq(:review_outcomes)
    expect(row[:carried]).to eq(false)
    # ContractPreparation#diagnostic_trigger shape requirements:
    expect(row[:runner_class]).to eq('Test::Factory::Runners::Pipeline')
    expect(row[:function]).to eq('run_pipeline')
    expect(row[:failures]).to eq(2)
    expect(row[:evidence_ids]).to all(match(/\A[0-9a-f]{64}\z/))
    expect(row[:reader_status]).to include(measured: true, reason: :observed)
  end

  it 'selects a no-repository workflow episode with native relationship lineage' do
    check = workflow_check
    readers = { review_workflow: workflow(checks: [check]) }
    result = instance.capture(readers: readers, catalog: catalog, operation_targets: [])

    expect(result).to have_key('diag-test-v1')
    row = result['diag-test-v1']
    expect(row[:trigger_type]).to eq('workflow_episode')
    expect(row[:reader]).to eq(:review_workflow)
    expect(row[:runner_class]).to eq('Test::Runners::Analyzer')
    expect(row[:function]).to eq('analyze')
    expect(row[:relationship_id]).to eq(5)
    expect(row[:task_ids]).to eq([17, 23])
    expect(row).not_to have_key(:repository)
    expect(row).not_to have_key(:origin_status)
    expect(row[:carried]).to eq(false)
  end

  it 'requires screened origin_status on repository-scoped workflow episodes' do
    screened = workflow_check(repository: 'TestOrg/diag-repo', origin_status: 'screened')
    unscreened = workflow_check(latest_at: now + 1, repository: 'TestOrg/diag-repo', origin_status: 'unverified')
    readers = { review_workflow: workflow(checks: [screened, unscreened]) }
    result = instance.capture(readers: readers, catalog: catalog, operation_targets: [])

    row = result['diag-test-v1']
    expect(row[:origin_status]).to eq('screened')
    expect(row[:repository]).to eq('TestOrg/diag-repo')
  end

  it 'selects a repository change trigger when ChangeOperation resolves to a registered feature' do
    readers = { review_changes: changes(checks: [change_check]) }
    result = instance.capture(readers: readers, catalog: catalog, operation_targets: [change_target])

    expect(result).to have_key('diag-test-v1')
    row = result['diag-test-v1']
    expect(row[:trigger_type]).to eq('repository_change')
    expect(row[:reader]).to eq(:review_changes)
    expect(row[:number]).to eq(42)
    expect(row[:repository]).to eq('TestOrg/diag-repo')
    expect(row[:revision]).to eq('d' * 40)
    expect(row[:origin_status]).to eq('screened')
    expect(row[:carried]).to eq(false)
  end

  it 'rejects ambiguous changes that resolve to multiple targets' do
    second = change_target.merge(method: 'other_method')
    readers = { review_changes: changes(checks: [change_check]) }
    result = instance.capture(readers: readers, catalog: catalog, operation_targets: [change_target, second])

    expect(result).not_to have_key('diag-test-v1')
  end

  it 'selects the most recent observation across readers for the same template' do
    tech = technical_check(latest_at: now - 100)
    wf = workflow_check(latest_at: now)
    readers = { review_outcomes: outcomes(checks: [tech]), review_workflow: workflow(checks: [wf]) }
    result = instance.capture(readers: readers, catalog: catalog, operation_targets: [])

    expect(result['diag-test-v1'][:trigger_type]).to eq('workflow_episode')
  end

  it 'marks a technical failure as resolved when recovery arrives and excludes it from selection' do
    check = technical_check
    readers = { review_outcomes: outcomes(checks: [check]) }
    first = instance.capture(readers: readers, catalog: catalog, operation_targets: [])
    expect(first).to have_key('diag-test-v1')

    recovery = { runner_class: check[:runner_class], function: check[:function],
                 evidence_ids: check[:evidence_ids], recovery_id: 'c' * 64 }
    recovered_readers = { review_outcomes: outcomes(checks: [check], recoveries: [recovery]) }
    second = instance.capture(readers: recovered_readers, catalog: catalog, operation_targets: [])
    expect(second).not_to have_key('diag-test-v1')
  end

  it 'marks a workflow failure as resolved when recovery arrives and excludes it from selection' do
    check = workflow_check(latest_at: now - 1)
    readers = { review_workflow: workflow(checks: [check]) }
    first = instance.capture(readers: readers, catalog: catalog, operation_targets: [])
    expect(first).to have_key('diag-test-v1')

    recovery = check.merge(recovery_id: 99, latest_at: now)
    recovered_readers = { review_workflow: workflow(recoveries: [recovery]) }
    second = instance.capture(readers: recovered_readers, catalog: catalog, operation_targets: [])
    expect(second).not_to have_key('diag-test-v1')
  end

  it 'preserves an unrecovered reader slot when only another reader recovers' do
    tech = technical_check(latest_at: now - 50)
    wf = workflow_check(latest_at: now)
    readers = { review_outcomes: outcomes(checks: [tech]),
                review_workflow: workflow(checks: [wf]) }
    first = instance.capture(readers: readers, catalog: catalog, operation_targets: [])
    expect(first['diag-test-v1'][:trigger_type]).to eq('workflow_episode')

    tech_recovery = { runner_class: tech[:runner_class], function: tech[:function],
                      evidence_ids: tech[:evidence_ids], recovery_id: 'c' * 64 }
    partial = { review_outcomes: outcomes(checks: [tech], recoveries: [tech_recovery]),
                review_workflow: workflow(checks: [wf]) }
    second = instance.capture(readers: partial, catalog: catalog, operation_targets: [])
    expect(second).to have_key('diag-test-v1')
    expect(second['diag-test-v1'][:trigger_type]).to eq('workflow_episode')
  end

  it 'carries observations across new helper instances when reader is temporarily unavailable' do
    readers = { review_outcomes: outcomes(checks: [technical_check]) }
    first = instance.capture(readers: readers, catalog: catalog, operation_targets: [])
    expect(first['diag-test-v1'][:carried]).to eq(false)

    empty_readers = { review_outcomes: unavailable }
    second = described_class.new(root: @root).capture(readers: empty_readers, catalog: catalog, operation_targets: [])
    expect(second).to have_key('diag-test-v1')
    expect(second['diag-test-v1'][:carried]).to eq(true)
    expect(second['diag-test-v1'][:runner_class]).to eq('Test::Factory::Runners::Pipeline')
    expect(second['diag-test-v1'][:reader_status]).to include(measured: false)
    expect(second['diag-test-v1'][:observed_reader_status]).to include(measured: true, reason: :observed)
  end

  it 'does not duplicate triggers when the same evidence appears in consecutive ticks' do
    check = technical_check
    readers = { review_outcomes: outcomes(checks: [check]) }
    first = instance.capture(readers: readers, catalog: catalog, operation_targets: [])
    second = instance.capture(readers: readers, catalog: catalog, operation_targets: [])

    expect(first['diag-test-v1'][:evidence_ids]).to eq(second['diag-test-v1'][:evidence_ids])
    expect(second['diag-test-v1'][:carried]).to eq(false)
  end

  it 'preserves the original observation when the same evidence appears with different metadata' do
    check = technical_check(failures: 2)
    readers1 = { review_outcomes: outcomes(checks: [check]) }
    instance.capture(readers: readers1, catalog: catalog, operation_targets: [])

    modified = check.merge(failures: 99)
    readers2 = { review_outcomes: outcomes(checks: [modified]) }
    second = instance.capture(readers: readers2, catalog: catalog, operation_targets: [])

    expect(second['diag-test-v1'][:failures]).to eq(2)
    expect(second['diag-test-v1'][:carried]).to eq(true)
  end

  it 'strips extra fields not in the typed field set' do
    check = technical_check.merge(user: 'private_user', payload: 'secret_data', extra_field: 42)
    readers = { review_outcomes: outcomes(checks: [check]) }
    result = instance.capture(readers: readers, catalog: catalog, operation_targets: [])

    row = result['diag-test-v1']
    expect(row).not_to have_key(:user)
    expect(row).not_to have_key(:payload)
    expect(row).not_to have_key(:extra_field)
    # trigger_type, reader, reader_status, observed_reader_status, carried are added by selected()
    allowed = described_class::TECHNICAL_FIELDS + %i[trigger_type reader reader_status observed_reader_status carried]
    expect(row.keys - allowed).to be_empty
  end

  it 'withdraws a carried observation when its reader is explicitly disabled' do
    readers = { review_outcomes: outcomes(checks: [technical_check]) }
    instance.capture(readers: readers, catalog: catalog, operation_targets: [])

    disabled = { review_outcomes: { measured: false, success: false, reason: :disabled, checks: [], recoveries: [] } }
    second = described_class.new(root: @root).capture(readers: disabled, catalog: catalog, operation_targets: [])
    expect(second).not_to have_key('diag-test-v1')
  end

  it 'discards carried state when the template binding changes' do
    readers = { review_outcomes: outcomes(checks: [technical_check]) }
    instance.capture(readers: readers, catalog: catalog, operation_targets: [])

    modified = catalog.map do |entry|
      entry.merge(features: entry[:features].merge('extra' => { path: 'lib/extra.rb', owner: 'Other', method: 'x' }))
    end
    empty_readers = { review_outcomes: unavailable }
    second = described_class.new(root: @root).capture(readers: empty_readers, catalog: modified, operation_targets: [])
    expect(second).not_to have_key('diag-test-v1')
  end

  it 'rejects a symlinked root directory' do
    Dir.mktmpdir('diagnostic-link-target-') do |real_dir|
      FileUtils.chmod(0o700, real_dir)
      link = File.join(Dir.tmpdir, "diagnostic-obs-link-#{$PROCESS_ID}")
      begin
        File.symlink(real_dir, link)
        expect { described_class.new(root: link) }.to raise_error(IOError, /invalid diagnostic root/)
      ensure
        File.unlink(link) if File.symlink?(link)
      end
    end
  end

  it 'propagates store failures as exceptions rather than returning measured-empty' do
    readers = { review_outcomes: outcomes(checks: [technical_check]) }
    instance.capture(readers: readers, catalog: catalog, operation_targets: [])

    # Corrupt the state file
    File.write(File.join(@root, described_class::STATE_FILE), 'invalid json!!')
    expect { described_class.new(root: @root).capture(readers: readers, catalog: catalog, operation_targets: []) }
      .to raise_error(Legion::JSON::ParseError)
  end

  it 'retains technical observations with task diagnostics in their exact cited shape' do
    observations = [
      { id: 1.to_s(16).rjust(64, '0'), outcome_code: 'validation_failed',
        task_reference: { task_id: 1, attempt_id: 'attempt-1', scope_sha256: 'a' * 64 } }
    ]
    check = technical_check(failures: 1, evidence_ids: [1.to_s(16).rjust(64, '0')],
                            observations: observations, attempts: 3, coverage: 0.333)
    readers = { review_outcomes: outcomes(checks: [check]) }
    result = instance.capture(readers: readers, catalog: catalog, operation_targets: [])

    row = result['diag-test-v1']
    expect(row[:observations]).to eq(observations)
    expect(row[:attempts]).to eq(3)
    expect(row[:coverage]).to eq(0.333)
  end
end
