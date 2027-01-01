# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/spec_execution_custody'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SpecExecutionCustody do
  let(:code_sha) { Digest::SHA256.hexdigest('unit source') }
  let(:spec_sha) { Digest::SHA256.hexdigest('unit tests') }
  let(:evidence) do
    { code_sha256: code_sha, spec_sha256: spec_sha, report_sha256: 'a' * 64, pid: 123, exit_code: 1,
      counts: { examples: 3, passed: 2, failures: 1, pending: 0, errors: 0 },
      examples: Array.new(3) { |index| { id: Digest::SHA256.hexdigest("unit-#{index}"), status: index.zero? ? 'failed' : 'passed' } } }
  end

  def stage
    evidence[:evidence_sha256] = Digest::SHA256.hexdigest(Legion::JSON.dump(evidence.except(:evidence_sha256)))
    { passed: false, exit_code: 1, evidence: evidence }
  end

  def valid(record = stage)
    described_class.new.valid?(stage: record, code_sha256: code_sha, spec_sha256: spec_sha)
  end

  it 'accepts reconciled, identity-bound native failure evidence' do
    expect(valid).to be(true)
  end

  it 'rejects source, spec and evidence digest substitution' do
    record = stage
    record[:evidence][:code_sha256] = 'b' * 64
    expect(valid(record)).to be(false)
  end

  it 'rejects pending cases, outside-example errors and duplicate public identities' do
    evidence[:counts][:pending] = 1
    expect(valid).to be(false)
    evidence[:counts][:pending] = 0
    evidence[:counts][:errors] = 1
    expect(valid).to be(false)
    evidence[:counts][:errors] = 0
    evidence[:examples][1][:id] = evidence[:examples][0][:id]
    expect(valid).to be(false)
  end

  it 'rejects incomplete or inconsistent process and result evidence' do
    evidence[:pid] = 0
    expect(valid).to be(false)
    evidence[:pid] = 123
    evidence[:counts][:passed] = 3
    expect(valid).to be(false)
  end
end
