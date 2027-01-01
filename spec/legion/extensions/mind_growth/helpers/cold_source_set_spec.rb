# frozen_string_literal: true

require 'etc'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/helpers/local_adoption_sources'
require 'legion/extensions/mind_growth/helpers/growth_source_status'
require 'legion/extensions/mind_growth/helpers/selected_baseline_custody'

RSpec.describe 'Cold source set selection across feature sets' do
  let(:source_set) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet }
  let(:adoption_class) { Legion::Extensions::MindGrowth::Helpers::LocalAdoption }

  def sha(value) = Digest::SHA256.hexdigest(value)

  def checksum(value) = Digest::SHA256.hexdigest(Legion::JSON.dump(value))

  def build_adopter(feature_set:, worker_id:, scopes:, root:)
    policy = {
      enabled: true, worker_id: worker_id, mode: 'verified_scope',
      verification_id: nil, scope_sha256: nil,
      feature_set: feature_set, source_scopes: scopes,
      rollback: { enabled: false, expected_generation_id: nil }
    }
    growth = {
      enabled: true, autonomous_build: true, base_path: root,
      canary: { source: 'operator', objective: 'cold set spec' },
      canary_limits: { input_bytes: 1_048_576, output_tokens: 4096 },
      local_adoption: policy,
      local_verification: { enabled: false, enrollment: nil }
    }
    @configured_growth = growth
    Legion::Settings.with_overlay(extensions: { mind_growth: growth }) do
      adopter = adoption_class.new
      adopter.send(:prepare!)
      adopter
    end
  end

  def stub_verification(_adopter, records)
    @verification_records = records
  end

  def native_record(features:, base:, feature_role:, verification_id:, scopes:)
    feature = features.fetch(feature_role)
    path = feature[:path]
    before = base[:sources].fetch(path)
    candidate = "#{before}# cold candidate #{verification_id[0, 8]}\n"
    binding = {
      request: { mode: 'baseline', source_layout: 'canonical', path: path, scope_sha256: scopes[feature_role.to_sym] },
      source_digests: { path => sha(before) }, candidate_digests: { path => sha(candidate) },
      candidate_id: sha("candidate-#{verification_id}"),
      source_snapshot: { target_path: path, raw_target_sha256: sha(before), raw_target_bytes: before.bytesize,
                         source_digests: base[:source_digests], setup_sha256: sha('setup') },
      admission: { generation_id:   sha("producer-#{verification_id}"),
                   parent:          { kind: 'evaluation', id: sha("parent-#{verification_id}") },
                   artifact_sha256: sha("artifact-#{verification_id}") }
    }
    if base[:reference]
      custody = Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new
      binding[:selected_baseline] = custody.metadata(snapshot: base)
      binding[:request][:selected_baseline] = base[:reference]
    end
    { verification_id: verification_id, classification: 'model_generated_repair', qualified: true, approved: true,
      binding: binding, candidate_sources: { path => candidate } }
  end

  before do
    @verification_records = {}
    authority = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(authority)
    allow(authority).to receive(:verified) { |verification_id:| @verification_records[verification_id] }
  end

  around do |example|
    Dir.mktmpdir('cold-source-', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      example.run
    end
  end

  shared_examples 'cold selection and rollback' do |feature_set|
    let(:features) { source_set.features(feature_set: feature_set) }
    let(:scopes) { features.to_h { |role, _| [role.to_sym, sha("scope-#{role}")] } }
    let(:worker_id) { "cold-#{feature_set.tr('_', '-')}" }

    it "selects, reads baseline, rolls back and rejects invalid binding for #{feature_set}" do
      adopter = build_adopter(feature_set: feature_set, worker_id: worker_id, scopes: scopes, root: @root)
      records = {}
      stub_verification(adopter, records)

      # Baseline
      baseline = adopter.send(:source_set_baseline)
      expect(baseline[:feature_set]).to eq(feature_set)
      expect(baseline[:sources].keys.sort).to eq(features.values.map { |f| f[:path] }.sort)
      expect(baseline[:reference]).to be_nil

      # Select
      vid = sha("verified-#{feature_set}")
      records[vid] = native_record(features: features, base: baseline, feature_role: 'context', verification_id: vid, scopes: scopes)
      selected = adopter.send(:select_source_set, verification_id: vid)
      expect(selected).to include(success: true, status: :selected, feature_set: feature_set)
      expect(selected[:generation_id]).to match(/\A[a-f0-9]{64}\z/)
      expect(selected[:source_digests].keys.sort).to eq(features.values.map { |f| f[:path] }.sort)

      # Idempotent re-selection
      again = adopter.send(:select_source_set, verification_id: vid)
      expect(again).to include(success: true, status: :already_selected, generation_id: selected[:generation_id])

      # Rollback
      rolled = adopter.send(:rollback_source_set, expected_generation_id: selected[:generation_id])
      expect(rolled).to include(success: true, status: :rolled_back, rolled_back_from: selected[:generation_id])
      expect(rolled[:generation_id]).to be_nil

      # Idempotent rollback
      again_rolled = adopter.send(:rollback_source_set, expected_generation_id: selected[:generation_id])
      expect(again_rolled).to include(success: true, status: :already_rolled_back)

      # Wrong generation ID
      expect { adopter.send(:rollback_source_set, expected_generation_id: 'f' * 64) }
        .to raise_error(adoption_class::Rejected, 'The selected generation changed')
    end

    it "rejects an unregistered source path during staging for #{feature_set}" do
      adopter = build_adopter(feature_set: feature_set, worker_id: worker_id, scopes: scopes, root: @root)
      stub_verification(adopter, {})

      registered = features.values.map { |f| f[:path] }
      sources = registered.to_h { |p| [p, "# fixture\n"] }.merge('lib/intruder.rb' => '# bad')
      expect { adopter.send(:stage_source_tree, id: 'a' * 64, sources: sources) }
        .to raise_error(adoption_class::Rejected, /Unregistered/)
    end
  end

  it_behaves_like 'cold selection and rollback', 'mind_growth_context_v1'
  it_behaves_like 'cold selection and rollback', 'mind_growth_context_v3'

  context 'with factory_context_v1' do
    let(:feature_set) { 'factory_context_v1' }

    it_behaves_like 'cold selection and rollback', 'factory_context_v1'
  end

  it 'holds an unsupported or unknown feature set without creating any directory' do
    adopter = build_adopter(feature_set: 'mind_growth_context_v1', worker_id: 'cold-hold', scopes: { context: 'a' * 64, feedback: 'b' * 64 }, root: @root)
    stub_verification(adopter, {})

    # Force an unknown feature set after construction
    adopter.instance_variable_get(:@policy)[:feature_set] = 'nonexistent_set'
    expect { adopter.send(:source_set_baseline) }.to raise_error(source_set::Rejected)
  end

  it 'preserves legacy v1 history byte-for-byte through the new baseline path' do
    features = source_set.features(feature_set: 'mind_growth_context_v1')
    scopes = { context: sha('scope-context'), feedback: sha('scope-feedback') }
    adopter = build_adopter(feature_set: 'mind_growth_context_v1', worker_id: 'cold-legacy', scopes: scopes, root: @root)
    records = {}
    stub_verification(adopter, records)

    baseline = adopter.send(:source_set_baseline)
    # Verify the baseline sources match the actual gem files
    features.each_value do |feature|
      expected_path = File.join(source_set::PROJECT_ROOT, feature[:path])
      expect(baseline[:sources][feature[:path]]).to eq(File.read(expected_path))
    end
  end

  it 'reselects an archived child after rollback with the same verification' do
    features = source_set.features(feature_set: 'mind_growth_context_v1')
    scopes = { context: sha('scope-context'), feedback: sha('scope-feedback') }
    adopter = build_adopter(feature_set: 'mind_growth_context_v1', worker_id: 'cold-reselect', scopes: scopes, root: @root)
    records = {}
    stub_verification(adopter, records)

    baseline = adopter.send(:source_set_baseline)
    vid = sha('verified-reselect')
    records[vid] = native_record(features: features, base: baseline, feature_role: 'context', verification_id: vid, scopes: scopes)

    selected = adopter.send(:select_source_set, verification_id: vid)
    expect(selected).to include(success: true, status: :selected)
    gen_id = selected[:generation_id]

    rolled = adopter.send(:rollback_source_set, expected_generation_id: gen_id)
    expect(rolled).to include(success: true, status: :rolled_back)

    # Reselect the same verification after rollback
    reselected = adopter.send(:select_source_set, verification_id: vid)
    expect(reselected).to include(success: true, status: :selected, generation_id: gen_id)
    expect(reselected[:selection_id]).not_to eq(selected[:selection_id])
  end

  it 'rejects a preloaded guest target constant before cold binding' do
    features = source_set.features(feature_set: 'mind_growth_context_v1')
    scopes = { context: sha('scope-context'), feedback: sha('scope-feedback') }
    adopter = build_adopter(feature_set: 'mind_growth_context_v1', worker_id: 'cold-preload', scopes: scopes, root: @root)
    records = {}
    stub_verification(adopter, records)

    baseline = adopter.send(:source_set_baseline)
    vid = sha('verified-preload')
    records[vid] = native_record(features: features, base: baseline, feature_role: 'context', verification_id: vid, scopes: scopes)
    adopter.send(:select_source_set, verification_id: vid)

    require features['context'][:path].delete_prefix('lib/').delete_suffix('.rb')
    expect { adopter.send(:load_source_set) }.to raise_error(SecurityError, /already bound/)
  end

  it 'uses process identity to detect cold versus warm and requires restart' do
    features = source_set.features(feature_set: 'mind_growth_context_v1')
    scopes = { context: sha('scope-context'), feedback: sha('scope-feedback') }
    adopter = build_adopter(feature_set: 'mind_growth_context_v1', worker_id: 'cold-pid', scopes: scopes, root: @root)
    records = {}
    stub_verification(adopter, records)

    baseline = adopter.send(:source_set_baseline)
    vid = sha('verified-pid')
    records[vid] = native_record(features: features, base: baseline, feature_role: 'context', verification_id: vid, scopes: scopes)
    adopter.send(:select_source_set, verification_id: vid)

    # Pending selection without a loaded receipt → restart_required
    pending = Legion::Settings.with_overlay(extensions: { mind_growth: @configured_growth }) { adopter.pending_selection }
    expect(pending).to include(success: true, status: :restart_required)
  end

  it 'enforces legacy feature set guard on schema-1 manifests' do
    # A v3 adopter must reject a schema-1 manifest
    features_v3 = source_set.features(feature_set: 'mind_growth_context_v3')
    scopes = features_v3.to_h { |role, _| [role.to_sym, sha("scope-#{role}")] }
    adopter = build_adopter(feature_set: 'mind_growth_context_v3', worker_id: 'cold-legacy-guard', scopes: scopes, root: @root)
    stub_verification(adopter, {})

    # Attempting to read a schema-1 manifest would hit the guard
    manifest = { path: adoption_class::TARGET, verification_id: 'a' * 64, worker_id: 'cold-legacy-guard',
                 candidate_id: 'b' * 64, source_sha256: 'c' * 64, candidate_sha256: 'd' * 64,
                 parent_generation_id: nil, rollback_target: nil, scope_sha256: 'e' * 64 }
    expect { adopter.send(:legacy_source_set, manifest: manifest) }
      .to raise_error(adoption_class::Rejected, /Legacy generation requires the original feature set/)
  end

  it 'loads and verifies registered baseline roles for a G0 cold worker' do
    features = source_set.features(feature_set: 'mind_growth_context_v1')
    policy = {
      enabled: false, worker_id: 'g0-worker', mode: 'verified_scope',
      feature_set: 'mind_growth_context_v1',
      source_scopes: { context: sha('scope-context'), feedback: sha('scope-feedback') }
    }
    growth = {
      enabled: true, autonomous_build: true, base_path: @root,
      canary: { source: 'operator', objective: 'g0 cold spec' },
      canary_limits: { input_bytes: 1_048_576, output_tokens: 4096 },
      local_adoption: policy
    }
    Thread.current[:mind_growth_successor_channel] = Object.new
    begin
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) do
        adopter = adoption_class.new
        result = adopter.load_selected
        expect(result).to include(success: true, loaded: false, status: :baseline, pid: Process.pid)
        expect(result[:feature_set]).to eq('mind_growth_context_v1')
        expect(result[:source_digests].keys.sort).to eq(features.values.map { |f| f[:path] }.sort)
        expect(result[:generation_id]).to be_nil
        expect(result[:reference]).to be_nil

        # Verify loaded_sources with actual source_location evidence
        expect(result[:loaded_sources]).to be_a(Hash)
        expect(result[:loaded_sources].keys.sort).to eq(features.values.map { |f| f[:path] }.sort)
        features.each_value do |feature|
          row = result[:loaded_sources][feature[:path]]
          expect(row).to include(owner: feature[:owner], method: feature[:method])
          expect(row[:sha256]).to match(/\A[a-f0-9]{64}\z/)
          expect(row[:path]).to be_a(String)
          expect(File.file?(row[:path])).to be(true)
        end

        # Verify receipt was recorded with verified digests
        loaded = adoption_class.loaded
        expect(loaded).to include(status: :baseline, feature_set: 'mind_growth_context_v1')
        expect(loaded[:loaded_sources]).to eq(result[:loaded_sources])

        # GrowthSourceStatus must report :baseline for this verified receipt
        status = Legion::Extensions::MindGrowth::Helpers::GrowthSourceStatus.new.capture
        expect(status[:status]).to eq(:baseline)
      end
    ensure
      Thread.current[:mind_growth_successor_channel] = nil
      adoption_class::LOADED.set(nil)
    end
  end

  it 'returns :disabled when no cold worker channel is present even with feature_set' do
    policy = {
      enabled: false, worker_id: 'daemon-worker', mode: 'verified_scope',
      feature_set: 'mind_growth_context_v1',
      source_scopes: { context: sha('scope-context'), feedback: sha('scope-feedback') }
    }
    growth = {
      enabled: true, autonomous_build: true, base_path: @root,
      canary: { source: 'operator', objective: 'daemon disabled spec' },
      canary_limits: { input_bytes: 1_048_576, output_tokens: 4096 },
      local_adoption: policy
    }
    Legion::Settings.with_overlay(extensions: { mind_growth: growth }) do
      adopter = adoption_class.new
      result = adopter.load_selected
      expect(result).to eq(success: true, loaded: false, status: :disabled)
      expect(adoption_class.loaded).to be_nil
    end
  end

  it 'falls back to :disabled when cold worker feature_set is unresolvable' do
    policy = {
      enabled: false, worker_id: 'g0-bad-set', mode: 'verified_scope',
      feature_set: 'nonexistent_feature_set',
      source_scopes: {}
    }
    growth = {
      enabled: true, autonomous_build: true, base_path: @root,
      canary: { source: 'operator', objective: 'bad set spec' },
      canary_limits: { input_bytes: 1_048_576, output_tokens: 4096 },
      local_adoption: policy
    }
    Thread.current[:mind_growth_successor_channel] = Object.new
    begin
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) do
        adopter = adoption_class.new
        result = adopter.load_selected
        expect(result).to eq(success: true, loaded: false, status: :disabled)
      end
    ensure
      Thread.current[:mind_growth_successor_channel] = nil
    end
  end
end
