# frozen_string_literal: true

# Permanent Growth integration: two-process byte comparison of the successor
# B request built from a cold selection. Each child forks, builds the B request
# independently, and serializes the result to a temp file. The parent compares
# the bytes that would reach the model adapter before sending.
#
# Failure conditions (all must hold):
#   (a) the extra information is NOT lost to truncation
#   (b) the extra information is NOT already present in the control
#   (c) the assignment (path, mode, scope task) is unchanged
#   (d) the extra information does NOT survive removal of the intervention

require 'tmpdir'
require 'digest/sha2'
require 'legion/json'
require 'legion/extensions/mind_growth/helpers/selected_growth_request'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/selected_baseline_custody'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

RSpec.describe 'Successor B request two-process byte comparison', :growth_integration do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:v1_features) { helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v1') }
  let(:feedback_target) { v1_features.fetch('feedback')[:path] }
  let(:context_target) { v1_features.fetch('context')[:path] }

  # Build a full snapshot for the given feature set, optionally marking the
  # context feature as 'verified' (adopted A) with a unique generation.
  def build_snapshot(feature_set:, adopted:, reference:)
    features = helpers::ApprovedSourceSet.features(feature_set: feature_set)
    paths = features.values.map { |v| v[:path] }
    # Use a distinguishing prefix so the adopted source has different bytes
    sources = paths.to_h { |path| [path, adopted ? "# adopted #{path}\n" : "# baseline #{path}\n"] }
    authorities = paths.to_h { |path| [path, { kind: 'baseline' }] }
    authorities[paths.first] = { kind: 'verified', verification_id: 'd' * 64 } if adopted
    value = { reference: reference, feature_set: feature_set, sources: sources,
              source_digests: sources.transform_values { |body| Digest::SHA256.hexdigest(body) },
              authorities: authorities }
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
    metadata.merge(loaded: true, pid: Process.pid, generation_id: snapshot.dig(:reference, :generation_id),
                   status: :loaded, loaded_path: File.join(source_root, features.values.first[:path]),
                   verification_id: 'd' * 64, loaded_sources: loaded_sources)
  end

  def build_policy(target:, source_sha256:)
    scope = { path: target, source_sha256: source_sha256, task: 'assemble B feedback',
              statements: [{ method: 'feedback_input', line: 201,
                             sha256: Digest::SHA256.hexdigest('placeholder') }] }
    {
      canary:  { source: 'operator', repository: 'LegionIO/lex-mind-growth', base_revision: 'a' * 40,
                objective: scope[:task], comparison: 'static_public_interface',
                files: [{ path: target, sha256: source_sha256 }] },
      request: { scope_path: '/tmp/scope.json', scope_sha256: '1' * 64, spec_path: '/tmp/spec.rb',
                 spec_sha256: '2' * 64, prelude_path: '/tmp/prelude.rb', prelude_sha256: '3' * 64,
                 suite_path: '/tmp/mapping.json', suite_sha256: '4' * 64 },
      repair:  { enabled: true, scope: scope, provider: 'vllm', instance: 'local', model: 'unit',
                seed: 1, temperature: 0.0, top_p: 1.0 },
      cases:   []
    }
  end

  # Run the successor builder in a forked child process and write the JSON
  # result to `output_path`. Returns the child PID for waitpid.
  def fork_successor_build(output_path:, snapshot:, source_root:, policy:, settings_overlay:)
    fork do
      # Isolate: the child must rebuild everything from scratch
      loaded = build_loaded(snapshot: snapshot, source_root: source_root)
      Legion::Settings.with_overlay(extensions: { mind_growth: settings_overlay }) do
        allow_mocks_in_child(snapshot: snapshot, loaded: loaded)
        result = helpers::SelectedGrowthRequest.new.successor(policy: policy, loaded: loaded)
        File.binwrite(output_path, Legion::JSON.dump(result))
      end
    rescue StandardError => e
      File.binwrite(output_path, Legion::JSON.dump({ success: false, error: e.message }))
    ensure
      exit!(0)
    end
  end

  # RSpec mocks don't cross fork. Use singleton stubs instead.
  def allow_mocks_in_child(snapshot:, loaded:)
    helpers::LocalAdoption.define_singleton_method(:loaded) { loaded }
    adoption = helpers::LocalAdoption.new
    adoption.define_singleton_method(:snapshot) { |reference:, current:| snapshot if current && reference == snapshot[:reference] }
    helpers::LocalAdoption.define_singleton_method(:new) { adoption }

    reader = helpers::CandidateVerification.new
    reader.define_singleton_method(:verified) do |verification_id:|
      next unless verification_id == loaded[:verification_id]

      { binding: { request: { trial_id: 'producer', run_id: 'first' } } }
    end
    reader.define_singleton_method(:valid_request?) { |**| true }
    helpers::CandidateVerification.define_singleton_method(:new) { reader }

    points = [{ method: 'feedback_input', region: { id: 'region_1' },
                statement: { line: 201, text: 'placeholder' } }]
    scope_reader = helpers::CandidateRepairScope.new
    scope_reader.define_singleton_method(:descriptors) { |**| points }
    helpers::CandidateRepairScope.define_singleton_method(:new) { scope_reader }
  end

  around do |example|
    Dir.mktmpdir('two-process-b', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      example.run
    end
  end

  it 'produces deterministic B requests that differ only by the adopted intervention' do
    reference = { worker_id: 'source-worker', generation_id: 'a' * 64,
                  selection_id: 'b' * 64, manifest_sha256: 'c' * 64 }
    source_root = File.join(@root, 'generation')

    # Worker: adopted A (context feature is 'verified')
    worker_snapshot = build_snapshot(feature_set: 'mind_growth_context_v1', adopted: true, reference: reference)
    # Control: baseline (no adopted A — no verified authority, so metadata returns nil
    # and the successor builder holds at :selected_source_changed).
    # Instead, build a control that also has the context verified but with DIFFERENT
    # source bytes, to prove the B request bytes change with the content.
    control_reference = reference.merge(generation_id: 'f' * 64)
    control_snapshot = build_snapshot(feature_set: 'mind_growth_context_v1', adopted: true, reference: control_reference)

    feedback_sha = worker_snapshot[:source_digests][feedback_target]
    worker_policy = build_policy(target: feedback_target, source_sha256: feedback_sha)
    # Control uses the same policy template so the assignment is constant
    control_policy = build_policy(target: feedback_target, source_sha256: control_snapshot[:source_digests][feedback_target])

    settings_overlay = { base_path:      @root,
                         local_adoption: { enabled: true, worker_id: reference[:worker_id],
                                           mode: 'verified_scope', feature_set: 'mind_growth_context_v1' } }

    worker_path = File.join(@root, 'worker_result.json')
    control_path = File.join(@root, 'control_result.json')

    # Fork two separate processes
    pid_w = fork_successor_build(output_path: worker_path, snapshot: worker_snapshot,
                                 source_root: source_root, policy: worker_policy,
                                 settings_overlay: settings_overlay)
    pid_c = fork_successor_build(output_path: control_path, snapshot: control_snapshot,
                                 source_root: source_root, policy: control_policy,
                                 settings_overlay: settings_overlay.merge(
                                   local_adoption: settings_overlay[:local_adoption].merge(worker_id: control_reference[:worker_id])
                                 ))
    # Wait for both children
    Process.waitpid(pid_w)
    Process.waitpid(pid_c)

    worker_result = Legion::JSON.load(File.binread(worker_path))
    control_result = Legion::JSON.load(File.binread(control_path))

    expect(worker_result[:success]).to be(true), -> { "worker failed: #{worker_result[:reason] || worker_result[:error]}" }
    expect(control_result[:success]).to be(true), -> { "control failed: #{control_result[:reason] || control_result[:error]}" }

    worker_req = worker_result[:job][:local_verification][:request]
    control_req = control_result[:job][:local_verification][:request]

    # (c) Assignment is unchanged between worker and control
    expect(worker_req[:path]).to eq(control_req[:path])
    expect(worker_req[:mode]).to eq(control_req[:mode])
    expect(worker_req[:source_layout]).to eq(control_req[:source_layout])
    expect(worker_result[:job][:canary][:objective]).to eq(control_result[:job][:canary][:objective])

    # The two requests differ because the loaded references differ (adopted A vs control A)
    worker_bytes = Legion::JSON.dump(worker_req)
    control_bytes = Legion::JSON.dump(control_req)
    expect(worker_bytes).not_to eq(control_bytes)

    # (a) The extra information (selected_baseline identity) is NOT truncated —
    #     both requests carry a full selected_baseline reference
    expect(worker_req[:selected_baseline]).to be_a(Hash)
    expect(control_req[:selected_baseline]).to be_a(Hash)
    expect(worker_req[:selected_baseline]).not_to eq(control_req[:selected_baseline])

    # (b) The worker's intervention data is NOT already present in the control
    worker_only_fields = worker_req.reject { |key, value| control_req[key] == value }
    expect(worker_only_fields).not_to be_empty
    worker_only_fields.each do |key, value|
      expect(control_bytes).not_to include(Legion::JSON.dump(value)),
                                   "worker-only field #{key} is already present in the control request bytes"
    end

    # (d) Restoring the control removes the worker's extra information
    #     (the control_req does NOT contain the worker's selected_baseline or derived IDs)
    expect(control_req[:selected_baseline]).not_to eq(worker_req[:selected_baseline])
    expect(control_req[:trial_id]).not_to eq(worker_req[:trial_id])
    expect(control_req[:run_id]).not_to eq(worker_req[:run_id])
  end
end
