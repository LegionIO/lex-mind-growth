# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/comparison_baseline'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ComparisonBaseline do
  let(:source) { "module NativeCase\n  def self.call(value:, **)\n    value\n  end\nend\n" }
  let(:prelude) { "# frozen_string_literal: true\n" }
  let(:spec_code) do
    <<~RUBY
      require_relative '../generated'

      RSpec.describe NativeCase do
        it { expect(described_class.call(value: :one)).to eq(:one) }
        it { expect(described_class.call(value: :two)).to eq(:two) }
        it { expect(described_class.call(value: :three)).to eq(:three) }
      end
    RUBY
  end
  let(:parent_reference) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:parent) do
    parent_reference.merge(
      classification: 'independent_baseline', approved: false, sources: { 'parent.rb' => 'module Parent; end\n' },
      request: { mode: 'baseline', path: 'parent.rb' }, scope: { objective: 'native parent' },
      repair: { scope: { path: 'parent.rb' } }, limits: { input_bytes: 1_048_576 },
      review_policy: {}, runner_sha256: 'c' * 64, counts: { examples: 1, failures: 1 },
      execution: { stages: { specs: { passed: false, exit_code: 1 } } }
    )
  end

  around do |example|
    Dir.mktmpdir('comparison-baseline', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      Legion::Settings.with_overlay(codegen: { self_generate: { validation: { run_specs: true } } }) do
        example.run
      end
    end
  end

  before do
    verifier = double('authenticated parent')
    allow(verifier).to receive(:execution_evidence).with(kind: parent_reference[:kind], id: parent_reference[:id]).and_return(parent)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
  end

  def write_control(name, bytes)
    path = File.join(@root, name)
    File.binwrite(path, bytes)
    { path: File.realpath(path), sha256: sha(bytes) }
  end

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  def control
    checks = (1..3).map do |index|
      native_id = "./spec/generated_spec.rb[1:#{index}]"
      { check_id: "case.#{index}", native_rspec_id: native_id,
        opaque_example_id: sha(Legion::JSON.dump([sha(spec_code), native_id])) }
    end
    mapping = { required_checks: checks }
    scope = { source: 'operator', objective: 'Exercise the native case.', files: [{ path: 'source.rb', sha256: sha(source) }] }
    {
      case_id: 'native-case', method: 'call', owner: 'NativeCase', source_path: 'source.rb',
      source_file: write_control('source.rb', source), scope_file: write_control('scope.json', Legion::JSON.dump(scope)),
      spec_file: write_control('spec.rb', spec_code), prelude_file: write_control('prelude.rb', prelude),
      mapping_file: write_control('mapping.json', Legion::JSON.dump(mapping)),
      control_file: write_control('control.json', Legion::JSON.dump(required_examples: 3)),
      sealed_data_file: write_control('sealed.json', '{}')
    }
  end

  it 'records real native Eval evidence for the exact case source' do
    result = described_class.new(root: @root, parent: parent_reference).prepare(control: control)

    expect(result[:success]).to be(true), result.inspect
    proof = described_class.new(root: @root, parent: parent_reference).read(reference: result[:reference])
    expect(proof).to include(raw_source_sha256: sha(source), counts: include(examples: 3, failures: 0), source: source)
    expect(proof[:execution]).to include(passed: true)
  end

  it 'releases the store during evaluation and preserves an interrupted measurement without repeating it' do
    baseline = described_class.new(root: @root, parent: parent_reference)
    vector = double('native vector evaluator')
    allow(baseline).to receive(:vector).and_return(vector)
    allow(vector).to receive(:evaluate) do
      store = Legion::Extensions::Eval::Helpers::ComparisonStore.new(root: File.join(@root, 'comparison-baselines'), bytes: 4_194_304)
      expect(store.synchronize(timeout: 0) { true }).to be(true)
      raise SystemExit, 1
    end

    frozen_control = control
    expect { baseline.prepare(control: frozen_control) }.to raise_error(SystemExit)
    expect(baseline.prepare(control: frozen_control)[:success]).to be(false)
    expect(vector).to have_received(:evaluate).once
  end

  it 'rejects a changed control digest without reusing the native receipt' do
    original = control
    changed = original.merge(spec_file: original[:spec_file].merge(sha256: '0' * 64))

    expect(described_class.new(root: @root, parent: parent_reference).prepare(control: changed)[:success]).to be(false)
    expect(File.exist?(File.join(@root, 'comparison-baselines'))).to be(false)
  end
end
