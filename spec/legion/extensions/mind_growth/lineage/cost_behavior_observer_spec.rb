# frozen_string_literal: true

require 'legion/extensions/mind_growth/lineage'
require 'tmpdir'
require 'fileutils'

RSpec.describe Legion::Extensions::MindGrowth::Lineage::CostBehaviorObserver do
  subject(:observer) { described_class.new }

  # --- Shared fixtures ---

  let(:evaluation) do
    {
      binding:       {
        policy: { validation: { llm_review: true } },
        limits: { output_tokens: 2_048 }
      },
      counts:        { examples: 12, failures: 4, pending: 0 },
      evaluation_id: 'evaluation-g0'
    }
  end

  let(:verification) do
    {
      binding:         { limits: { output_tokens: 2_048 } },
      candidate:       { passed: true, verdict: 'approve' },
      qualification:   {
        baseline_counts:  { examples: 12, failures: 4 },
        candidate_counts: { examples: 12, failures: 0 }
      },
      approval:        { passed: true, verdict: 'approved' },
      qualified:       true,
      approved:        true,
      verification_id: 'verification-g1'
    }
  end

  # --- Behavior preservation regressions ---

  it 'tallies real evaluation and verification record fields by generation' do
    summary = observer.summarize(generation_records: { 'G0' => [evaluation], 'G1' => [verification] })

    expect(summary['G0']).to include(records_total: 1, evaluation_records: 1, verification_records: 0)
    expect(summary['G0'][:model_invocations][:count]).to eq(0)
    expect(summary['G0'][:tokens]).to include(output_token_limit_max: 2_048, usage_total: nil)
    expect(summary['G0'][:behavior][:counts]).to eq(examples: 12, failures: 4, pending: 0)

    expect(summary['G1']).to include(records_total: 1, evaluation_records: 0, verification_records: 1)
    expect(summary['G1'][:model_invocations][:count]).to eq(0)
    expect(summary['G1'][:behavior][:approved_records]).to eq(1)
    expect(summary['G1'][:behavior][:review_verdicts]).to eq('approve' => 1, 'approved' => 1)
  end

  it 'reports behavior deltas in generation order' do
    deltas = observer.behavior_deltas(generation_records: { 'G0' => [evaluation], 'G1' => [verification] })

    expect(deltas).to eq([
                           {
                             from:            'G0',
                             to:              'G1',
                             counts_delta:    { examples: 0, failures: -4, pending: 0 },
                             approved_delta:  1,
                             qualified_delta: 1
                           }
                         ])
  end

  it 'leaves token usage nil when records contain only output limits' do
    summary = observer.summarize(generation_records: { 'G0' => [evaluation] })

    tokens = summary['G0'][:tokens]
    expect(tokens[:usage_fields]).to eq({})
    expect(tokens[:usage_total]).to be_nil
    expect(tokens[:observed_input_tokens]).to be_nil
    expect(tokens[:observed_output_tokens]).to be_nil
    expect(tokens[:observed_total_tokens]).to be_nil
    expect(tokens[:output_token_limit_max]).to eq(2_048)
    expect(tokens[:coverage_complete]).to eq(false)
    expect(tokens[:requests_with_usage]).to eq(0)
    expect(tokens[:requests_without_usage]).to eq(0)
  end

  # --- Reply-backed rejection ---

  it 'counts a rejected repair with native response metadata as one provider invocation' do
    rejected = {
      binding:          { limits: { output_tokens: 2_048 }, input_sha256: 'abc' },
      status:           'rejected',
      reason:           :outside_repair_scope,
      classification:   'model_generated_repair',
      qualified:        false,
      approved:         false,
      call_id:          'a' * 24,
      admission_sha256: 'sha256-admission',
      native_metadata:  {
        request_id:   'req-rejected-001',
        output_limit: { requested_max_tokens: 2_048, effective_max_tokens: 2_048 },
        stop:         { reason: 'end_turn' },
        tokens:       { output: 85 },
        routing:      { provider: 'bedrock', model: 'claude-sonnet' }
      },
      raw_sha256:       'sha256-raw',
      evaluation_id:    'eval-rejection'
    }

    summary = observer.summarize(generation_records: { 'R0' => [rejected] })
    invocations = summary['R0'][:model_invocations]
    tokens = summary['R0'][:tokens]

    expect(invocations[:count]).to eq(1)
    expect(invocations[:coverage_complete]).to eq(true)
    expect(invocations[:unresponded_admissions]).to eq(0)
    expect(invocations[:conflicting_requests]).to eq(0)

    expect(tokens[:observed_output_tokens]).to eq(85)
    expect(tokens[:observed_input_tokens]).to be_nil
    expect(tokens[:usage_total]).to be_nil
    expect(tokens[:coverage_complete]).to eq(false)
    expect(tokens[:requests_with_usage]).to eq(0)
    expect(tokens[:requests_without_usage]).to eq(1)
  end

  # --- Two distinct IDs with same configured caps ---

  it 'counts two distinct request IDs separately even with identical limits' do
    record_a = {
      binding:         { limits: { output_tokens: 2_048 } },
      call_id:         'a' * 24,
      native_metadata: {
        request_id: 'req-alpha',
        tokens:     { input: 500, output: 40 },
        stop:       { reason: 'end_turn' },
        routing:    { provider: 'bedrock' }
      },
      evaluation_id:   'eval-a'
    }
    record_b = {
      binding:         { limits: { output_tokens: 2_048 } },
      call_id:         'b' * 24,
      native_metadata: {
        request_id: 'req-beta',
        tokens:     { input: 500, output: 60 },
        stop:       { reason: 'end_turn' },
        routing:    { provider: 'bedrock' }
      },
      evaluation_id:   'eval-b'
    }

    summary = observer.summarize(generation_records: { 'D0' => [record_a, record_b] })
    invocations = summary['D0'][:model_invocations]
    tokens = summary['D0'][:tokens]

    expect(invocations[:count]).to eq(2)
    expect(invocations[:coverage_complete]).to eq(true)
    expect(tokens[:observed_input_tokens]).to eq(1_000)
    expect(tokens[:observed_output_tokens]).to eq(100)
    expect(tokens[:observed_total_tokens]).to eq(1_100)
    expect(tokens[:usage_total]).to eq(1_100)
    expect(tokens[:coverage_complete]).to eq(true)
    expect(tokens[:requests_with_usage]).to eq(2)
  end

  # --- Replay / mirror deduplication ---

  it 'deduplicates an identical mirror of the same request ID' do
    original = {
      binding:         { limits: { output_tokens: 2_048 } },
      call_id:         'c' * 24,
      native_metadata: {
        request_id: 'req-replay-001',
        tokens:     { input: 200, output: 50 },
        stop:       { reason: 'end_turn' },
        routing:    { provider: 'bedrock' }
      },
      evaluation_id:   'eval-replay'
    }
    mirror = original.dup

    summary = observer.summarize(generation_records: { 'M0' => [original, mirror] })
    invocations = summary['M0'][:model_invocations]
    tokens = summary['M0'][:tokens]

    expect(invocations[:count]).to eq(1)
    expect(invocations[:coverage_complete]).to eq(true)
    expect(tokens[:observed_input_tokens]).to eq(200)
    expect(tokens[:observed_output_tokens]).to eq(50)
    expect(tokens[:observed_total_tokens]).to eq(250)
    expect(tokens[:usage_total]).to eq(250)
  end

  # --- Coverage gap: admission only without response ---

  it 'marks incomplete when an admission call_id has no matching response' do
    admission_only = {
      binding:       { limits: { output_tokens: 2_048 } },
      call_id:       'd' * 24,
      evaluation_id: 'eval-gap'
    }

    summary = observer.summarize(generation_records: { 'G0' => [admission_only] })
    invocations = summary['G0'][:model_invocations]

    expect(invocations[:count]).to eq(0)
    expect(invocations[:unresponded_admissions]).to eq(1)
    expect(invocations[:coverage_complete]).to eq(false)
    expect(summary['G0'][:tokens][:usage_total]).to be_nil
    expect(summary['G0'][:tokens][:coverage_complete]).to eq(false)
  end

  # --- Conflicting token usage ---

  it 'marks conflicting requests and excludes them from usage totals' do
    record_a = {
      binding:         { limits: { output_tokens: 2_048 } },
      call_id:         'e' * 24,
      native_metadata: {
        request_id: 'req-conflict-001',
        tokens:     { input: 500, output: 40 },
        stop:       { reason: 'end_turn' },
        routing:    { provider: 'bedrock' }
      },
      evaluation_id:   'eval-conflict-a'
    }
    record_b = {
      binding:         { limits: { output_tokens: 2_048 } },
      call_id:         'f' * 24,
      native_metadata: {
        request_id: 'req-conflict-001',
        tokens:     { input: 500, output: 99 },
        stop:       { reason: 'end_turn' },
        routing:    { provider: 'bedrock' }
      },
      evaluation_id:   'eval-conflict-b'
    }

    summary = observer.summarize(generation_records: { 'C0' => [record_a, record_b] })
    invocations = summary['C0'][:model_invocations]
    tokens = summary['C0'][:tokens]

    expect(invocations[:count]).to eq(1)
    expect(invocations[:conflicting_requests]).to eq(1)
    expect(invocations[:coverage_complete]).to eq(false)

    expect(tokens[:observed_input_tokens]).to be_nil
    expect(tokens[:observed_output_tokens]).to be_nil
    expect(tokens[:usage_total]).to be_nil
    expect(tokens[:coverage_complete]).to eq(false)
  end

  # --- Independent reviewer metadata ---

  it 'counts the independent llm_review as a separate provider invocation' do
    reviewed = {
      binding:         { limits: { output_tokens: 2_048 } },
      call_id:         'g' * 24,
      native_metadata: {
        request_id: 'req-repair-002',
        tokens:     { input: 800, output: 120 },
        stop:       { reason: 'end_turn' },
        routing:    { provider: 'bedrock', model: 'claude-sonnet' }
      },
      candidate:       {
        passed:  true,
        verdict: 'approve',
        stages:  {
          llm_review: {
            passed:         true,
            recommendation: 'approve',
            metadata:       {
              request_id:   'req-review-003',
              routing:      { provider: 'bedrock', model: 'claude-sonnet' },
              stop:         { reason: 'end_turn' },
              output_limit: { requested_max_tokens: 2_048, effective_max_tokens: 2_048 },
              tokens:       { output: 45 }
            }
          }
        }
      },
      qualification:   {
        baseline_counts:  { examples: 10, failures: 2 },
        candidate_counts: { examples: 10, failures: 0 }
      },
      approval:        { passed: true, verdict: 'approved' },
      qualified:       true,
      approved:        true,
      verification_id: 'ver-review'
    }

    summary = observer.summarize(generation_records: { 'V0' => [reviewed] })
    invocations = summary['V0'][:model_invocations]
    tokens = summary['V0'][:tokens]

    expect(invocations[:count]).to eq(2)
    expect(invocations[:coverage_complete]).to eq(true)
    expect(tokens[:observed_output_tokens]).to eq(165)
    expect(tokens[:observed_input_tokens]).to eq(800)
    expect(tokens[:usage_total]).to be_nil
    expect(tokens[:coverage_complete]).to eq(false)
    expect(tokens[:requests_with_usage]).to eq(1)
    expect(tokens[:requests_without_usage]).to eq(1)
  end

  # --- Transfer invocation metadata ---

  it 'counts a transfer invocation via :metadata key as a provider call' do
    transfer = {
      binding:       { limits: { output_tokens: 4_096 } },
      call_id:       'h' * 24,
      metadata:      {
        request_id: 'req-transfer-004',
        tokens:     { input: 1_200, output: 300, total: 1_500 },
        stop:       { reason: 'end_turn' },
        routing:    { provider: 'bedrock', model: 'claude-opus' }
      },
      evaluation_id: 'eval-transfer'
    }

    summary = observer.summarize(generation_records: { 'T0' => [transfer] })
    invocations = summary['T0'][:model_invocations]
    tokens = summary['T0'][:tokens]

    expect(invocations[:count]).to eq(1)
    expect(invocations[:coverage_complete]).to eq(true)
    expect(tokens[:observed_input_tokens]).to eq(1_200)
    expect(tokens[:observed_output_tokens]).to eq(300)
    expect(tokens[:observed_total_tokens]).to eq(1_500)
    expect(tokens[:usage_total]).to eq(1_500)
    expect(tokens[:output_token_limit_max]).to eq(4_096)
  end

  # --- Envelope payload unwrapping ---

  it 'unwraps an envelope :payload before accounting' do
    envelope = {
      payload: {
        binding:         { limits: { output_tokens: 2_048 } },
        call_id:         'j' * 24,
        native_metadata: {
          request_id: 'req-envelope-005',
          tokens:     { input: 400, output: 60 },
          stop:       { reason: 'end_turn' },
          routing:    { provider: 'bedrock' }
        },
        evaluation_id:   'eval-envelope'
      }
    }

    summary = observer.summarize(generation_records: { 'E0' => [envelope] })
    invocations = summary['E0'][:model_invocations]
    tokens = summary['E0'][:tokens]

    expect(invocations[:count]).to eq(1)
    expect(invocations[:coverage_complete]).to eq(true)
    expect(tokens[:observed_input_tokens]).to eq(400)
    expect(tokens[:observed_output_tokens]).to eq(60)
    expect(tokens[:observed_total_tokens]).to eq(460)
    expect(tokens[:usage_total]).to eq(460)
  end

  # --- Reported total preferred over input+output sum ---

  it 'uses reported total tokens when present, not input+output sum' do
    record = {
      binding:         { limits: { output_tokens: 2_048 } },
      call_id:         'k' * 24,
      native_metadata: {
        request_id: 'req-total-006',
        tokens:     { input: 500, output: 50, total: 600 },
        stop:       { reason: 'end_turn' },
        routing:    { provider: 'bedrock' }
      },
      evaluation_id:   'eval-total'
    }

    summary = observer.summarize(generation_records: { 'P0' => [record] })
    tokens = summary['P0'][:tokens]

    expect(tokens[:observed_total_tokens]).to eq(600)
    expect(tokens[:usage_total]).to eq(600)
    expect(tokens[:observed_input_tokens]).to eq(500)
    expect(tokens[:observed_output_tokens]).to eq(50)
  end

  # --- Admission+response call_id join ---

  it 'joins an admission call_id with its response and marks coverage complete' do
    record = {
      binding:         { limits: { output_tokens: 2_048 } },
      call_id:         'l' * 24,
      native_metadata: {
        request_id: 'req-join-007',
        tokens:     { input: 300, output: 70 },
        stop:       { reason: 'end_turn' },
        routing:    { provider: 'bedrock' }
      },
      evaluation_id:   'eval-join'
    }

    summary = observer.summarize(generation_records: { 'J0' => [record] })
    invocations = summary['J0'][:model_invocations]

    expect(invocations[:count]).to eq(1)
    expect(invocations[:unresponded_admissions]).to eq(0)
    expect(invocations[:coverage_complete]).to eq(true)
  end

  # --- Response without request_id produces unidentified ---

  it 'tracks response metadata missing a request_id as unidentified' do
    record = {
      binding:         { limits: { output_tokens: 2_048 } },
      call_id:         'm' * 24,
      native_metadata: {
        tokens:  { input: 100, output: 20 },
        stop:    { reason: 'end_turn' },
        routing: { provider: 'bedrock' }
      },
      evaluation_id:   'eval-noid'
    }

    summary = observer.summarize(generation_records: { 'U0' => [record] })
    invocations = summary['U0'][:model_invocations]

    expect(invocations[:count]).to eq(0)
    expect(invocations[:unidentified_responses]).to eq(1)
    expect(invocations[:unresponded_admissions]).to eq(1)
    expect(invocations[:coverage_complete]).to eq(false)
    expect(summary['U0'][:tokens][:usage_total]).to be_nil
  end

  # --- String-keyed records normalize correctly ---

  it 'normalizes string-keyed records to symbols for accounting' do
    record = {
      'binding'         => { 'limits' => { 'output_tokens' => 2_048 } },
      'call_id'         => 'n' * 24,
      'native_metadata' => {
        'request_id' => 'req-string-008',
        'tokens'     => { 'input' => 250, 'output' => 30 },
        'stop'       => { 'reason' => 'end_turn' },
        'routing'    => { 'provider' => 'bedrock' }
      },
      'evaluation_id'   => 'eval-string'
    }

    summary = observer.summarize(generation_records: { 'S0' => [record] })
    invocations = summary['S0'][:model_invocations]
    tokens = summary['S0'][:tokens]

    expect(invocations[:count]).to eq(1)
    expect(invocations[:coverage_complete]).to eq(true)
    expect(tokens[:observed_input_tokens]).to eq(250)
    expect(tokens[:observed_output_tokens]).to eq(30)
  end

  it 'accepts input_tokens/output_tokens/total_tokens aliases' do
    record = {
      binding:         { limits: { output_tokens: 2_048 } },
      call_id:         'o' * 24,
      native_metadata: {
        request_id: 'req-alias-009',
        tokens:     { input_tokens: 400, output_tokens: 80, total_tokens: 480 },
        stop:       { reason: 'end_turn' },
        routing:    { provider: 'bedrock' }
      },
      evaluation_id:   'eval-alias'
    }

    summary = observer.summarize(generation_records: { 'A0' => [record] })
    tokens = summary['A0'][:tokens]

    expect(tokens[:observed_input_tokens]).to eq(400)
    expect(tokens[:observed_output_tokens]).to eq(80)
    expect(tokens[:observed_total_tokens]).to eq(480)
    expect(tokens[:usage_total]).to eq(480)
  end

  it 'handles an empty generation with zero counts and nil usage' do
    summary = observer.summarize(generation_records: { 'Z0' => [] })
    invocations = summary['Z0'][:model_invocations]
    tokens = summary['Z0'][:tokens]

    expect(invocations[:count]).to eq(0)
    expect(invocations[:coverage_complete]).to eq(false)
    expect(tokens[:usage_total]).to be_nil
    expect(tokens[:observed_input_tokens]).to be_nil
    expect(tokens[:observed_output_tokens]).to be_nil
    expect(tokens[:output_token_limit_max]).to be_nil
  end

  it 'does not count configured output_tokens limits as consumed usage' do
    record = {
      binding:       { limits: { output_tokens: 8_192 } },
      evaluation_id: 'eval-limitsonly'
    }

    summary = observer.summarize(generation_records: { 'L0' => [record] })
    tokens = summary['L0'][:tokens]

    expect(tokens[:output_token_limit_max]).to eq(8_192)
    expect(tokens[:observed_input_tokens]).to be_nil
    expect(tokens[:observed_output_tokens]).to be_nil
    expect(tokens[:observed_total_tokens]).to be_nil
    expect(tokens[:usage_total]).to be_nil
    expect(tokens[:usage_fields]).to eq({})
  end

  # --- Nested array token values rejected (flatten fix) ---

  it 'rejects nested array token values as conflicting' do
    record = {
      binding:         { limits: { output_tokens: 2_048 } },
      call_id:         'p' * 24,
      native_metadata: {
        request_id: 'req-nested-010',
        tokens:     { input: [100], output: 50 },
        stop:       { reason: 'end_turn' },
        routing:    { provider: 'bedrock' }
      },
      evaluation_id:   'eval-nested'
    }

    summary = observer.summarize(generation_records: { 'N0' => [record] })
    invocations = summary['N0'][:model_invocations]

    expect(invocations[:count]).to eq(1)
    expect(invocations[:conflicting_requests]).to eq(1)
    expect(summary['N0'][:tokens][:observed_input_tokens]).to be_nil
  end

  # --- trial_usage ---

  describe '#trial_usage' do
    let(:store_class) { Legion::Extensions::Eval::Helpers::ComparisonStore }
    let(:root) { File.realpath(Dir.mktmpdir('cost_observer_trial')) }

    after { FileUtils.rm_rf(root) }

    def write_bare_json(dir, name, data)
      FileUtils.mkdir_p(dir, mode: 0o700)
      File.open(File.join(dir, name), File::WRONLY | File::CREAT | File::EXCL, 0o600) do |f|
        f.write(Legion::JSON.dump(data))
      end
    end

    def write_store_record(dir, name, payload)
      FileUtils.mkdir_p(dir, mode: 0o700)
      store = store_class.new(root: dir, bytes: 4_194_304)
      store.write(name: name, payload: payload)
    end

    it 'counts a root-level repair with matching admission' do
      proposal = {
        binding:         { limits: { output_tokens: 2_048 } },
        status:          'proposed',
        native_metadata: {
          request_id: 'req-trial-001',
          tokens:     { input: 600, output: 90 },
          stop:       { reason: 'end_turn' },
          routing:    { provider: 'bedrock' }
        },
        raw_sha256:      'abc'
      }
      admission = { binding: {}, call_id: 'a' * 24, started_at: '2026-12-28T00:00:00Z' }

      write_bare_json(root, 'repair-aabb00.json', proposal)
      write_bare_json(root, 'repair-attempt-aabb00.json', admission)

      result = observer.trial_usage(root: root)
      invocations = result[:model_invocations]
      tokens = result[:tokens]

      expect(invocations[:count]).to eq(1)
      expect(invocations[:coverage_complete]).to eq(true)
      expect(invocations[:unresponded_admissions]).to eq(0)
      expect(tokens[:observed_input_tokens]).to eq(600)
      expect(tokens[:observed_output_tokens]).to eq(90)
      expect(tokens[:usage_total]).to eq(690)
      expect(tokens[:output_token_limit_max]).to eq(2_048)
    end

    it 'falls back to receipt when proposal lacks native_metadata' do
      proposal = { binding: { limits: { output_tokens: 2_048 } }, status: 'proposed' }
      receipt = {
        status:          'receipt',
        binding:         { limits: { output_tokens: 2_048 } },
        call_id:         'b' * 24,
        native_metadata: {
          request_id: 'req-trial-receipt',
          tokens:     { input: 300, output: 40 },
          stop:       { reason: 'end_turn' },
          routing:    { provider: 'bedrock' }
        }
      }
      admission = { call_id: 'b' * 24, started_at: '2026-12-28T00:00:00Z' }

      write_bare_json(root, 'repair-cc00dd.json', proposal)
      write_bare_json(root, 'repair-receipt-cc00dd.json', receipt)
      write_bare_json(root, 'repair-attempt-cc00dd.json', admission)

      result = observer.trial_usage(root: root)
      expect(result[:model_invocations][:count]).to eq(1)
      expect(result[:tokens][:observed_input_tokens]).to eq(300)
    end

    it 'counts receipt-only repair when no proposal file exists' do
      receipt = {
        status:          'receipt',
        binding:         { limits: { output_tokens: 2_048 } },
        call_id:         'b' * 24,
        native_metadata: {
          request_id: 'req-receipt-only',
          tokens:     { input: 150, output: 25 },
          stop:       { reason: 'end_turn' },
          routing:    { provider: 'bedrock' }
        }
      }
      admission = { call_id: 'b' * 24, started_at: '2026-12-28T00:00:00Z' }

      write_bare_json(root, 'repair-receipt-ee00ff.json', receipt)
      write_bare_json(root, 'repair-attempt-ee00ff.json', admission)

      result = observer.trial_usage(root: root)
      expect(result[:model_invocations][:count]).to eq(1)
      expect(result[:model_invocations][:unresponded_admissions]).to eq(0)
      expect(result[:tokens][:observed_input_tokens]).to eq(150)
    end

    it 'counts a rejected repair joined with its admission call_id' do
      rejected = {
        binding:         { limits: { output_tokens: 2_048 } },
        status:          'rejected',
        reason:          'outside_repair_scope',
        native_metadata: {
          request_id: 'req-trial-rejected',
          tokens:     { output: 10 },
          stop:       { reason: 'end_turn' },
          routing:    { provider: 'bedrock' }
        },
        raw_sha256:      'xyz'
      }
      admission = { call_id: 'c' * 24, started_at: '2026-12-28T00:00:00Z' }

      write_bare_json(root, 'repair-dd00ee.json', rejected)
      write_bare_json(root, 'repair-attempt-dd00ee.json', admission)

      result = observer.trial_usage(root: root)
      expect(result[:model_invocations][:count]).to eq(1)
      expect(result[:model_invocations][:unresponded_admissions]).to eq(0)
      expect(result[:tokens][:observed_output_tokens]).to eq(10)
    end

    it 'counts admission-only without proposal or receipt as unresponded' do
      admission = { call_id: 'h' * 24, started_at: '2026-12-28T00:00:00Z' }
      write_bare_json(root, 'repair-attempt-2200bb.json', admission)

      result = observer.trial_usage(root: root)
      expect(result[:model_invocations][:count]).to eq(0)
      expect(result[:model_invocations][:unresponded_admissions]).to eq(1)
      expect(result[:model_invocations][:coverage_complete]).to eq(false)
      expect(result[:tokens][:usage_total]).to be_nil
    end

    it 'marks incomplete when one of two admissions has no response' do
      proposal = {
        binding:         { limits: { output_tokens: 2_048 } },
        native_metadata: {
          request_id: 'req-arm-a',
          tokens:     { input: 400, output: 60 },
          stop:       { reason: 'end_turn' },
          routing:    { provider: 'bedrock' }
        }
      }
      admission_a = { call_id: 'x' * 24, started_at: '2026-12-28T00:00:00Z' }
      admission_b = { call_id: 'y' * 24, started_at: '2026-12-28T00:01:00Z' }

      write_bare_json(root, 'repair-aa0011.json', proposal)
      write_bare_json(root, 'repair-attempt-aa0011.json', admission_a)
      write_bare_json(root, 'repair-attempt-bb0022.json', admission_b)

      result = observer.trial_usage(root: root)
      expect(result[:model_invocations][:count]).to eq(1)
      expect(result[:model_invocations][:unresponded_admissions]).to eq(1)
      expect(result[:model_invocations][:coverage_complete]).to eq(false)
    end

    it 'reads comparison-arm transfer via authenticated ComparisonStore envelope' do
      arm_dir = File.join(root, 'comparison-arms', 'arm-a1')

      invocation_payload = {
        metadata: {
          request_id: 'req-cmp-transfer',
          tokens:     { input: 1_000, output: 200, total: 1_200 },
          stop:       { reason: 'end_turn' },
          routing:    { provider: 'bedrock' }
        },
        call_id:  'e' * 24
      }
      admission_payload = { call_id: 'e' * 24, started_at: '2026-12-28T00:00:00Z' }

      write_store_record(arm_dir, 'transfer-invocation-bb00cc.json', invocation_payload)
      write_store_record(arm_dir, 'transfer-attempt-bb00cc.json', admission_payload)

      result = observer.trial_usage(root: root)
      invocations = result[:model_invocations]
      tokens = result[:tokens]

      expect(invocations[:count]).to eq(1)
      expect(invocations[:coverage_complete]).to eq(true)
      expect(tokens[:observed_input_tokens]).to eq(1_000)
      expect(tokens[:observed_output_tokens]).to eq(200)
      expect(tokens[:observed_total_tokens]).to eq(1_200)
    end

    it 'reads confirmation-arm transfer via authenticated ComparisonStore envelope' do
      arm_dir = File.join(root, 'confirmation-arms', 'arm-c1')

      invocation_payload = {
        metadata: {
          request_id: 'req-confirm-transfer',
          tokens:     { input: 500, output: 100 },
          stop:       { reason: 'end_turn' },
          routing:    { provider: 'bedrock' }
        },
        call_id:  'f' * 24
      }

      write_store_record(arm_dir, 'transfer-invocation-aa11bb.json', invocation_payload)

      result = observer.trial_usage(root: root)
      expect(result[:model_invocations][:count]).to eq(1)
      expect(result[:tokens][:observed_input_tokens]).to eq(500)
      expect(result[:tokens][:observed_output_tokens]).to eq(100)
    end

    it 'counts independent reviewer metadata from a verification record' do
      verification_record = {
        binding:         { limits: { output_tokens: 2_048 } },
        candidate:       {
          passed: true,
          stages: {
            llm_review: {
              passed:         true,
              recommendation: 'approve',
              metadata:       {
                request_id:   'req-review-trial',
                tokens:       { output: 55 },
                stop:         { reason: 'end_turn' },
                output_limit: { requested_max_tokens: 2_048, effective_max_tokens: 2_048 },
                routing:      { provider: 'bedrock' }
              }
            }
          }
        },
        verification_id: 'ver-abc123'
      }

      write_bare_json(root, 'verification-record-abc123.json', verification_record)

      result = observer.trial_usage(root: root)
      expect(result[:model_invocations][:count]).to eq(1)
      expect(result[:tokens][:observed_output_tokens]).to eq(55)
    end

    it 'returns empty result for a trial root with no call files' do
      result = observer.trial_usage(root: root)
      invocations = result[:model_invocations]
      tokens = result[:tokens]

      expect(invocations[:count]).to eq(0)
      expect(invocations[:coverage_complete]).to eq(false)
      expect(tokens[:usage_total]).to be_nil
      expect(tokens[:output_token_limit_max]).to be_nil
    end

    it 'skips non-hex-id filenames' do
      proposal = {
        binding:         { limits: { output_tokens: 2_048 } },
        native_metadata: {
          request_id: 'req-should-not-count',
          tokens:     { input: 999, output: 999 },
          routing:    { provider: 'bedrock' }
        }
      }
      write_bare_json(root, 'repair-NOTAHEXID.json', proposal)

      good = {
        binding:         { limits: { output_tokens: 2_048 } },
        native_metadata: {
          request_id: 'req-good-hex',
          tokens:     { input: 50, output: 10 },
          routing:    { provider: 'bedrock' }
        }
      }
      write_bare_json(root, 'repair-aabb11.json', good)

      result = observer.trial_usage(root: root)
      expect(result[:model_invocations][:count]).to eq(1)
      expect(result[:tokens][:observed_input_tokens]).to eq(50)
    end

    it 'handles malformed JSON files gracefully' do
      FileUtils.mkdir_p(root, mode: 0o700)
      File.open(File.join(root, 'repair-deadbeef.json'), 'w', 0o600) { |f| f.write('not json{{{') }

      result = observer.trial_usage(root: root)
      expect(result[:model_invocations][:count]).to eq(0)
      expect(result[:model_invocations][:coverage_complete]).to eq(false)
    end

    it 'skips arm without valid ComparisonStore and does not mark coverage complete' do
      arm_dir = File.join(root, 'comparison-arms', 'arm-broken')
      FileUtils.mkdir_p(arm_dir, mode: 0o700)
      # No .authentication-key → store reader fails
      File.open(File.join(arm_dir, 'transfer-invocation-aabb00.json'), 'w', 0o600) { |f| f.write('{}') }

      result = observer.trial_usage(root: root)
      expect(result[:model_invocations][:count]).to eq(0)
      expect(result[:model_invocations][:coverage_complete]).to eq(false)
    end

    it 'combines root repair, comparison arm transfer, and confirmation arm transfer' do
      write_bare_json(root, 'repair-aa0011.json', {
                        binding:         { limits: { output_tokens: 2_048 } },
                        native_metadata: { request_id: 'req-root', tokens: { input: 100, output: 20 }, routing: { provider: 'bedrock' } }
                      })
      write_bare_json(root, 'repair-attempt-aa0011.json', { call_id: 'i' * 24, started_at: '2026-12-28T00:00:00Z' })

      cmp_dir = File.join(root, 'comparison-arms', 'arm-x1')
      write_store_record(cmp_dir, 'transfer-invocation-bb0022.json', {
                           metadata: { request_id: 'req-cmp', tokens: { input: 200, output: 30 }, routing: { provider: 'bedrock' } },
                           call_id:  'j' * 24
                         })

      conf_dir = File.join(root, 'confirmation-arms', 'arm-y1')
      write_store_record(conf_dir, 'transfer-invocation-cc0033.json', {
                           metadata: { request_id: 'req-conf', tokens: { input: 300, output: 40 }, routing: { provider: 'bedrock' } },
                           call_id:  'k' * 24
                         })

      result = observer.trial_usage(root: root)
      expect(result[:model_invocations][:count]).to eq(3)
      expect(result[:model_invocations][:coverage_complete]).to eq(true)
      expect(result[:tokens][:observed_input_tokens]).to eq(600)
      expect(result[:tokens][:observed_output_tokens]).to eq(90)
      expect(result[:tokens][:usage_total]).to eq(690)
    end
  end
end
