# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/candidate_verification'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateVerification, 'managed qualification' do
  subject(:verifier) { described_class.new }

  let(:assessment_ref) { 'assessment-001' }
  let(:assessment_digest) { 'a' * 64 }
  let(:binding) do
    { project_ref: 'project-001', request_ref: 'request-001', request_revision: 1, request_digest: 'b' * 64, scope_ref: 'scope-001' }
  end
  let(:context) { { principal_id: 'owner-001', principal_type: :human, tenant_id: 'tenant-001', task_id: 51 } }
  let(:artifact) do
    { schema_version: 2, assessment_status: 'assessed', verdict: 'pass', scope_ref: 'scope-001', operation_id: 'grade-001',
      input_digest: 'c' * 64, evaluator_ref: { reference: 'evaluator-001', digest: 'd' * 64 }, evaluator_digest: 'd' * 64,
      implementation_ref: { reference: 'implementation-001', digest: 'e' * 64 }, parent_ref: { reference: 'parent-001', digest: 'f' * 64 },
      checks: [{ id: 'behavior-001', status: 'passed' }], gained: ['behavior-001'], lost: [], retained: [], unknown: [],
      execution_refs: ['child-start-001'], evidence_kind: 'exec', source_set_digest: '1' * 64 }
  end
  let(:assessment) do
    { reference: assessment_ref, digest: assessment_digest, artifact: artifact, operation_id: 'grade-001', input_ref: 'grade-input-001',
      input_digest: 'c' * 64, effect: { reference: 'grade-effect-001', digest: '2' * 64, payload: { action: 'grade' } } }
  end
  let(:terminal) do
    binding.merge(success: true, status: 'task.completed', outcome: 'constructed', receipt_ref: 'result-001', receipt_digest: '3' * 64,
                  result: { claim: 'technical_result', outcome: 'constructed' }, effect: { reference: 'result-effect-001', digest: '4' * 64 },
                  root_task_id: 71, entry_binding: { invocation_ref: 81, invocation_digest: 'b' * 64,
                                                    scope_ref: 'scope-001', request_revision: 1, request_digest: 'b' * 64 }, assessment: assessment)
  end

  around do |example|
    Dir.mktmpdir('managed-qualification') do |directory|
      @root = File.realpath(directory)
      Legion::Settings.with_overlay(extensions: { mind_growth: { enabled: true, base_path: @root, canary: nil } }) { example.run }
    end
  end

  before do
    custody = { success: true, original: binding, task_context: context, custody: :fleet }
    allow(verifier).to receive(:resolve_project_custody).with(project_ref: 'project-001', request_ref: 'request-001').and_return(custody)
    allow(verifier).to receive(:managed_request_status)
      .with(project_ref: 'project-001', request_ref: 'request-001', task_context: context).and_return(terminal)
  end

  def import
    verifier.import_assessment(project_ref: 'project-001', request_ref: 'request-001', assessment_ref: assessment_ref, assessment_digest: assessment_digest)
  end

  def read_imported(result)
    Legion::JSON.load(File.binread(File.join(@root, "verification-record-#{result.fetch(:verification_id)}.json")))
  end

  it 'imports the original independent terminal grade without release approval or another execution' do
    result = import

    expect(result).to include(success: true, qualified: true, assessment_ref: assessment_ref, assessment_digest: assessment_digest)
    record = read_imported(result)
    expect(record).to include(schema_version: 2, record_kind: 'managed_qualification', qualified: true,
                              binding: binding.merge(custody: { kind: 'fleet', tenant_id: 'tenant-001' },
                                                     origin:  { invocation_ref: 81, invocation_digest: 'b' * 64 }),
                              assessment: assessment, terminal: terminal)
    expect(record).not_to have_key(:approved)
    expect(record).not_to have_key(:approval)
    expect(verifier.verified(verification_id: result[:verification_id])).to eq(record)
  end

  it 'recovers the same immutable imported identity on duplicate observations' do
    first = import

    expect(import).to eq(first)
    expect(Dir.glob(File.join(@root, 'verification-record-*.json')).size).to eq(1)
  end

  it 'records an authenticated negative without qualifying it' do
    artifact.merge!(verdict: 'fail', checks: [{ id: 'behavior-001', status: 'failed' }], gained: [], lost: ['behavior-001'])
    result = import

    expect(result).to include(success: true, qualified: false, reason: :assessment_not_qualified)
    expect(read_imported(result)).to include(qualified: false, assessment: assessment)
    expect(verifier.verified(verification_id: result[:verification_id])).to be_nil
  end

  it 'keeps unassessed and missing execution evidence unqualified despite a supplied pass' do
    artifact.merge!(assessment_status: 'unassessed', unknown: ['behavior-001'], execution_refs: [])

    expect(import).to include(success: true, qualified: false)
  end

  it 'does not treat a completed construction without an independent grade as qualification' do
    terminal.delete(:assessment)

    expect(import).to include(success: false, reason: :assessment_material_mismatch)
    expect(Dir.glob(File.join(@root, 'verification-record-*.json'))).to be_empty
  end

  it 'withholds qualification when a terminal result lacks its original native root binding' do
    terminal.delete(:entry_binding)

    expect(import).to include(success: false, reason: :terminal_result_mismatch)
    expect(Dir.glob(File.join(@root, 'verification-record-*.json'))).to be_empty
  end

  it 'refuses another request revision and does not publish an imported record' do
    terminal[:request_revision] = 2

    expect(import).to include(success: false, reason: :terminal_result_mismatch)
    expect(Dir.glob(File.join(@root, 'verification-record-*.json'))).to be_empty
  end

  it 'refuses another grade operation or input' do
    artifact[:operation_id] = 'other-grade-001'

    expect(import).to include(success: false, reason: :assessment_material_mismatch)
  end

  it 'rechecks original custody immediately before immutable publication' do
    changed = terminal.merge(receipt_digest: '5' * 64)
    allow(verifier).to receive(:managed_request_status).and_return(terminal, changed)

    expect(import).to include(success: false, reason: :terminal_result_changed)
    expect(Dir.glob(File.join(@root, 'verification-record-*.json'))).to be_empty
  end

  it 'withholds a saved qualification after withdrawal or a changed native terminal result' do
    result = import
    allow(verifier).to receive(:managed_request_status).and_return(success: false, status: 'unavailable', reason: :request_withdrawn)

    expect(verifier.verified(verification_id: result[:verification_id])).to be_nil
  end

  it 'refuses unknown record versions without changing their bytes' do
    result = import
    path = File.join(@root, "verification-record-#{result.fetch(:verification_id)}.json")
    bytes = Legion::JSON.dump(read_imported(result).merge(schema_version: 99))
    File.chmod(0o600, path)
    File.binwrite(path, bytes)

    expect(verifier.verified(verification_id: result[:verification_id])).to be_nil
    expect(File.binread(path)).to eq(bytes)
  end
end
