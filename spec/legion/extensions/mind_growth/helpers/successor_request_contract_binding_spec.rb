# frozen_string_literal: true

require 'etc'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/selected_growth_request'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/check_comparison_attempt'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SelectedGrowthRequest, 'contract feedback target binding' do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:resolver) { described_class.new }
  let(:reference) do
    { worker_id: 'source-worker', generation_id: 'a' * 64, selection_id: 'b' * 64, manifest_sha256: 'c' * 64 }
  end

  def build_snapshot(feature_set:)
    features = helpers::ApprovedSourceSet.features(feature_set: feature_set)
    paths = features.values.map { |v| v[:path] }
    sources = paths.to_h { |path| [path, "# pinned #{path}\n"] }
    authorities = paths.to_h { |path| [path, { kind: 'baseline' }] }
    authorities[paths.first] = { kind: 'verified', verification_id: 'd' * 64 }
    value = { reference: reference, feature_set: feature_set, sources: sources,
              source_digests: sources.transform_values { |body| Digest::SHA256.hexdigest(body) }, authorities: authorities }
    value[:source_set_sha256] = helpers::ApprovedSourceSet.canonical_digest(
      value: value.slice(:feature_set, :source_digests, :authorities)
    )
    value
  end

  def build_loaded(snapshot:, source_root:)
    metadata = helpers::SelectedBaselineCustody.new.metadata(snapshot: snapshot)
    features = helpers::ApprovedSourceSet.features(feature_set: snapshot[:feature_set])
    loaded_sources = snapshot[:source_digests].to_h do |path, sha256|
      feature = features.values.find { |item| item[:path] == path }
      [path, { path: File.join(source_root, path), sha256: sha256, owner: feature[:owner], method: feature[:method] }]
    end
    metadata.merge(loaded: true, pid: Process.pid, generation_id: reference[:generation_id],
                   status: :loaded, loaded_path: File.join(source_root, features.values.first[:path]),
                   verification_id: 'd' * 64, loaded_sources: loaded_sources)
  end

  def build_policy(target:, source_sha256:, feature_set:, method_name:)
    scope = { path: target, source_sha256: source_sha256, task: 'assemble B',
              statements: [{ method: method_name, line: 201, sha256: Digest::SHA256.hexdigest('placeholder') }] }
    repository = helpers::ApprovedSourceSet.repository(feature_set: feature_set)
    {
      canary:  { source: 'operator', repository: repository, base_revision: 'a' * 40,
                objective: scope[:task], comparison: 'static_public_interface',
                files: [{ path: target, sha256: source_sha256 }] },
      request: { scope_path: '/tmp/scope.json', scope_sha256: '1' * 64, spec_path: '/tmp/spec.rb', spec_sha256: '2' * 64,
                 prelude_path: '/tmp/prelude.rb', prelude_sha256: '3' * 64, suite_path: '/tmp/mapping.json',
                 suite_sha256: '4' * 64 },
      repair:  { enabled: true, scope: scope, provider: 'vllm', instance: 'local', model: 'unit', seed: 1,
                temperature: 0.0, top_p: 1.0 },
      cases:   []
    }
  end

  def stub_adoption(loaded:, snapshot:)
    allow(helpers::LocalAdoption).to receive(:loaded).and_return(loaded)
    adoption = instance_double(helpers::LocalAdoption)
    allow(helpers::LocalAdoption).to receive(:new).and_return(adoption)
    allow(adoption).to receive(:snapshot).with(reference: reference, current: true).and_return(snapshot)
    reader = instance_double(helpers::CandidateVerification)
    allow(helpers::CandidateVerification).to receive(:new).and_return(reader)
    allow(reader).to receive(:verified).with(verification_id: 'd' * 64)
                                       .and_return(binding: { request: { trial_id: 'producer', run_id: 'first' } })
    allow(reader).to receive(:valid_request?).and_return(true)
  end

  around do |example|
    Dir.mktmpdir('contract-binding-spec', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      example.run
    end
  end

  shared_examples 'contract-bound successor' do |feature_set:|
    let(:snapshot) { build_snapshot(feature_set: feature_set) }
    let(:source_root) { File.join(@root, 'generation') }
    let(:loaded) { build_loaded(snapshot: snapshot, source_root: source_root) }
    let(:feedback) { helpers::ApprovedSourceSet.features(feature_set: feature_set).fetch('feedback') }
    let(:feedback_target) { feedback[:path] }
    let(:policy) do
      build_policy(target: feedback_target, source_sha256: snapshot[:source_digests][feedback_target],
                   feature_set: feature_set, method_name: feedback[:method])
    end
    let(:adoption_policy) { { enabled: true, worker_id: reference[:worker_id], mode: 'verified_scope', feature_set: feature_set } }

    before do
      stub_adoption(loaded: loaded, snapshot: snapshot)
      points = [{ method: feedback[:method], region: { id: 'region_1' },
                   statement: { line: 201, text: 'placeholder' } }]
      scope_reader = instance_double(helpers::CandidateRepairScope, descriptors: points)
      allow(helpers::CandidateRepairScope).to receive(:new).and_return(scope_reader)
    end

    it "builds a successor request targeting the #{feature_set} feedback file" do
      Legion::Settings.with_overlay(extensions: { mind_growth: { base_path: @root, local_adoption: adoption_policy } }) do
        result = resolver.successor(policy: policy, loaded: loaded)
        expect(result[:success]).to be(true), -> { "expected success but got #{result[:reason]}" }
        expect(result[:job][:local_verification][:request][:path]).to eq(feedback_target)
      end
    end
  end

  it_behaves_like 'contract-bound successor', feature_set: 'mind_growth_context_v1'
  it_behaves_like 'contract-bound successor', feature_set: 'mind_growth_context_v2'

  # --- Positive: feedback_scope? with frozen Factory source and correct method ---

  describe Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt, '#feedback_scope?' do
    let(:attempt) { described_class.new }
    let(:factory_features) { helpers::ApprovedSourceSet.features(feature_set: 'factory_context_v1') }
    let(:factory_feedback) { factory_features.fetch('feedback') }
    let(:factory_path) { factory_feedback[:path] }
    let(:frozen_source) do
      File.binread(File.join(helpers::ApprovedSourceSet::PROJECT_ROOT, 'spec/support/growth_controls',
                             'growth-factory-2ea672633ead4548/b/parent.rb'))
    end
    let(:frozen_sha) { Digest::SHA256.hexdigest(frozen_source) }

    let(:v1_features) { helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v1') }
    let(:v1_feedback) { v1_features.fetch('feedback') }
    let(:v1_path) { v1_feedback[:path] }
    let(:v1_source) { File.binread(File.join(helpers::ApprovedSourceSet::PROJECT_ROOT, v1_path)) }
    let(:v1_sha) { Digest::SHA256.hexdigest(v1_source) }

    def v1_metadata(source_sha:)
      { feature_set: 'mind_growth_context_v1', source_digests: { v1_path => source_sha } }
    end

    def factory_metadata(source_sha:)
      { feature_set: 'factory_context_v1', source_digests: { factory_path => source_sha } }
    end

    # --- Positive: v1 feedback descriptor through real CandidateRepairScope ---

    it 'accepts v1 feedback_input scope through real descriptors on the installed source' do
      line = v1_source.lines.index { |text| text.strip == 'data[:retained_checks] = @external_feedback[:retained_checks]' }

      line += 1 # 1-indexed
      text = v1_source.lines[line - 1].strip
      scope = { path: v1_path, source_sha256: v1_sha, task: 'test obligation',
                statements: [{ method: v1_feedback[:method], line: line, sha256: Digest::SHA256.hexdigest(text) }] }
      canary = { files: [{ path: v1_path, sha256: v1_sha }], objective: 'test obligation' }
      sources = { v1_path => v1_source }

      result = attempt.feedback_scope?(metadata: v1_metadata(source_sha: v1_sha), request: { path: v1_path },
                                       canary: canary, scope: scope, sources: sources)
      expect(result).to be(true)
    end

    # --- Positive: Factory QualityGate.measure through real descriptors on frozen source ---

    it 'accepts Factory QualityGate.measure scope through real descriptors on frozen parent.rb' do
      # Find a real statement inside `measure` (line 26-44) in frozen parent.rb
      line_index = frozen_source.lines.index { |l| l.strip.start_with?('review = review_result') }

      line = line_index + 1
      text = frozen_source.lines[line_index].strip
      scope = { path: factory_path, source_sha256: frozen_sha, task: 'classify quality',
                statements: [{ method: factory_feedback[:method], line: line, sha256: Digest::SHA256.hexdigest(text) }] }
      canary = { files: [{ path: factory_path, sha256: frozen_sha }], objective: 'classify quality' }
      sources = { factory_path => frozen_source }

      result = attempt.feedback_scope?(metadata: factory_metadata(source_sha: frozen_sha), request: { path: factory_path },
                                       canary: canary, scope: scope, sources: sources)
      expect(result).to be(true)
    end

    # --- Permanent: contradictory Factory scope pins line 96 (assessment, not measure) ---

    it 'rejects the frozen Factory scope that pins line 96 inside assessment instead of measure' do
      # The frozen b/scope.json declares { target.method: "measure", target.line: 96 }
      # but line 96 is inside `assessment` (lines 92-107), not `measure` (lines 26-44).
      # CandidateRepairScope.descriptors returns nil because line 96 is not within measure's body.
      scope = { path: factory_path, source_sha256: frozen_sha, task: 'classify quality',
                statements: [{ method: factory_feedback[:method], line: 96, sha256: Digest::SHA256.hexdigest(frozen_source.lines[95].strip) }] }
      canary = { files: [{ path: factory_path, sha256: frozen_sha }], objective: 'classify quality' }
      sources = { factory_path => frozen_source }

      result = attempt.feedback_scope?(metadata: factory_metadata(source_sha: frozen_sha), request: { path: factory_path },
                                       canary: canary, scope: scope, sources: sources)
      expect(result).to be(false)
    end

    # --- Negative: wrong method name ---

    it 'rejects a scope whose descriptors resolve to a different method than the registered feedback' do
      line_index = frozen_source.lines.index { |l| l.strip.start_with?('review = review_result') }

      line = line_index + 1
      text = frozen_source.lines[line_index].strip
      # Claim the method is 'assessment' instead of the registered 'measure'
      scope = { path: factory_path, source_sha256: frozen_sha, task: 'classify quality',
                statements: [{ method: 'assessment', line: line, sha256: Digest::SHA256.hexdigest(text) }] }
      canary = { files: [{ path: factory_path, sha256: frozen_sha }], objective: 'classify quality' }
      sources = { factory_path => frozen_source }

      # CandidateRepairScope checks within_method? for 'assessment', which is a different method.
      # Even if descriptors resolve, the method won't match the registered feedback[:method].
      result = attempt.feedback_scope?(metadata: factory_metadata(source_sha: frozen_sha), request: { path: factory_path },
                                       canary: canary, scope: scope, sources: sources)
      expect(result).to be(false)
    end

    # --- Negative: wrong path (context role, not feedback) ---

    it 'rejects a scope targeting the context role path instead of feedback' do
      context_path = factory_features.fetch('context')[:path]
      scope = { path: context_path, source_sha256: frozen_sha, task: 'classify quality',
                statements: [{ method: factory_feedback[:method], line: 28, sha256: Digest::SHA256.hexdigest('placeholder') }] }
      canary = { files: [{ path: context_path, sha256: frozen_sha }], objective: 'classify quality' }
      sources = { context_path => frozen_source }

      result = attempt.feedback_scope?(metadata: factory_metadata(source_sha: frozen_sha), request: { path: context_path },
                                       canary: canary, scope: scope, sources: sources)
      expect(result).to be(false)
    end

    # --- Negative: cross-set substitution ---

    it 'rejects a v1 feedback path with factory_context_v1 metadata (cross-set substitution)' do
      scope = { path: v1_path, source_sha256: v1_sha, task: 'test obligation',
                statements: [{ method: v1_feedback[:method], line: 201, sha256: Digest::SHA256.hexdigest('placeholder') }] }
      canary = { files: [{ path: v1_path, sha256: v1_sha }], objective: 'test obligation' }
      sources = { v1_path => v1_source }

      # factory_context_v1 metadata expects quality_gate.rb, not revision_feedback.rb
      result = attempt.feedback_scope?(metadata: factory_metadata(source_sha: v1_sha), request: { path: v1_path },
                                       canary: canary, scope: scope, sources: sources)
      expect(result).to be(false)
    end

    # --- Negative: unregistered feature set ---

    it 'rejects an unregistered feature set' do
      scope = { path: v1_path, source_sha256: v1_sha, task: 'test',
                statements: [{ method: 'feedback_input', line: 201, sha256: Digest::SHA256.hexdigest('placeholder') }] }
      canary = { files: [{ path: v1_path, sha256: v1_sha }], objective: 'test' }

      result = attempt.feedback_scope?(metadata: { feature_set: 'nonexistent_xyz' }, request: { path: v1_path },
                                       canary: canary, scope: scope, sources: { v1_path => v1_source })
      expect(result).to be(false)
    end
  end

  # --- Negative: successor holds when feature set mismatch ---

  context 'when the canary target does not match the contract feedback target' do
    let(:snapshot) { build_snapshot(feature_set: 'mind_growth_context_v1') }
    let(:source_root) { File.join(@root, 'generation') }
    let(:loaded) { build_loaded(snapshot: snapshot, source_root: source_root) }
    let(:wrong_target) { 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb' }
    let(:policy) do
      build_policy(target: wrong_target, source_sha256: snapshot[:source_digests][wrong_target],
                   feature_set: 'mind_growth_context_v1', method_name: 'location_input')
    end

    before { stub_adoption(loaded: loaded, snapshot: snapshot) }

    it 'holds because the canary target is not the contract feedback file' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { base_path:      @root,
                                                                 local_adoption: { enabled: true, worker_id: reference[:worker_id], mode: 'verified_scope',
feature_set: 'mind_growth_context_v1' } } }) do
        result = resolver.successor(policy: policy, loaded: loaded)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:invalid_successor_request)
      end
    end
  end

  context 'when metadata has an unregistered feature set' do
    let(:snapshot) { build_snapshot(feature_set: 'mind_growth_context_v1') }
    let(:source_root) { File.join(@root, 'generation') }

    it 'holds when the feature set cannot resolve a feedback target' do
      loaded = build_loaded(snapshot: snapshot, source_root: source_root)
      bad_snapshot = snapshot.merge(feature_set: 'nonexistent_feature_set_xyz')
      stub_adoption(loaded: loaded, snapshot: bad_snapshot)

      target = helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v1').fetch('feedback')[:path]
      policy = build_policy(target: target, source_sha256: snapshot[:source_digests][target],
                            feature_set: 'mind_growth_context_v1', method_name: 'feedback_input')
      Legion::Settings.with_overlay(extensions: { mind_growth: { base_path:      @root,
                                                                 local_adoption: { enabled: true, worker_id: reference[:worker_id], mode: 'verified_scope',
feature_set: 'mind_growth_context_v1' } } }) do
        result = resolver.successor(policy: policy, loaded: loaded)
        expect(result[:success]).to be(false)
      end
    end
  end

  # --- mechanism_bound? with feature_set ---

  describe Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt, '#mechanism_bound? feature_set dispatch' do
    let(:attempt) { described_class.new }
    let(:v1_features) { helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v1') }
    let(:factory_features) { helpers::ApprovedSourceSet.features(feature_set: 'factory_context_v1') }

    def mechanism_context(features:)
      loaded_sources = features.to_h do |_role, f|
        [f[:path], { path: "/selected/#{f[:path]}", sha256: 'a' * 64, owner: f[:owner], method: f[:method] }]
      end
      { loaded: { loaded_sources: loaded_sources } }
    end

    def mechanism_binding(features:)
      input_mechanism = features.to_h { |_role, f| [f[:method].to_sym, { path: "/selected/#{f[:path]}", sha256: 'a' * 64 }] }
      { input_mechanism: input_mechanism }
    end

    it 'matches v1 methods when feature_set is mind_growth_context_v1' do
      ctx = mechanism_context(features: v1_features)
      bnd = mechanism_binding(features: v1_features)
      expect(attempt.mechanism_bound?(context: ctx, binding: bnd, feature_set: 'mind_growth_context_v1')).to be(true)
    end

    it 'rejects v1 binding when feature_set is factory_context_v1 (cross-set)' do
      ctx = mechanism_context(features: v1_features)
      bnd = mechanism_binding(features: v1_features)
      expect(attempt.mechanism_bound?(context: ctx, binding: bnd, feature_set: 'factory_context_v1')).to be(false)
    end

    it 'matches factory methods when feature_set is factory_context_v1' do
      ctx = mechanism_context(features: factory_features)
      bnd = mechanism_binding(features: factory_features)
      expect(attempt.mechanism_bound?(context: ctx, binding: bnd, feature_set: 'factory_context_v1')).to be(true)
    end

    it 'falls back to v1 when feature_set is nil (backward compat)' do
      ctx = mechanism_context(features: v1_features)
      bnd = mechanism_binding(features: v1_features)
      expect(attempt.mechanism_bound?(context: ctx, binding: bnd)).to be(true)
    end

    it 'rejects a sha256 mismatch in loaded sources' do
      ctx = mechanism_context(features: v1_features)
      bnd = mechanism_binding(features: v1_features)
      bnd[:input_mechanism][:feedback_input][:sha256] = 'b' * 64
      expect(attempt.mechanism_bound?(context: ctx, binding: bnd, feature_set: 'mind_growth_context_v1')).to be(false)
    end

    it 'fails closed for an unknown non-nil feature_set instead of masquerading as v1' do
      ctx = mechanism_context(features: v1_features)
      bnd = mechanism_binding(features: v1_features)
      # v1 binding would pass with nil or 'mind_growth_context_v1', but an unknown
      # feature_set must return false — not fall back to v1 paths.
      expect(attempt.mechanism_bound?(context: ctx, binding: bnd, feature_set: 'nonexistent_xyz')).to be(false)
    end
  end
end
