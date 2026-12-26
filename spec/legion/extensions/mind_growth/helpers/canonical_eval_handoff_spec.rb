# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/canonical_eval_handoff'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CanonicalEvalHandoff do
  let(:target) { 'lib/example/target.rb' }
  let(:source) { 'module CanonicalHandoffExample; end' }
  let(:setup) { { source: '# dependency setup', sha256: sha('# dependency setup') } }
  let(:contexts) { { 'lib/example/readonly.rb' => { source: '# readonly', sha256: sha('# readonly') } } }
  let(:request) { { mode: 'baseline', path: target, source_layout: 'canonical' } }

  def sha(value) = Digest::SHA256.hexdigest(value)

  def execution
    evidence = { pid: 123, exit_code: 1, code_sha256: sha(source), spec_sha256: sha('suite'), report_sha256: sha('report'),
                 counts: { examples: 2, passed: 1, failures: 1, pending: 0, errors: 0 },
                 examples: [{ id: sha('first'), status: 'failed' }, { id: sha('second'), status: 'passed' }],
                 source_snapshot: { target_path: target, source_digests: { target => sha(source) },
                                    setup_sha256: setup[:sha256], loader_sha256: sha('loader') } }
    seal(evidence)
    { passed: false, stages: { specs: { passed: false, exit_code: 1, output: '2 examples, 1 failure', evidence: evidence } } }
  end

  def seal(evidence)
    evidence[:evidence_sha256] = sha(Legion::JSON.dump(evidence.except(:evidence_sha256)))
  end

  it 'builds separate raw arms against their own authenticated target digests' do
    before = described_class.new.build(request: request, sources: { target => source }, expected_sha256: sha(source),
                                       readonly_sources: contexts, setup: setup)
    changed = "#{source}\n# changed target"
    after = described_class.new.build(request: request, sources: { target => changed }, expected_sha256: sha(changed),
                                      readonly_sources: contexts, setup: setup)
    expect(before[:code]).to eq(source)
    expect(after[:code]).to eq(changed)
    expect(after[:source_snapshot]).to eq(before[:source_snapshot])
    expect(after[:source_snapshot]).not_to equal(before[:source_snapshot])
    expect(described_class.new.build(request: request, sources: { target => changed }, expected_sha256: sha(source),
                                     readonly_sources: contexts, setup: setup)).to be_nil
  end

  it 'matches authentic source, suite, failing IDs and snapshot independently of PID' do
    prior = execution
    actual = Legion::JSON.load(Legion::JSON.dump(prior))
    actual[:stages][:specs][:evidence][:pid] = 456
    seal(actual[:stages][:specs][:evidence])
    expect(described_class.new.matches_before?(actual: actual, expected: prior)).to be(true)
    actual[:stages][:specs][:evidence][:code_sha256] = sha('different source')
    seal(actual[:stages][:specs][:evidence])
    expect(described_class.new.matches_before?(actual: actual, expected: prior)).to be(false)
  end

  it 'refuses changed setup or IDs despite identical counts' do
    prior = execution
    actual = execution
    actual[:stages][:specs][:evidence][:source_snapshot][:setup_sha256] = sha('different setup')
    seal(actual[:stages][:specs][:evidence])
    expect(described_class.new.matches_before?(actual: actual, expected: prior)).to be(false)
    actual = execution
    actual[:stages][:specs][:evidence][:examples].first[:id] = sha('different requirement')
    seal(actual[:stages][:specs][:evidence])
    expect(described_class.new.matches_before?(actual: actual, expected: prior)).to be(false)
  end

  it 'refuses an unexpectedly passing before arm' do
    actual = execution
    actual[:passed] = true
    expect(described_class.new.matches_before?(actual: actual, expected: execution)).to be(false)
  end
end
