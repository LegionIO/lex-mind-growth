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

  it 'keeps G1 target authority in the G0 request without binding it to the proposer' do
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

    expect(result).not_to include(reason: :unexpected_selected_binding)
    expect(result.dig(:worker, :role)).to eq('g0')
    expect(result.dig(:worker, :status).to_s).to eq('baseline')
    expect(result.dig(:worker, :adoption)).to be_nil
  end
end
