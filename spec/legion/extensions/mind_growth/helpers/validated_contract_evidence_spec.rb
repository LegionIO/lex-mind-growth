# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial, '.evaluation_evidence' do
  let(:source) { "module Example\nend\n" }
  let(:spec_digest) { 'c' * 64 }
  let(:checks) { { './spec/generated_spec.rb[1:1]' => 'passed', './spec/generated_spec.rb[1:2]' => 'failed' } }
  let(:snapshot) { { source_snapshot: { source_digests: { 'lib/example.rb' => Digest::SHA256.hexdigest(source) } } } }

  it 'preserves mapped check identities, counts, source custody and the self-binding evidence digest' do
    Dir.mktmpdir('growth-evidence-mapping') do |root|
      path = File.join(root, 'suite.json')
      mapping = checks.keys.each_with_index.map do |id, index|
        { native_rspec_id: id, opaque_example_id: Digest::SHA256.hexdigest("example-#{index}") }
      end
      File.binwrite(path, Legion::JSON.dump({ required_checks: mapping }))

      evidence = described_class.evaluation_evidence(
        request: { spec_sha256: spec_digest, suite_path: path }, parent_bytes: source,
        result: { exit_code: 1 }, checks: checks, source_snapshot_digests: snapshot
      )

      expect(evidence).to include(
        pid: Process.pid, exit_code: 1, code_sha256: Digest::SHA256.hexdigest(source),
        spec_sha256: spec_digest, report_sha256: Digest::SHA256.hexdigest(Legion::JSON.dump(checks)),
        counts: { examples: 2, failures: 1, passed: 1, pending: 0, errors: 0 }, source_snapshot: snapshot[:source_snapshot]
      )
      expect(evidence[:examples]).to eq(mapping.zip(checks.values).map { |row, status| { id: row[:opaque_example_id], status: status } })
      expected_digest = Digest::SHA256.hexdigest(Legion::JSON.dump(evidence.except(:evidence_sha256)))
      expect(evidence[:evidence_sha256]).to eq(expected_digest)
    end
  end

  it 'retains the deterministic fallback identity when the optional suite mapping is absent' do
    evidence = described_class.evaluation_evidence(
      request: { spec_sha256: spec_digest }, parent_bytes: source, result: { exit_code: 1 },
      checks: checks, source_snapshot_digests: nil
    )

    expect(evidence).not_to have_key(:source_snapshot)
    expect(evidence[:examples]).to eq(checks.map do |id, status|
      { id: Digest::SHA256.hexdigest(Legion::JSON.dump([spec_digest, id])), status: status }
    end)
  end

  it 'reports malformed optional mapping data and preserves unexpected programming failures' do
    Dir.mktmpdir('growth-evidence-mapping') do |root|
      path = File.join(root, 'suite.json')
      File.binwrite(path, '{broken')
      logger = instance_double(described_class)
      allow(described_class).to receive(:new).and_return(logger)
      expect(logger).to receive(:handle_exception).with(instance_of(Legion::JSON::ParseError), level: :warn, operation: :load_required_checks)
      expect(described_class.load_required_checks(suite_path: path)).to be_nil

      allow(File).to receive(:binread).with(path).and_raise(NoMethodError, 'fixture programming failure')
      expect { described_class.load_required_checks(suite_path: path) }.to raise_error(NoMethodError, 'fixture programming failure')
    end
  end
end
