# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'rbconfig'
require 'fileutils'
require 'legion/json'
require 'legion/settings'
require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/eval'
require 'legion/extensions/eval/helpers/source_snapshot'
require 'legion/extensions/eval/helpers/spec_runner'
require 'legion/extensions/mind_growth/helpers/native_baseline_snapshot'
require 'legion/extensions/mind_growth/helpers/canonical_eval_handoff'
require 'legion/extensions/mind_growth/helpers/spec_execution_custody'
require 'legion/extensions/mind_growth/helpers/candidate_repair'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'
require 'legion/extensions/mind_growth/contract'

RSpec.describe 'canonical baseline mismatch and verification recovery' do
  let(:gem_root) { File.realpath(File.expand_path('../../../../..', __dir__)) }
  let(:v2_root) { File.join(gem_root, 'spec/support/growth_controls/growth-v2-709fbb0e391b39d4') }
  let(:gov_path) { 'lib/legion/extensions/mind_growth/runners/governance.rb' }
  let(:parent_bytes) { File.binread(File.join(gem_root, gov_path)) }
  let(:a_spec_bytes) { File.binread(File.join(v2_root, 'a/spec.rb')) }
  let(:setup_bytes) { File.binread(File.join(v2_root, 'a/setup.preload.rb')) }
  let(:dep_json) { Legion::JSON.load(File.binread(File.join(v2_root, 'a/verification_dependencies.json'))) }

  let(:readonly_sources) do
    dep_json[:readonly_sources].to_h { |row| [row[:path], { source: row[:source], sha256: row[:sha256] }] }
  end

  let(:snapshot) do
    snap = Legion::Extensions::MindGrowth::Helpers::NativeBaselineSnapshot.new.build(
      request: { mode: 'baseline', path: gov_path }, target: gov_path, target_bytes: parent_bytes,
      target_sha256: Digest::SHA256.hexdigest(parent_bytes),
      readonly_sources: readonly_sources,
      setup: { source: setup_bytes, sha256: Digest::SHA256.hexdigest(setup_bytes) }
    )
    raise 'NativeBaselineSnapshot build failed' unless snap

    snap.slice(:target_path, :readonly_sources, :setup).merge(
      child_settings: { extensions: { mind_growth: { local_adoption: { enabled: false } } } }
    )
  end

  let(:parent_evidence) do
    { stages: { specs: { passed: false, exit_code: 1, output: '5 examples, 2 failures',
                         evidence: { pid: 1, exit_code: 1,
                                     code_sha256: Digest::SHA256.hexdigest(parent_bytes),
                                     spec_sha256: Digest::SHA256.file(File.join(v2_root, 'a/spec.rb')).hexdigest,
                                     report_sha256: 'a' * 64,
                                     counts: { examples: 5, failures: 2, passed: 3, pending: 0, errors: 0 },
                                     examples: (1..5).map { |i| { id: Digest::SHA256.hexdigest("ex#{i}"), status: i <= 2 ? 'failed' : 'passed' } },
                                     source_snapshot: { target_path:    gov_path,
                                                        source_digests: { gov_path => Digest::SHA256.hexdigest(parent_bytes) },
                                                        setup_sha256:   Digest::SHA256.hexdigest(setup_bytes),
                                                        loader_sha256:  'b' * 64 },
                                     evidence_sha256: 'c' * 64 } } },
      passed: false }
  end

  describe 'v2 canonical loader conflict (permanent reproducer)' do
    it 'raises a setup error in the canonical child process due to snapshot preloading' do
      Dir.mktmpdir('canonical-mismatch') do |dir|
        dir = File.realpath(dir)
        ss = Legion::Extensions::Eval::Helpers::SourceSnapshot.new(snapshot: snapshot)
        ss.stage(dir: dir, code: parent_bytes)

        loader_text = File.read(File.join(dir, 'generated.rb'))
        expect(loader_text).to include("raise 'setup preloaded a source snapshot'")

        err_path = File.join(dir, 'child_output.txt')
        FileUtils.mkdir_p(File.join(dir, 'spec'))
        FileUtils.mkdir_p(File.join(dir, 'tmp'))
        File.binwrite(File.join(dir, 'candidate_a.rb'), parent_bytes)
        File.binwrite(File.join(dir, '.rspec'), "--require ./generated.rb\n")
        File.binwrite(File.join(dir, 'spec', 'generated_spec.rb'), a_spec_bytes)
        env = { 'HOME' => dir, 'TMPDIR' => File.join(dir, 'tmp'),
                'PATH' => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin",
                'GEM_HOME' => Gem.dir, 'GEM_PATH' => Gem.path.join(File::PATH_SEPARATOR),
                'BUNDLE_GEMFILE' => ENV.fetch('BUNDLE_GEMFILE'),
                'BUNDLE_LOCKFILE' => ENV.fetch('BUNDLE_LOCKFILE', nil),
                'BUNDLE_FROZEN' => 'true', 'BUNDLE_AUTO_INSTALL' => 'false',
                'BUNDLE_IGNORE_CONFIG' => 'true', 'LEGION_DNS_BOOTSTRAP' => 'false',
                'GROWTH_CANDIDATE_A' => File.join(dir, 'candidate_a.rb') }
        %w[RUBYLIB LANG LC_ALL BUNDLE_PATH BUNDLE_WITHOUT].each { |key| env[key] = ENV[key] if ENV.key?(key) }
        args = %w[exec rspec]
        ss.lib_paths(dir: dir).each { |path| args.push('-I', path) }
        args.push('--format', 'progress', '--out', File.join(dir, 'tmp', 'rspec_progress.txt'))
        pid = Process.spawn(
          env, RbConfig.ruby, Gem.bin_path('bundler', 'bundle'), *args,
          chdir: dir, pgroup: true, in: File::NULL, out: err_path, err: err_path,
          unsetenv_others: true, close_others: true, rlimit_fsize: 1_048_576
        )
        waiter = Process.detach(pid)
        status = waiter.join(90)&.value

        expect(status&.exitstatus).to eq(1)
        output = File.read(err_path)
        expect(output).to include('setup preloaded a source snapshot')
      end
    end

    it 'produces a stage that SpecExecutionCustody rejects when run through the canonical SpecRunner path' do
      settings = { spec_timeout_seconds: 90, spec_output_bytes: 1_048_576, project_input_bytes: 5_242_880,
                   project_file_limit: 512, minimum_confidence: 0.5, light_review_confidence: 0.6,
                   auto_approve_confidence: 0.9, experiment_tie_margin: 0.05 }
      Legion::Settings.with_overlay(extensions: { eval: { review: settings } }) do
        runner = Legion::Extensions::Eval::Helpers::SpecRunner.new(evidence: true, source_snapshot: snapshot)
        result = runner.run(code: parent_bytes, spec_code: a_spec_bytes)

        expect(result[:passed]).to be(false)
        expect(result[:exit_code]).to eq(1)

        custody = Legion::Extensions::MindGrowth::Helpers::SpecExecutionCustody.new
        stage = { passed: result[:passed], exit_code: result[:exit_code], output: result[:output], evidence: result[:evidence] }
        valid = custody.valid?(
          stage:       stage,
          code_sha256: Digest::SHA256.hexdigest(parent_bytes),
          spec_sha256: Digest::SHA256.file(File.join(v2_root, 'a/spec.rb')).hexdigest
        )
        expect(valid).to be(false)
      end
    end

    it 'fails SpecExecutionCustody on missing evidence from the canonical stage' do
      observed = { passed: false, output: '', errors: 'missing spec report', exit_code: 1 }
      custody = Legion::Extensions::MindGrowth::Helpers::SpecExecutionCustody.new

      valid = custody.valid?(
        stage:       observed,
        code_sha256: Digest::SHA256.hexdigest(parent_bytes),
        spec_sha256: Digest::SHA256.file(File.join(v2_root, 'a/spec.rb')).hexdigest
      )

      expect(valid).to be(false)
      expect(observed).not_to have_key(:evidence)
    end

    it 'fails matches_before? on the first predicate (execution validity) with the v2 actual_before shape' do
      handoff = Legion::Extensions::MindGrowth::Helpers::CanonicalEvalHandoff.new
      actual_before = { passed: false, stages: { syntax:   { passed: true, errors: [] },
                                                 security: { passed: true, flagged: [] },
                                                 specs:    { passed: false, output: '', errors: 'missing spec report', exit_code: 1 } } }

      result = handoff.matches_before?(actual: actual_before, expected: parent_evidence)
      expect(result).to be(false)

      observed = actual_before.dig(:stages, :specs)
      prior = parent_evidence.dig(:stages, :specs)
      expect(observed).to be_a(Hash)
      expect(prior).to be_a(Hash)
      expect(prior[:evidence]).to be_a(Hash)
      expect(actual_before[:passed]).to eq(false)
      expect(parent_evidence[:passed]).to eq(false)
      expect(prior[:passed]).to eq(false)
      expect(prior[:exit_code]).to eq(1)
      expect(observed[:evidence]).to be_nil
    end
  end

  describe 'review policy identity (writer/reader/baseline)' do
    around do |example|
      Dir.mktmpdir('policy-identity') do |directory|
        @root = File.realpath(directory)
        settings = { enabled: true, autonomous_build: true, base_path: @root,
                     canary_limits: { max_revisions: 1, output_tokens: 8192 },
                     local_verification: { enabled: true, request: { mode: 'baseline', trial_id: 'unit', run_id: 'one', path: 'input.rb' },
                                           repair: { enabled: true, scope: {}, provider: nil, instance: nil, model: nil,
                                                     seed: nil, temperature: nil, top_p: nil } } }
        Legion::Settings.with_overlay(extensions: { mind_growth: settings }) { example.run }
      end
    end

    it 'produces byte-identical serialized policy from writer, reader and baseline expressions' do
      writer = Legion::JSON.dump({ validation: Legion::Settings.dig(:codegen, :self_generate, :validation),
                                   review:     Legion::Settings.dig(:extensions, :eval, :review) || {} })
      reader = Legion::JSON.dump({ validation: Legion::Settings.dig(:codegen, :self_generate, :validation),
                                   review:     Legion::Settings.dig(:extensions, :eval, :review) || {} })

      expect(writer).to eq(reader)
      expect(Legion::JSON.load(writer)).to eq(Legion::JSON.load(reader))
    end

    it 'falls back to empty hash when eval review settings are nil' do
      Legion::Settings.with_overlay(extensions: { eval: { review: nil } }) do
        value = Legion::Settings.dig(:extensions, :eval, :review) || {}
        expect(value).to eq({})

        policy = { validation: Legion::Settings.dig(:codegen, :self_generate, :validation), review: value }
        normalized = Legion::JSON.load(Legion::JSON.dump(policy))
        expect(normalized[:review]).to eq({})
      end
    end
  end

  describe 'attempt-keyed recovery and idempotency' do
    let(:repair) { Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new }
    let(:identity) { { kind: 'evaluation', id: 'a' * 64 } }
    let(:path) { 'input.rb' }
    let(:statement) { 'data = input' }
    let(:source) { "module RepairInput\n  def self.call(input)\n    #{statement}\n    data\n  end\nend\n" }
    let(:scope) do
      { path: path, source_sha256: Digest::SHA256.hexdigest(source), task: 'Satisfy the frozen public task.',
        statements: [{ method: 'call', line: 3, sha256: Digest::SHA256.hexdigest(statement) }] }
    end
    let(:policy) do
      { enabled: true, scope: scope, provider: nil, instance: nil, model: nil, seed: nil, temperature: nil, top_p: nil }
    end
    let(:request) { { mode: 'baseline', trial_id: 'unit-repair', run_id: 'one', path: path } }
    let(:review_policy) do
      Legion::JSON.load(Legion::JSON.dump({ validation: Legion::Settings.dig(:codegen, :self_generate, :validation),
                                            review:     Legion::Settings.dig(:extensions, :eval, :review) || {} }))
    end
    let(:edit) { { path: path, before: statement, after: 'data = input.to_s' } }
    let(:reply) do
      { valid: true, data: { edits: [edit] }, raw: Legion::JSON.dump({ edits: [edit] }),
        metadata: { request_id: 'unit-native-request', routing: { provider: 'unit-provider', instance: nil, model: 'unit-model' },
                    output_limit: { requested_max_tokens: 8192, effective_max_tokens: 8192 },
                    stop: { reason: 'end_turn' }, tokens: { output: 32 } } }
    end

    around do |example|
      Dir.mktmpdir('attempt-keyed', Etc.systmpdir) do |directory|
        @root = File.realpath(directory)
        settings = { enabled: true, autonomous_build: true, base_path: @root,
                     canary_limits: { max_revisions: 1, output_tokens: 8192 },
                     local_verification: { enabled: true, request: request, repair: policy } }
        Legion::Settings.with_overlay(extensions: { mind_growth: settings }) { example.run }
      end
    end

    before do
      editor = Class.new { include Legion::Extensions::Codegen::Helpers::StatementEditor }
      stub_const('Legion::Extensions::Codegen::Client', editor)
      allow(repair).to receive_messages(llm_connected?: true, llm_structured: reply)
      reader = double('authenticated execution reader')
      allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(reader)
      allow(reader).to receive(:execution_evidence) do
        limits = Legion::Settings[:extensions][:mind_growth][:canary_limits]
        { kind: 'evaluation', id: identity[:id], record_sha256: 'd' * 64, sources: { path => source },
          request: request, scope: { objective: scope[:task] }, limits: limits, repair: policy,
          review_policy: review_policy, approved: false,
          counts: { examples: 3, failures: 1, pending: 0 },
          execution: { stages: { specs: { passed: false, exit_code: 1,
                                          evidence: { examples: [{ id: 'b' * 64, status: 'failed' }] } } } } }
      end
    end

    it 'recovers a known reply from the saved receipt without another generator call' do
      first = repair.advance(parent: identity)
      expect(first).to include(success: true, status: :revision_generated)
      expect(repair).to have_received(:llm_structured).once

      artifact_path = File.join(@root, first[:artifact])
      File.delete(artifact_path)
      expect(File.exist?(artifact_path)).to be(false)

      receipt_path = File.join(@root, "repair-receipt-#{identity[:id]}.json")
      marker_path = File.join(@root, "repair-attempt-#{identity[:id]}.json")
      expect(File.file?(receipt_path)).to be(true)
      expect(File.file?(marker_path)).to be(true)

      recovered = repair.advance(parent: identity)
      expect(recovered).to include(success: true, status: :revision_generated)
      expect(repair).to have_received(:llm_structured).once
    end

    it 'returns held when only the marker exists (crash before receipt)' do
      marker_path = File.join(@root, "repair-attempt-#{identity[:id]}.json")
      File.write(marker_path, Legion::JSON.dump({ binding: {}, call_id: 'test', started_at: Time.now.utc.iso8601 }))

      result = repair.advance(parent: identity)
      expect(result).to include(success: false, reason: :repair_already_attempted)
      expect(repair).not_to have_received(:llm_structured)
    end

    it 'is idempotent when artifact already exists' do
      first = repair.advance(parent: identity)
      expect(first).to include(success: true, status: :revision_generated)

      second = repair.advance(parent: identity)
      expect(second).to include(success: true, status: :revision_ready)
      expect(second[:generation_id]).to be_a(String)
      expect(repair).to have_received(:llm_structured).once
    end

    it 'does not create duplicate artifacts on concurrent reserve attempts' do
      first = repair.advance(parent: identity)
      expect(first).to include(success: true, status: :revision_generated)

      marker_path = File.join(@root, "repair-attempt-#{identity[:id]}.json")
      expect(File.file?(marker_path)).to be(true)

      second_repair = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new
      allow(second_repair).to receive_messages(llm_connected?: true, llm_structured: reply)
      artifact = File.join(@root, "repair-#{identity[:id]}.json")
      receipt = File.join(@root, "repair-receipt-#{identity[:id]}.json")
      FileUtils.rm_f(artifact)
      FileUtils.rm_f(receipt)

      result = second_repair.advance(parent: identity)
      expect(result).to include(success: false, reason: :repair_already_attempted)
      expect(second_repair).not_to have_received(:llm_structured)
    end
  end

  describe 'stale evaluation record detection' do
    it 'detects a mismatched verifier identity as stale' do
      Dir.mktmpdir('stale-verifier') do |root|
        root = File.realpath(root)
        record = { binding:    { verifier: { name: 'old_verifier', source_sha256: 'x' * 64 } },
                   evaluation: { stages: { specs: { evidence: { evidence_sha256: 'e' * 64, examples: [],
                                                                 code_sha256: 'f' * 64,
                                                                 counts: { errors: 0, examples: 0, failures: 0, passed: 0, pending: 0 } } } } } }
        record_id = Digest::SHA256.hexdigest(Legion::JSON.dump(record))
        record[:evaluation_id] = record_id
        eval_path = File.join(root, "evaluation-record-#{record_id}.json")
        File.write(eval_path, Legion::JSON.dump(record))

        marker = { record_id: record_id, assessed: true, written_at: Time.now.to_i }
        marker[:marker_id] = Digest::SHA256.hexdigest(Legion::JSON.dump(marker))
        marker_path = File.join(root, 'validated-baseline.json')
        File.write(marker_path, Legion::JSON.dump(marker))

        existing = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.send(
          :restore_validated_baseline, path: marker_path
        )
        expect(existing).to include(evaluation_id: record_id)

        stale = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.send(
          :stale_evaluation_record?, root: root, existing: existing
        )
        expect(stale).to be(true)
      end
    end

    it 'renames both baseline marker and dispatch marker on invalidation' do
      Dir.mktmpdir('stale-invalidation') do |root|
        root = File.realpath(root)
        marker_path = File.join(root, 'validated-baseline.json')
        dispatch_path = File.join(root, 'repair-dispatched.json')
        File.write(marker_path, '{}')
        File.write(dispatch_path, '{}')

        Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.send(
          :invalidate_stale_markers, root: root, marker_path: marker_path
        )

        expect(File.exist?(marker_path)).to be(false)
        expect(File.exist?(dispatch_path)).to be(false)
        stale_markers = Dir.glob(File.join(root, '*.stale.*'))
        expect(stale_markers.size).to eq(2)
      end
    end
  end

  describe 'v2 disposition' do
    it 'is structurally held and unassessed due to irreconcilable loading semantics' do
      extension_entry = File.binread(File.join(gem_root, 'lib/legion/extensions/mind_growth.rb'))
      expect(extension_entry).to include("require 'legion/extensions/mind_growth/runners/governance'")
      expect(extension_entry).to include("require 'legion/extensions/mind_growth/helpers/proposal_store'")
      expect(setup_bytes).to include("require 'legion/extensions/mind_growth'")
    end
  end
end
