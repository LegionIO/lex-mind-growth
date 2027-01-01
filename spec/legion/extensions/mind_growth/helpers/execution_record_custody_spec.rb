# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/execution_record_custody'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ExecutionRecordCustody do
  let(:source) { "module Example\n  def self.call = false\nend\n" }
  let(:prelude) { "# frozen_string_literal: true\n" }
  let(:spec) { "RSpec.describe('example') { it('holds') { expect(Example.call).to be(true) } }\n" }
  let(:runner_sha) { Digest::SHA256.hexdigest('trusted spec runner') }
  let(:native_ids) { ['./spec/generated_spec.rb[1:1]', './spec/generated_spec.rb[1:2]'] }
  let(:mapping) do
    { source_sha256: sha(source), spec_sha256: sha(spec), prelude_sha256: sha(prelude),
      verifier_sha256: sha('trusted behavioral verifier'), case_manifest_sha256: sha('frozen controls'),
      required_example_count: 2, required_pending: 0, required_suite_errors: 0,
      required_checks: native_ids.each_with_index.map do |id, index|
        { check_id: "unit.#{index}", native_rspec_id: id, opaque_example_id: sha(Legion::JSON.dump([sha(spec), id])) }
      end }
  end
  let(:record) do
    bytes = Legion::JSON.dump(mapping)
    request = { mode: 'baseline', path: 'source.rb', prelude_sha256: sha(prelude), spec_sha256: sha(spec),
                suite_path: '/private/trusted/mapping.json', suite_sha256: sha(bytes) }
    { binding: { request: request, source_digests: { 'source.rb' => sha(source) },
                 verifier: { name: 'Legion::Extensions::Eval::Client#evaluate_behavior', source_sha256: sha('producer'),
                             runner: { path: '/private/trusted/spec_runner.rb', sha256: runner_sha } } },
      classification: 'independent_baseline', input_sources: { 'source.rb' => source },
      counts: { examples: 2, failures: 1, pending: 0 }, evaluation: { stages: { specs: stage } } }
  end

  def sha(bytes)
    Digest::SHA256.hexdigest(bytes)
  end

  def stage
    evidence = { code_sha256: sha("#{prelude}\n#{source}"), spec_sha256: sha(spec), report_sha256: sha('native report'), pid: 123, exit_code: 1,
                 counts: { examples: 2, passed: 1, failures: 1, pending: 0, errors: 0 },
                 examples: mapping[:required_checks].each_with_index.map do |row, index|
                   { id: row[:opaque_example_id], status: index.zero? ? 'failed' : 'passed' }
                 end }
    evidence[:evidence_sha256] = sha(Legion::JSON.dump(evidence))
    { passed: false, exit_code: 1, output: '2 examples, 1 failure', evidence: evidence }
  end

  def valid(mapping_bytes = Legion::JSON.dump(mapping), kind: 'evaluation')
    described_class.new.valid?(record: record, kind: kind, prelude: prelude, spec: spec, mapping: mapping_bytes, runner_sha256: runner_sha)
  end

  def reseal_evidence
    evidence = record[:evaluation][:stages][:specs][:evidence]
    evidence[:evidence_sha256] = sha(Legion::JSON.dump(evidence.except(:evidence_sha256)))
  end

  it 'accepts a baseline bound to native execution, original source, frozen suite and runner' do
    expect(valid).to be(true)
    decoded = Legion::JSON.load(Legion::JSON.dump(record))
    expect(described_class.new.valid?(record: decoded, kind: 'evaluation', prelude: prelude, spec: spec,
                                      mapping: Legion::JSON.dump(mapping), runner_sha256: runner_sha)).to be(true)
  end

  it 'accepts a complete passing behavioral execution without granting approval' do
    result = record[:evaluation][:stages][:specs]
    result.merge!(passed: true, exit_code: 0, output: '2 examples, 0 failures')
    result[:evidence][:exit_code] = 0
    result[:evidence][:counts].merge!(passed: 2, failures: 0)
    result[:evidence][:examples].each { |row| row[:status] = 'passed' }
    record[:counts][:failures] = 0
    reseal_evidence

    expect(valid).to be(true)
    expect(record).not_to have_key(:approved)
  end

  it 'rejects a changed source, prelude or spec even when execution otherwise passes custody' do
    record[:input_sources]['source.rb'] += '# changed'
    expect(valid).to be(false)
    record[:input_sources]['source.rb'] = source
    record[:binding][:request][:prelude_sha256] = sha('other prelude')
    expect(valid).to be(false)
    record[:binding][:request][:prelude_sha256] = sha(prelude)
    record[:binding][:request][:spec_sha256] = sha('other suite')
    expect(valid).to be(false)
  end

  it 'rejects execution for different assembled code and tampered native evidence' do
    record[:evaluation][:stages][:specs][:evidence][:code_sha256] = sha('substituted assembled source')
    reseal_evidence
    expect(valid).to be(false)
    record[:evaluation][:stages][:specs] = stage
    record[:evaluation][:stages][:specs][:evidence][:pid] = 456
    expect(valid).to be(false)
  end

  it 'rejects a substituted runner or wrong native entry point' do
    record[:binding][:verifier][:runner][:sha256] = sha('other runner')
    expect(valid).to be(false)
    record[:binding][:verifier][:runner][:sha256] = runner_sha
    record[:binding][:verifier][:name] = 'unrelated evaluator'
    expect(valid).to be(false)
  end

  it 'requires the exact raw mapping bytes for a baseline' do
    expect(valid(nil)).to be(false)
    expect(valid("#{Legion::JSON.dump(mapping)}\n")).to be(false)
  end

  it 'rejects a mapping for a different origin or suite' do
    mapping[:source_sha256] = sha('another origin')
    expect(valid).to be(false)
    mapping[:source_sha256] = sha(source)
    mapping[:spec_sha256] = sha('another spec')
    record[:binding][:request][:suite_sha256] = sha(Legion::JSON.dump(mapping))
    expect(valid).to be(false)
  end

  it 'rejects remapped or duplicate example identities even after recomputing evidence digests' do
    record[:evaluation][:stages][:specs][:evidence][:examples][0][:id] = sha('unrelated example')
    reseal_evidence
    expect(valid).to be(false)
    record[:evaluation][:stages][:specs] = stage
    record[:evaluation][:stages][:specs][:evidence][:examples][1][:id] = mapping[:required_checks][0][:opaque_example_id]
    reseal_evidence
    expect(valid).to be(false)
  end

  it 'rejects missing examples, pending tests and outside-example errors' do
    evidence = record[:evaluation][:stages][:specs][:evidence]
    evidence[:examples].pop
    reseal_evidence
    expect(valid).to be(false)
    record[:evaluation][:stages][:specs] = stage
    record[:evaluation][:stages][:specs][:evidence][:counts][:pending] = 1
    reseal_evidence
    expect(valid).to be(false)
    record[:evaluation][:stages][:specs] = stage
    record[:evaluation][:stages][:specs][:evidence][:counts][:errors] = 1
    reseal_evidence
    expect(valid).to be(false)
  end

  it 'reconciles the summary and top-level baseline counts with native rows' do
    record[:evaluation][:stages][:specs][:output] = '2 examples, 0 failures'
    expect(valid).to be(false)
    record[:evaluation][:stages][:specs][:output] = '2 examples, 1 failure'
    record[:counts][:failures] = 0
    expect(valid).to be(false)
    record.delete(:counts)
    expect(valid).to be(false)
  end

  it 'accepts actual candidate bytes while keeping the mapping tied to the original source' do
    candidate = source.sub('false', 'true')
    record[:candidate_sources] = { 'source.rb' => candidate }
    record[:binding][:candidate_digests] = { 'source.rb' => sha(candidate) }
    record[:binding][:request][:mode] = 'operator_control'
    record[:binding][:verifier][:name] = 'Legion::Extensions::Eval::Client#review_generated'
    record[:candidate] = record[:evaluation]
    evidence = record[:candidate][:stages][:specs][:evidence]
    evidence[:code_sha256] = sha("#{prelude}\n#{candidate}")
    reseal_evidence
    expect(valid(kind: 'verification')).to be(true)
  end

  context 'with a canonical raw baseline' do
    let(:dependencies) { Legion::JSON.dump({ schema_version: 1, readonly_sources: [] }) }
    let(:snapshot_helper_sha) { sha('canonical snapshot helper') }

    before do
      path = 'lib/example/target.rb'
      record[:binding][:request].merge!(path: path, source_layout: 'canonical', verification_dependencies_path: '/private/dependencies.json',
                                        verification_dependencies_sha256: sha(dependencies))
      record[:input_sources] = { path => source }
      record[:binding][:source_digests] = { path => sha(source) }
      record[:binding][:verifier][:source_snapshot] = { path: '/private/source_snapshot.rb', sha256: snapshot_helper_sha }
      record[:binding][:source_snapshot] = { target_path: path, raw_target_sha256: sha(source), raw_target_bytes: source.bytesize,
                                            source_digests: { path => sha(source) }, setup_sha256: sha(prelude) }
      evidence = record[:evaluation][:stages][:specs][:evidence]
      evidence[:code_sha256] = sha(source)
      evidence[:source_snapshot] = { target_path: path, source_digests: { path => sha(source) },
                                     setup_sha256: sha(prelude), loader_sha256: sha('native loader') }
      reseal_evidence
    end

    def raw_valid
      described_class.new.valid?(record: record, kind: 'evaluation', prelude: prelude, spec: spec, mapping: Legion::JSON.dump(mapping),
                                 runner_sha256: runner_sha, verification_dependencies: dependencies, snapshot_helper_sha256: snapshot_helper_sha)
    end

    it 'accepts the raw native code identity and rejects a flat wrapper mislabeled as raw' do
      expect(raw_valid).to be(true)
      record[:evaluation][:stages][:specs][:evidence][:code_sha256] = sha("#{prelude}\n#{source}")
      reseal_evidence
      expect(raw_valid).to be(false)
    end
  end

  context 'with an actual nonpromotable behavioral revision' do
    let(:seed) { source.sub('false', 'nil') }
    let(:corrected) { source.sub('false', 'true') }

    before do
      record[:classification] = 'behavioral_revision'
      record.merge!(qualified: true, approved: false, before_sources: { 'source.rb' => seed }, candidate_sources: { 'source.rb' => corrected })
      record[:binding][:before_digests] = { 'source.rb' => sha(seed) }
      record[:binding][:candidate_digests] = { 'source.rb' => sha(corrected) }
      record[:baseline] = behavior_execution(stage, passed: false)
      record[:baseline][:stages][:specs][:evidence][:code_sha256] = sha("#{prelude}\n#{seed}")
      seal(record[:baseline][:stages][:specs])
      passing = stage
      passing.merge!(passed: true, exit_code: 0, output: '2 examples, 0 failures')
      passing[:evidence].merge!(pid: 124, exit_code: 0, code_sha256: sha("#{prelude}\n#{corrected}"))
      passing[:evidence][:counts].merge!(passed: 2, failures: 0)
      passing[:evidence][:examples].each { |row| row[:status] = 'passed' }
      seal(passing)
      record[:candidate] = behavior_execution(passing, passed: true)
      record.delete(:evaluation)
    end

    def behavior_execution(measured, passed:)
      { passed: passed, stages: { syntax: { passed: true }, security: { passed: true }, specs: measured } }
    end

    def seal(measured)
      evidence = measured[:evidence]
      evidence[:evidence_sha256] = sha(Legion::JSON.dump(evidence.except(:evidence_sha256)))
    end

    it 'binds the actual failed seed separately from deployment base and never grants approval' do
      expect(seed).not_to eq(source)
      expect(valid(kind: 'verification')).to be(true)
      decoded = Legion::JSON.load(Legion::JSON.dump(record))
      expect(described_class.new.valid?(record: decoded, kind: 'verification', prelude: prelude, spec: spec,
                                        mapping: Legion::JSON.dump(mapping), runner_sha256: runner_sha)).to be(true)
      expect(record[:approved]).to be(false)
    end

    it 'refuses claimed approval or verdict fields on the behavioral path' do
      record[:approved] = true
      expect(valid(kind: 'verification')).to be(false)
      record[:approved] = false
      record[:candidate][:verdict] = 'approve'
      expect(valid(kind: 'verification')).to be(false)
      record[:candidate].delete(:verdict)
      record[:approval] = { passed: true }
      expect(valid(kind: 'verification')).to be(false)
      record.delete(:approval)
      record[:verdict] = 'approve'
      expect(valid(kind: 'verification')).to be(false)
    end

    it 'requires the exact behavioral class, request mode and native evaluator name' do
      record[:classification] = 'generated'
      expect(valid(kind: 'verification')).to be(false)
      record[:classification] = 'behavioral_revision'
      record[:binding][:verifier][:name] = 'Legion::Extensions::Eval::Client#review_generated'
      expect(valid(kind: 'verification')).to be(false)
      record[:binding][:verifier][:name] = 'Legion::Extensions::Eval::Client#evaluate_behavior'
      record[:binding][:request][:mode] = 'operator_control'
      expect(valid(kind: 'verification')).to be(false)
    end

    it 'rejects a missing or substituted seed and a baseline run against deployment bytes' do
      record[:before_sources] = nil
      expect(valid(kind: 'verification')).to be(false)
      record[:before_sources] = { 'source.rb' => source }
      expect(valid(kind: 'verification')).to be(false)
      record[:before_sources] = { 'source.rb' => seed }
      measured = record[:baseline][:stages][:specs]
      measured[:evidence][:code_sha256] = sha("#{prelude}\n#{source}")
      seal(measured)
      expect(valid(kind: 'verification')).to be(false)
    end

    it 'rejects inflated qualification while retaining an authentic failed correction as evidence' do
      measured = record[:candidate][:stages][:specs]
      measured.merge!(passed: false, exit_code: 1, output: '2 examples, 1 failure')
      measured[:evidence][:exit_code] = 1
      measured[:evidence][:counts].merge!(passed: 1, failures: 1)
      measured[:evidence][:examples].first[:status] = 'failed'
      record[:candidate][:passed] = false
      seal(measured)

      expect(valid(kind: 'verification')).to be(false)
      record[:qualified] = false
      expect(valid(kind: 'verification')).to be(true)
      expect(valid(nil, kind: 'verification')).to be(false)
    end
  end
end
