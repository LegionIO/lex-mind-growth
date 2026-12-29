# frozen_string_literal: true

require 'tmpdir'
require 'etc'
require 'legion/extensions/mind_growth/helpers/successor_worker'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorWorker do
  let(:reference) do
    { generation_id: 'a' * 64, selection_id: 'b' * 64, manifest_sha256: 'c' * 64, worker_id: 'successor-worker' }
  end
  let(:selection) { { status: :restart_required, reference: reference, **reference } }
  let(:growth) do
    {
      enabled: true, autonomous_build: true, base_path: @root,
      canary: { objective: 'successor control' },
      build: { timeout_ms: 15_000 },
      local_adoption: {
        enabled: true, worker_id: reference[:worker_id], mode: 'verified_scope', verification_id: nil,
        scope_sha256: nil, feature_set: 'mind_growth_context_v1',
        source_scopes: { context: 'd' * 64, feedback: 'e' * 64 },
        rollback: { enabled: false, expected_generation_id: nil }
      },
      local_verification: { enabled: false, request: nil, input_action: 'dispatch', repair: { enabled: false } }
    }
  end

  around do |example|
    Dir.mktmpdir('successor-worker-', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end
  end

  it 'runs each resume in a fresh native Ruby process and preserves the failed cold binding' do
    worker = described_class.new(root: @root)

    first = worker.resume(selection: selection)
    second = worker.resume(selection: selection)

    expect(first).to include(success: false, reason: :successor_restart_mismatch)
    expect(second).to include(success: false, reason: :successor_restart_mismatch)
    expect(first.dig(:resumed_worker, :pid)).to be_a(Integer)
    expect(second.dig(:resumed_worker, :pid)).to be_a(Integer)
    expect(first.dig(:resumed_worker, :pid)).not_to eq(second.dig(:resumed_worker, :pid))
    expect(first.dig(:resumed_worker, :role)).to eq('g1')
    expect(second.dig(:resumed_worker, :role)).to eq('g1')
  end

  it 'refuses a G0 cold start when its claimed G1 parent archive does not exist' do
    worker = described_class.new(root: @root)
    target = 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb'
    scope = { path: target, source_sha256: 'd' * 64, task: 'successor control',
              statements: [{ method: 'location_input', line: 1, sha256: 'e' * 64 }] }
    request = { mode: 'baseline', source_layout: 'canonical', source_root: @root, path: target,
                trial_id: 'g0-control', run_id: 'g0', scope_path: File.join(@root, 'scope.json'), scope_sha256: 'd' * 64,
                spec_path: File.join(@root, 'spec.rb'), spec_sha256: 'f' * 64,
                prelude_path: File.join(@root, 'prelude.rb'), prelude_sha256: '0' * 64,
                suite_path: File.join(@root, 'suite.json'), suite_sha256: '1' * 64, selected_baseline: reference }
    repair = { enabled: true, scope: scope, provider: nil, instance: nil, model: nil, seed: nil, temperature: nil, top_p: nil }
    canary = { source: 'operator', repository: 'LegionIO/lex-mind-growth', base_revision: 'a' * 40,
               objective: 'successor control', files: [{ path: target, sha256: 'd' * 64 }] }
    job = { canary: canary, local_verification: { enabled: true, input_action: 'dispatch', request: request, repair: repair } }

    parent = { kind: 'evaluation', id: 'f' * 64, record_sha256: 'e' * 64 }
    enrollment = { selected_reference: nil }
    result = worker.advance(role: :g0, job: job, parent: parent, enrollment: enrollment, store: @root)

    expect(result).to include(success: false, status: :held, reason: :successor_worker_failed)
    expect(result).not_to have_key(:worker)
  end

  # ── Permanent reconciliation regressions ───────────────────────────

  it 'restores an already-published arm from its archive without spawning a new worker' do
    worker = described_class.new(root: @root)
    parent = { kind: 'evaluation', id: 'f' * 64, record_sha256: 'e' * 64 }
    store = File.join(@root, 'comparison-arms', 'test-arm')
    FileUtils.mkdir_p(store, mode: 0o700)

    # Write a marker file (admission) — this represents a spent admission
    marker = { binding: {}, call_id: 'a' * 24, started_at: '2026-12-28T00:00:00Z' }
    File.write(File.join(store, "repair-attempt-#{parent[:id]}.json"), Legion::JSON.dump(marker))

    # advance_comparison should delegate to CandidateRepair#advance_comparison
    # which authenticates the saved arm. We stub it to verify no process spawn.
    repair = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateRepair)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateRepair).to receive(:new).and_return(repair)
    allow(repair).to receive(:advance_comparison).and_return(
      success: false, status: :held, reason: :invalid_comparison_archive
    )

    target = 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb'
    scope = { path: target, source_sha256: 'd' * 64, task: 'successor control',
              statements: [{ method: 'location_input', line: 1, sha256: 'e' * 64 }] }
    request = { mode: 'baseline', source_layout: 'canonical', source_root: @root, path: target,
                trial_id: 'g0-control', run_id: 'g0', scope_path: File.join(@root, 'scope.json'), scope_sha256: 'd' * 64,
                spec_path: File.join(@root, 'spec.rb'), spec_sha256: 'f' * 64,
                prelude_path: File.join(@root, 'prelude.rb'), prelude_sha256: '0' * 64,
                suite_path: File.join(@root, 'suite.json'), suite_sha256: '1' * 64, selected_baseline: reference }
    repair_policy = { enabled: true, scope: scope, provider: nil, instance: nil, model: nil, seed: nil, temperature: nil, top_p: nil }
    canary = { source: 'operator', repository: 'LegionIO/lex-mind-growth', base_revision: 'a' * 40,
               objective: 'successor control', files: [{ path: target, sha256: 'd' * 64 }] }
    job = { canary: canary, local_verification: { enabled: true, input_action: 'dispatch', request: request, repair: repair_policy } }
    enrollment = { selected_reference: nil, parent: parent }

    result = worker.advance(role: :g0, job: job, parent: parent, enrollment: enrollment, store: store)

    # It should have used CandidateRepair, not spawned a worker
    expect(repair).to have_received(:advance_comparison)
    expect(result).to include(success: false, reason: :invalid_comparison_archive)
  end

  it 'returns :invalid_comparison_archive when only a symlink marker exists in the arm store' do
    worker = described_class.new(root: @root)
    parent = { kind: 'evaluation', id: 'f' * 64, record_sha256: 'e' * 64 }
    store = File.join(@root, 'comparison-arms', 'symlink-arm')
    FileUtils.mkdir_p(store, mode: 0o700)

    # Create a symlink instead of a real file
    target_path = File.join(@root, 'fake-marker.json')
    File.write(target_path, '{}')
    File.symlink(target_path, File.join(store, "repair-attempt-#{parent[:id]}.json"))

    target = 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb'
    scope = { path: target, source_sha256: 'd' * 64, task: 'successor control',
              statements: [{ method: 'location_input', line: 1, sha256: 'e' * 64 }] }
    request = { mode: 'baseline', source_layout: 'canonical', source_root: @root, path: target,
                trial_id: 'g0-control', run_id: 'g0', scope_path: File.join(@root, 'scope.json'), scope_sha256: 'd' * 64,
                spec_path: File.join(@root, 'spec.rb'), spec_sha256: 'f' * 64,
                prelude_path: File.join(@root, 'prelude.rb'), prelude_sha256: '0' * 64,
                suite_path: File.join(@root, 'suite.json'), suite_sha256: '1' * 64, selected_baseline: reference }
    repair_policy = { enabled: true, scope: scope, provider: nil, instance: nil, model: nil, seed: nil, temperature: nil, top_p: nil }
    canary = { source: 'operator', repository: 'LegionIO/lex-mind-growth', base_revision: 'a' * 40,
               objective: 'successor control', files: [{ path: target, sha256: 'd' * 64 }] }
    job = { canary: canary, local_verification: { enabled: true, input_action: 'dispatch', request: request, repair: repair_policy } }
    enrollment = { selected_reference: nil, parent: parent }

    result = worker.advance(role: :g0, job: job, parent: parent, enrollment: enrollment, store: store)
    expect(result).to include(success: false, reason: :invalid_comparison_archive)
  end

  it 'accepts an active selection for resume (not only restart_required)' do
    active_selection = selection.merge(status: :active)
    worker = described_class.new(root: @root)
    result = worker.resume(selection: active_selection)
    # It should attempt a launch (and fail in cold binding), not refuse with :invalid_successor_selection
    expect(result[:reason]).not_to eq(:invalid_successor_selection)
  end

  context 'with a confirmation inference request' do
    let(:growth) do
      super().merge(
        canary_limits:      { output_tokens: 2048 },
        local_verification: {
          successor: { repair: { enabled: true, provider: nil, instance: nil, model: nil, seed: nil, temperature: nil, top_p: nil } }
        }
      )
    end

    it 'refuses to route confirmation without authenticated completed recovery' do
      request = {
        messages: [{ role: 'user', content: 'public transfer input' }], system: 'transfer confirmation',
        schema: { name: 'mind_growth_edits' }, intent: { capability: 'reasoning' },
        tools: [], tool_choice: { mode: 'none' }, debate: false, maximum_attempts: 1, include_metadata: true, max_tokens: 2048,
        caller: { source: 'lex-mind-growth', extension: 'lex-mind-growth', operation: 'local_verification_transfer_repair',
                  requested_by: { identity: 'mind_growth', type: 'service', credential: 'internal' } }
      }
      parent, child = UNIXSocket.pair
      described_class::Channel.new(socket: child).write(dispatch: request)
      wire = described_class::Channel.new(socket: parent)
      worker = described_class.new(root: @root)
      expect(Legion::LLM).not_to receive(:structured)
      expect { worker.send(:exchange, wire: wire, task: { role: 'g1', selection: selection }) }
        .to raise_error(IOError, 'Unenrolled Growth dispatch')
    ensure
      parent&.close
      child&.close
    end
  end
end
