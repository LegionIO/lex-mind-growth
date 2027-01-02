# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'legion/extensions/exec/settings'
require 'legion/extensions/exec/helpers/source_manifest'
require 'legion/extensions/exec/helpers/isolated_ruby'
require 'legion/extensions/exec/helpers/public_call'
require 'legion/extensions/mind_growth/helpers/local_adoption'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::LocalAdoption, 'managed selection and reversal' do
  let(:features) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'codegen_sibling_v1') }
  let(:path) { features.fetch('context').fetch(:path) }
  let(:identity) do
    { project_ref: 'managed-project', request_ref: 'managed-request', request_revision: 1,
      request_digest: 'a' * 64, scope_ref: 'managed-scope' }
  end
  let(:context) { { tenant_id: 'managed-tenant', task_id: 51, function_id: 61 } }
  let(:state) { { current: true } }
  let(:owner) { Module.new }
  let(:status_reader) { Module.new }
  let(:before_sources) do
    source = File.binread(File.expand_path('../../../../fixtures/native_codegen_context_0_2_33.rb', __dir__))
    raise 'qualified producer fixture changed' unless sha(source) == '397e1e5228a2142f55e6624eb35a28f00dab9eb616f605a5e5e757c235b3678b'

    root = Gem.loaded_specs.fetch('lex-codegen').full_gem_path
    sibling = features.fetch('feedback')[:path]
    { path => source, sibling => File.binread(File.join(root, sibling)) }
  end
  let(:after_sources) do
    before = before_sources.fetch(path)
    edited = before.sub('grep(/^ *def [A-Za-z_]/)') { 'grep(/^ *(?:def [A-Za-z_]|attr_(?:reader|writer|accessor)\\b)/)' }
    raise 'private producer mechanism not found' if edited == before

    before_sources.merge(path => edited)
  end
  let(:public_input) do
    sibling_source = "module Pool\n  class << self\n    attr_reader :lease_limit\n    def flush = true\n  end\nend\n"
    Legion::JSON.dump({ siblings: [{ path: 'lib/pool.rb', source: sibling_source,
                                    api_added: [], api_removed: [] }] })
  end
  let(:manifest) do
    manifest_for(sources: after_sources)
  end
  let(:runtime) { Legion::Extensions::Exec::Helpers::IsolatedRuby.runtime }
  let(:limits) { { max_files: 6, source_bytes: 65_536, input_bytes: 131_072, timeout_seconds: 15, output_bytes: 1_048_576 } }
  let(:execution_limits) { { timeout_seconds: 15, output_bytes: 1_048_576, stderr_bytes: 65_536, cpu_seconds: 15, file_bytes: 1_048_576 } }
  let(:parent_ref) { { reference: 'parent-controls', digest: 'b' * 64 } }
  let(:implementation) do
    { scope_ref: identity[:scope_ref], source_set_digest: manifest[:source_set_digest], parent_ref: parent_ref,
      original_request: identity.slice(:project_ref, :request_ref, :request_revision, :request_digest),
      parent_source_manifest: original[:request][:source_manifest],
      manifest: manifest, runtime: runtime, limits: limits, execution_limits: execution_limits }
  end
  let(:candidate) { identity.merge(schema: 1, claim: 'project_candidate', sources: after_sources) }
  let(:materials) do
    before_sources.to_h { |file, bytes| ["original-#{File.basename(file)}", bytes] }.merge(
      'candidate' => Legion::JSON.dump(candidate), 'implementation' => Legion::JSON.dump(implementation)
    )
  end
  let(:original) do
    identity.merge(success: true, request: {
                     source_manifest: { entries: before_sources.map do |file, bytes|
                       { path: file, role: 'source', mode: '100644', material_ref: "original-#{File.basename(file)}",
                         byte_length: bytes.bytesize, sha256: sha(bytes) }
                     end },
                     operations:      { construct: { action: 'construct', outputs: { candidate: { role: 'candidate', reference: 'candidate' } } } }
                   })
  end
  let(:artifact) do
    { schema_version: 2, scope_ref: identity[:scope_ref], operation_id: 'grade', input_digest: 'c' * 64,
      assessment_status: 'assessed', verdict: 'pass', evaluator_ref: { reference: 'evaluator', digest: 'd' * 64 }, evaluator_digest: 'd' * 64,
      implementation_ref: { reference: 'implementation', digest: sha(materials.fetch('implementation')) }, parent_ref: implementation[:parent_ref],
      source_set_digest: manifest[:source_set_digest], checks: [{ id: 'target', status: 'passed' }], gained: ['target'], lost: [], retained: [], unknown: [],
      evidence_kind: 'exec', execution_refs: ['technical-child-start'] }
  end
  let(:terminal) do
    identity.merge(success: true, status: 'task.completed', outcome: 'constructed', root_task_id: 71,
                   entry_binding: { invocation_ref: 81, invocation_digest: identity[:request_digest], scope_ref: identity[:scope_ref],
                                    request_revision: 1, request_digest: identity[:request_digest] },
                   receipt_ref: 'result', receipt_digest: 'e' * 64,
                   result: { claim: 'technical_result', candidate_ref: 'candidate', candidate_digest: sha(materials.fetch('candidate')) },
                   effect: { reference: 'result-effect', digest: 'f' * 64 },
                   assessment: { reference: 'assessment', digest: '1' * 64, operation_id: 'grade', input_ref: 'grade-input', input_digest: 'c' * 64,
                                 artifact: artifact, effect: { reference: 'grade-effect', digest: '2' * 64 } })
  end

  around do |example|
    Dir.mktmpdir('managed-adoption') do |directory|
      @base = File.realpath(directory)
      @source_root = File.join(@base, 'installed')
      FileUtils.mkdir_p(@source_root)
      Legion::Settings.with_overlay(extensions: { exec: Legion::Extensions::Exec.default_settings, mind_growth: {
                                      enabled: true, autonomous_build: true, base_path: @base, canary: nil,
                                       local_adoption: { enabled: true, mode: 'explicit', worker_id: 'managed-worker', feature_set: 'codegen_sibling_v1',
                                                         source_scopes: nil, verification_id: nil, retained_parent: nil }
                                    } }) { example.run }
    ensure
      Legion::Extensions::MindGrowth::Helpers::LocalAdoption::LOADED.set(nil)
    end
  end

  before do
    # Independent native receipt custody is a technical test double only.
    # Real qualification, provider use or empirical gain is not claimed here.
    stub_const('Legion::Context', Module.new)
    allow(Legion::Context).to receive(:current_task_context).and_return(context)
    stub_const('Legion::Extensions::Developer', Module.new)
    stub_const('Legion::Extensions::Developer::Helpers', Module.new)
    stub_const('Legion::Extensions::Developer::Helpers::ProjectRequest', owner)
    stub_const('Legion::Extensions::Developer::Helpers::RequestStatus', status_reader)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_wrap_original do |factory, **arguments|
      verifier = factory.call(**arguments)
      allow(verifier).to receive(:require).and_call_original
      allow(verifier).to receive(:require).with('legion/extensions/developer/helpers/request_status').and_return(true)
      verifier
    end
    allow(owner).to receive(:resolve_request) do |task_context:, **|
      task_context[:tenant_id] == 'managed-tenant' && state[:current] ? original : { success: false, reason: :original_request_unavailable }
    end
    allow(status_reader).to receive(:read) do |task_context:, invocation_ref: nil, invocation_digest: nil, **|
      if task_context[:tenant_id] != 'managed-tenant'
        { success: false, reason: :owner_scope_unavailable }
      elsif invocation_ref == 81 && invocation_digest == identity[:request_digest]
        terminal.merge(recovery_only: true, invocation_ref: 81, invocation_digest: identity[:request_digest], original_request: original[:request])
      elsif invocation_ref.nil? && state[:current]
        terminal
      else
        { success: false, reason: :original_request_unavailable }
      end
    end
    allow(owner).to receive(:read_material) do |reference:, digest:, task_context:, invocation_ref: nil, invocation_digest: nil, **|
      archive = invocation_ref == 81 && invocation_digest == identity[:request_digest]
      if task_context[:tenant_id] == 'managed-tenant' && (state[:current] || archive) && materials.key?(reference) && sha(materials[reference]) == digest
        { success: true, material: materials.fetch(reference) }
      else
        { success: false, reason: :source_unavailable }
      end
    end
    allow(Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet).to receive(:source_root).and_return(@source_root)
    before_sources.each do |file, bytes|
      target = File.join(@source_root, file)
      FileUtils.mkdir_p(File.dirname(target))
      File.binwrite(target, bytes)
    end
  end

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  def manifest_for(sources:)
    document = { schema_version: 1, entries: sources.map do |file, bytes|
      { path: file, role: 'source', mode: 0o644, byte_length: bytes.bytesize, sha256: sha(bytes), bytes: bytes }
    end, dependencies: [], entry: path, receiver: 'Legion::Extensions::Codegen::Helpers::SiblingContext',
                 method: 'sibling_api_contract', calling_convention: 'keyword' }
    document.merge(source_set_digest: Legion::Extensions::Exec::Helpers::SourceManifest.new(document: document).source_set_digest)
  end

  def invoke_cold(source_manifest:)
    Legion::Extensions::Exec::Helpers::PublicCall.new.call_manifest(
      manifest: source_manifest, runtime: implementation[:runtime], public_input: public_input,
      input_digest: sha(public_input), protected_paths: [@base]
    )
  end

  def with_release
    qualification = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.import_assessment(
      project_ref: identity[:project_ref], request_ref: identity[:request_ref], assessment_ref: 'assessment', assessment_digest: '1' * 64
    )
    expect(qualification).to include(success: true, qualified: true)
    Legion::Settings.with_overlay(extensions: { mind_growth: { local_adoption: { verification_id: qualification[:verification_id] } } }) do
      yield described_class.new, qualification
    end
  end

  it 'requires the existing exact human pin and publishes one immutable source selection without host loading' do
    with_release do |adoption, qualification|
      expect(adoption.select(verification_id: '3' * 64)).to include(success: false, status: :held)
      selected = adoption.select(verification_id: qualification[:verification_id])
      expect(selected).to include(success: true, status: :selected, classification: 'managed_assessment')
      expect(adoption.select(verification_id: qualification[:verification_id])).to include(status: :already_selected)
      ready = described_class.new.load_selected
      expect(ready).to include(success: true, loaded: false, descriptor_ready: true, status: :descriptor_ready, reference: selected[:reference])
      expect(ready[:execution_descriptor][:manifest][:source_set_digest]).to eq(manifest[:source_set_digest])
      observed = invoke_cold(source_manifest: ready[:execution_descriptor][:manifest])
      expect(observed[:success]).to be(true)
      expect(observed[:status]).to eq(:observed)
      expect(observed[:observation][:unchanged]).to be(true)
      expect(observed.dig(:observation, :output).include?('attr_reader :lease_limit')).to be(true)
    end
  end

  it 'refuses changed parent bytes without changing either the incumbent or the intervening file' do
    with_release do |adoption, qualification|
      target = File.join(@source_root, path)
      File.binwrite(target, 'intervening native parent')
      expect(adoption.select(verification_id: qualification[:verification_id])).to include(success: false, status: :held)
      expect(File.binread(target)).to eq('intervening native parent')
      expect(File.exist?(File.join(@base, 'local-adoption/managed-worker/selected.json'))).to be(false)
    end
  end

  it 'withholds a different owner without changing the selected pointer' do
    with_release do |adoption, qualification|
      selected = adoption.select(verification_id: qualification[:verification_id])
      pointer = File.binread(selected[:selection_path])
      context[:tenant_id] = 'different-tenant'
      expect(described_class.new.load_selected).to include(success: false, loaded: false, descriptor_ready: false)
      expect(File.binread(selected[:selection_path])).to eq(pointer)
    end
  end

  it 'authenticates archived source for stopping use while current qualification stays unavailable' do
    with_release do |adoption, qualification|
      selected = adoption.select(verification_id: qualification[:verification_id])
      ready = described_class.new.load_selected
      first = invoke_cold(source_manifest: ready[:execution_descriptor][:manifest])
      second = invoke_cold(source_manifest: ready[:execution_descriptor][:manifest])
      expect([first, second].all? { |result| result[:success] == true && result[:status] == :observed }).to be(true)
      expect([first, second].all? { |result| result.dig(:observation, :output).include?('attr_reader :lease_limit') }).to be(true)
      expect(first.dig(:execution, :start_id)).not_to eq(second.dig(:execution, :start_id))
      state[:current] = false
      expect(Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verified(verification_id: qualification[:verification_id])).to be_nil
      expect(described_class.new.load_selected).to include(success: false, reason: :current_qualification_unavailable)
      restored = described_class.new.rollback(expected_generation_id: selected[:generation_id])
      expect(restored).to include(success: true, status: :rolled_back, generation_id: nil)
      expect(described_class.new.rollback(expected_generation_id: selected[:generation_id])).to include(success: true, status: :already_rolled_back)
      baseline = described_class.new.load_selected
      expect(baseline).to include(success: true, loaded: false, status: :baseline)
      expect(baseline[:source_digests].transform_keys(&:to_s)).to eq(before_sources.transform_values { |bytes| sha(bytes) })
      restored_use = invoke_cold(source_manifest: manifest_for(sources: before_sources))
      expect(restored_use[:success]).to be(true)
      expect(restored_use[:status]).to eq(:observed)
      expect(restored_use[:observation][:unchanged]).to be(true)
      expect(restored_use.dig(:observation, :output).include?('attr_reader :lease_limit')).to be(false)
      expect(restored_use.dig(:observation, :raw_string_sha256)).not_to eq(second.dig(:observation, :raw_string_sha256))
      expect(restored_use.dig(:execution, :start_id)).not_to eq(second.dig(:execution, :start_id))
    end
  end

  it 'uses original managed archive proof through the existing rollback entry without a fake Canary scope' do
    with_release do |adoption, qualification|
      selected = adoption.select(verification_id: qualification[:verification_id])
      state[:current] = false
      Legion::Settings.with_overlay(extensions: { mind_growth: {
                                      local_adoption: { rollback: { enabled: true, expected_generation_id: selected[:generation_id] } }
                                    } }) do
        result = Legion::Extensions::MindGrowth::Runners::Orchestrator.run_growth_cycle
        expect(result).to include(success: true, rollback: include(status: :rolled_back, rolled_back_from: selected[:generation_id]))
        expect(Legion::Extensions::MindGrowth::Runners::Orchestrator.run_growth_cycle).to include(
          success: true, rollback: include(status: :already_rolled_back)
        )
      end
    end
  end

  context 'with an original declared parent descriptor' do
    # These owner rows remain boundary fixtures. The separately owned native
    # continuation is the authority for real project/control provenance.
    let(:parent_manifest) { manifest_for(sources: before_sources) }
    let(:parent_descriptor) do
      source = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: parent_manifest)
      { schema_version: 1, scope_ref: identity[:scope_ref], manifest: parent_manifest, runtime: runtime,
        limits: limits, execution_limits: execution_limits, source_set_digest: source.source_set_digest,
        implementation_digest: source.implementation_digest(runtime: runtime) }
    end
    let(:parent_bytes) { Legion::JSON.dump(parent_descriptor) }
    let(:control) do
      { schema_version: 1, implementation_ref: { reference: 'parent-implementation', digest: sha(parent_bytes) },
        observations: [{ public_input_ref: { reference: 'public-input', digest: sha(public_input) }, execution_ref: 'technical-parent-start' }] }
    end
    let(:control_bytes) { Legion::JSON.dump(control) }
    let(:parent_ref) { { reference: 'parent-controls', digest: sha(control_bytes) } }
    let(:original) do
      value = super()
      value[:request][:materials] = [
        { reference: 'parent-controls', role: 'control', sha256: sha(control_bytes), byte_length: control_bytes.bytesize },
        { reference: 'parent-implementation', role: 'implementation', sha256: sha(parent_bytes), byte_length: parent_bytes.bytesize },
        { reference: 'public-input', role: 'public_input', sha256: sha(public_input), byte_length: public_input.bytesize }
      ]
      value
    end
    let(:materials) do
      super().merge('parent-controls' => control_bytes, 'parent-implementation' => parent_bytes, 'public-input' => public_input)
    end

    it 'retains the exact original descriptor through selection archive, reversal and cold baseline invocation' do
      with_release do |adoption, qualification|
        selected = adoption.select(verification_id: qualification[:verification_id])
        expect(selected[:success]).to be true
        published = Legion::JSON.load(File.binread(selected[:selected_manifest_path]))
        expect(published.dig(:source_set, :original_parent, :descriptor)).to eq(parent_descriptor)
        expect(adoption.rollback(expected_generation_id: selected[:generation_id])).to include(status: :rolled_back)
        ready = described_class.new.load_selected
        expect(ready).to include(success: true, status: :baseline, loaded: false, descriptor_ready: true)
        expect(ready[:execution_descriptor]).to eq(parent_descriptor)
        observed = invoke_cold(source_manifest: ready[:execution_descriptor][:manifest])
        expect(observed).to include(success: true, status: :observed)
        expect(observed.dig(:observation, :raw_string_sha256)).to be_a(String)
        expect(observed.dig(:observation, :output).include?('attr_reader :lease_limit')).to be false
      end
    end

    it 'refuses a modified original descriptor before publishing a selection' do
      parent_descriptor[:manifest][:receiver] = 'Different::Receiver'
      with_release do |adoption, qualification|
        expect(adoption.select(verification_id: qualification[:verification_id])).to include(success: false, status: :held)
        expect(File).not_to exist(File.join(@base, 'local-adoption/managed-worker/selected.json'))
      end
    end

    it 'verifies an older selection projection without backfilling missing parent metadata' do
      with_release do |adoption, qualification|
        baseline = adoption.baseline_snapshot
        engine = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.new(
          feature_set: 'codegen_sibling_v1', source_scopes: {}, authority: Legion::Extensions::MindGrowth::Helpers::SourceSetAuthority.new
        )
        draft = engine.compose(base: baseline, verification_id: qualification[:verification_id])
        expect(draft[:manifest]).to have_key(:original_parent)
        original = draft[:manifest].except(:original_parent)
        bytes = Legion::JSON.dump(original)
        verified = engine.verify(manifest: original, sources: draft[:sources], base: baseline)
        expect(verified[:sources]).to eq(after_sources)
        expect(Legion::JSON.dump(original)).to eq(bytes)
        expect(original).not_to have_key(:original_parent)
      end
    end

    it 'refuses a descriptor from an undeclared custody reference' do
      control[:implementation_ref][:reference] = 'another-request-implementation'
      with_release do |adoption, qualification|
        expect(adoption.select(verification_id: qualification[:verification_id])).to include(success: false, status: :held)
        expect(File).not_to exist(File.join(@base, 'local-adoption/managed-worker/selected.json'))
      end
    end
  end
end
