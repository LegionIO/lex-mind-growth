# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/selected_growth_request'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SelectedGrowthRequest do
  let(:resolver) { described_class.new }
  let(:reference) { { worker_id: 'source-worker', generation_id: 'a' * 64, selection_id: 'b' * 64, manifest_sha256: 'c' * 64 } }
  let(:request) { { mode: 'baseline', trial_id: 'ordinary-next', run_id: 'second', path: 'lib/product.rb' } }
  let(:snapshot) do
    paths = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v1').values.map { |v| v[:path] }
    sources = paths.to_h { |path| [path, "# pinned #{path}\n"] }
    authorities = paths.to_h { |path| [path, { kind: 'baseline' }] }
    authorities[paths.first] = { kind: 'verified', verification_id: 'd' * 64 }
    value = { reference: reference, feature_set: 'mind_growth_context_v1', sources: sources,
              source_digests: sources.transform_values { |body| Digest::SHA256.hexdigest(body) }, authorities: authorities }
    value[:source_set_sha256] = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(
      value: value.slice(:feature_set, :source_digests, :authorities)
    )
    value
  end
  let(:metadata) { Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.metadata(snapshot: snapshot) }

  around do |example|
    Dir.mktmpdir('selected-next-job', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      policy = { enabled: true, worker_id: reference[:worker_id], mode: 'verified_scope', feature_set: 'mind_growth_context_v1' }
      Legion::Settings.with_overlay(extensions: { mind_growth: { base_path: @root, local_adoption: policy } }) { example.run }
    end
  end

  before do
    @loaded = metadata.merge(loaded: true, pid: Process.pid, generation_id: reference[:generation_id])
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:loaded) { @loaded }
    @adoption = instance_double(Legion::Extensions::MindGrowth::Helpers::LocalAdoption)
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:new).and_return(@adoption)
    allow(@adoption).to receive(:snapshot).with(reference: reference, current: true).and_return(snapshot)
    @reader = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(@reader)
    @producer_requests = [{ trial_id: 'producer', run_id: 'first' }]
    allow(@adoption).to receive(:producer_requests).with(reference: reference) { @producer_requests }
  end

  it 'derives the pin from actual current loaded state without changing the frozen input or writing a handoff' do
    result = resolver.resolve(request: request)
    expect(result).to include(success: true, request: request.merge(selected_baseline: reference), selected_baseline: metadata)
    expect(request).not_to have_key(:selected_baseline)
    expect(result[:selected_baseline]).not_to have_key(:sources)
    expect(Dir.children(@root)).to be_empty
  end

  it 'keeps both legacy and enrolled baseline G0 requests unchanged' do
    Legion::Settings.with_overlay(extensions: { mind_growth: { local_adoption: { feature_set: nil } } }) do
      expect(resolver.resolve(request: request)).to eq(success: true, request: request)
    end
    @loaded = { status: :baseline, loaded: false, generation_id: nil, reference: nil, pid: Process.pid }
    expect(resolver.resolve(request: request)).to eq(success: true, request: request)
    expect(@adoption).not_to have_received(:snapshot)
  end

  it 'refuses a manual alternate selection, wrong process binding or changed current selection' do
    expect(resolver.resolve(request: request.merge(selected_baseline: reference.merge(generation_id: 'e' * 64))))
      .to include(success: false, reason: :selected_source_reference_mismatch)
    @loaded = @loaded.merge(pid: Process.pid + 1)
    expect(resolver.resolve(request: request)).to include(reason: :selected_source_not_loaded)
    @loaded = @loaded.merge(pid: Process.pid)
    allow(@adoption).to receive(:snapshot).and_return(nil)
    expect(resolver.resolve(request: request)).to include(reason: :selected_source_changed)
  end

  it 'cannot turn the already spent producer job into a fresh selected-source budget' do
    prior = { mode: 'baseline', trial_id: 'producer', run_id: 'first' }
    expect(resolver.resolve(request: prior)).to include(success: false, reason: :selected_producer_job_completed)
    expect(Dir.children(@root)).to be_empty
  end

  it 'does not change the selected reference of an already admitted normal job' do
    id = 'f' * 64
    File.write(File.join(@root, "evaluation-record-#{id}.json"), '{}')
    allow(@reader).to receive(:execution_evidence).with(kind: 'evaluation', id: id)
                                                  .and_return(request: request.merge(selected_baseline: reference.merge(generation_id: 'e' * 64)))
    expect(resolver.resolve(request: request)).to include(success: false, reason: :selected_job_request_changed)
  end
  it 'constructs a distinct canonical B job pinned to the cold G1 source' do
    target = Legion::Extensions::MindGrowth::Helpers::LocalAdoption::FEEDBACK_TARGET
    source = snapshot[:sources].fetch(target)
    source_root = File.join(@root, 'generation')
    loaded_sources = snapshot[:source_digests].to_h do |path, sha256|
      feature = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: snapshot[:feature_set]).values.find { |item| item[:path] == path }
      [path, { path: File.join(source_root, path), sha256: sha256, owner: feature[:owner], method: feature[:method] }]
    end
    @loaded = @loaded.merge(status: :loaded, loaded_path: File.join(source_root, Legion::Extensions::MindGrowth::Helpers::LocalAdoption::TARGET),
                            verification_id: 'd' * 64, loaded_sources: loaded_sources)
    allow(@reader).to receive(:valid_request?).and_return(true)
    points = [{ method: 'feedback_input', region: { id: 'region_1' }, statement: { line: 201, text: 'data[:retained_checks] = checks' } }]
    scope = { path: target, source_sha256: Digest::SHA256.hexdigest(source), task: 'assemble B feedback',
              statements: [{ method: 'feedback_input', line: 201, sha256: Digest::SHA256.hexdigest(points.first[:statement][:text]) }] }
    scope_reader = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope, descriptors: points)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope).to receive(:new).and_return(scope_reader)
    policy = {
      canary:  { source: 'operator', repository: 'LegionIO/lex-mind-growth', base_revision: 'a' * 40,
                objective: scope[:task], comparison: 'static_public_interface',
                files: [{ path: target, sha256: scope[:source_sha256] }] },
      request: { scope_path: '/tmp/scope.json', scope_sha256: '1' * 64, spec_path: '/tmp/spec.rb', spec_sha256: '2' * 64,
                 prelude_path: '/tmp/prelude.rb', prelude_sha256: '3' * 64, suite_path: '/tmp/mapping.json',
                 suite_sha256: '4' * 64 },
      repair:  { enabled: true, scope: scope, provider: 'vllm', instance: 'local', model: 'unit', seed: 1, temperature: 0.0, top_p: 1.0 },
      cases:   []
    }

    result = resolver.successor(policy: policy, loaded: @loaded)
    expect(result[:success]).to be(true)
    expect(result[:job][:canary]).to eq(policy[:canary])
    expect(result[:job][:local_verification][:request]).to include(mode: 'baseline', source_layout: 'canonical',
                                                                   path: target, selected_baseline: reference)
    expect(result[:job][:local_verification][:request]).to include(trial_id: start_with('b-'), run_id: start_with('b-'))
    expect(result[:job][:local_verification][:request][:source_root]).to eq(source_root)
    expect(result[:job][:local_verification][:repair]).to eq(policy[:repair])

    unknown = policy.merge(input_comparison: { mechanism: 'unregistered_observation' })
    expect(resolver.successor(policy: unknown, loaded: @loaded)).to include(success: false, reason: :successor_policy_required)
    %w[sibling_literal_exclusion_v1 sibling_visibility_exclusion_v1 sibling_alias_declaration_v1].each do |mechanism|
      incompatible = policy.merge(input_comparison: { mechanism: mechanism })
      expect(resolver.successor(policy: incompatible, loaded: @loaded)).to include(success: false, reason: :unsupported_successor_comparison)
      changed = policy.merge(input_comparison: { mechanism: mechanism, drop_guards: true })
      expect(resolver.successor(policy: changed, loaded: @loaded)).to include(success: false, reason: :successor_policy_required)
    end

    # A later independently approved A can retain an earlier B as its edit
    # base. The native snapshot reader remains the authority for both sources.
    snapshot[:authorities][target] = { kind: 'verified', verification_id: 'e' * 64 }
    snapshot[:source_set_sha256] = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(
      value: snapshot.slice(:feature_set, :source_digests, :authorities)
    )
    @loaded = @loaded.merge(Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.metadata(snapshot: snapshot))
    @producer_requests << { trial_id: 'previous-feedback', run_id: 'previous-run' }
    continued = resolver.successor(policy: policy, loaded: @loaded)
    expect(continued[:success]).to be(true)
    expect(continued.dig(:job, :local_verification, :request)).to include(source_root: source_root, selected_baseline: reference)
    expect(continued.dig(:job, :local_verification, :repair, :scope, :source_sha256)).to eq(Digest::SHA256.hexdigest(source))

    @loaded = @loaded.merge(verification_id: 'e' * 64)
    expect(resolver.successor(policy: policy, loaded: @loaded)).to include(success: false, reason: :selected_source_changed)
  end

  it 'rejects a malformed successor policy before reading a selected source' do
    policy = { canary: {}, request: { proposal_path: '/tmp/proposal.json' }, repair: {}, cases: [] }

    expect(resolver.successor(policy: policy, loaded: @loaded)).to include(success: false, reason: :successor_policy_required)
  end
end
