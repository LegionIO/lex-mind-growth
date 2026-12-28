# frozen_string_literal: true

require 'digest/sha2'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/transfer_worker'
require 'legion/extensions/mind_growth/helpers/sibling_transfer_entry'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

RSpec.describe 'sibling transfer worker regression' do
  before do
    stub_const('SiblingTransferEntry', Legion::Extensions::MindGrowth::Helpers::SiblingTransferEntry)
    stub_const('TransferWorker', Legion::Extensions::MindGrowth::Helpers::TransferWorker)
  end

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  let(:codegen_root) do
    project = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::PROJECT_ROOT
    companions = File.join(project, '.ci-dependencies')
    if File.directory?(companions) && File.exist?(File.join(companions, 'lex-codegen', 'lex-codegen.gemspec'))
      File.realpath(File.join(companions, 'lex-codegen'))
    else
      File.realpath(File.expand_path('../../extensions-code/lex-codegen', project))
    end
  end

  let(:a_source) { File.binread(File.join(codegen_root, SiblingTransferEntry::A_PATH)) }
  let(:features) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: 'codegen_sibling_v1') }
  let(:baseline_b_source) { File.binread(File.join(codegen_root, SiblingTransferEntry::B_PATH)) }

  # Changed B: remove attr_reader/attr_accessor scanning from defined_method_names.
  # The public API is unchanged; only the reader-call diagnostic differs.
  let(:changed_b_source) do
    lines = baseline_b_source.lines
    start_idx = lines.index { |l| l.include?('def defined_method_names') }
    raise 'cannot locate defined_method_names in baseline B' unless start_idx

    indent = lines[start_idx][/^ */].length
    end_idx = ((start_idx + 1)...lines.length).find { |i| lines[i].strip == 'end' && lines[i][/^ */].length == indent }
    raise 'cannot locate end of defined_method_names' unless end_idx

    replacement = [
      "#{' ' * indent}def defined_method_names(source:)\n",
      "#{' ' * (indent + 2)}source.to_s.scan(/^ *def (?:self\\.)?([a-z_]\\w*[?!]?)/).flatten.uniq\n",
      "#{' ' * indent}end\n"
    ]
    (lines[0...start_idx] + replacement + lines[(end_idx + 1)..]).join
  end

  # Sibling source: class Pool with both def methods and an attr_accessor.
  # The accessor declaration is visible to baseline B but NOT to changed B.
  let(:sibling_source) do
    <<~RUBY
      class Pool
        attr_accessor :status

        def self.connect(host)
          host
        end

        def self.disconnect
          true
        end
      end
    RUBY
  end

  # Client code: calls Pool.connect, Pool.status, Pool.reset, Pool.missing_api.
  # - connect: defined via def → always found
  # - status:  defined via attr_accessor → found in baseline, missing in changed B
  # - reset:   never defined → always missing
  # - missing_api: never defined → always missing
  let(:client_source) do
    <<~RUBY
      class ApiClient
        def self.call
          Pool.connect('localhost')
          Pool.status
          Pool.reset
          Pool.missing_api
        end
      end
    RUBY
  end

  let(:siblings) { [{ path: 'pool.rb', source: sibling_source }] }

  let(:task) do
    { source: client_source, path: 'api_client.rb', method: 'call',
      objective: 'Fix the missing API calls.',
      id: 'a' * 64, raw_source_sha256: sha(client_source),
      counts: { examples: 4, failures: 2 },
      failed_checks: ['pool.reset', 'pool.missing_api'],
      retained_checks: ['pool.connect', 'pool.status'],
      public_siblings: siblings }
  end

  def build_worker
    context = features.fetch('context')
    feedback = features.fetch('feedback')
    TransferWorker.new(
      practice: { source: a_source, sha256: sha(a_source),
                  a_path: context[:path], a_owner: context[:owner], a_method: context[:method],
                  b_path: feedback[:path], b_owner: feedback[:owner], b_method: feedback[:method] },
      task: task, input_bytes: 131_072
    )
  end

  def invoke_and_check(b_source:)
    worker = build_worker
    child_result = nil
    child_errors = +''
    isolation = Legion::Extensions::Exec::Helpers::IsolatedRuby.new
    allow(Legion::Extensions::Exec::Helpers::IsolatedRuby).to receive(:new).and_return(isolation)
    allow(isolation).to receive(:drain).and_wrap_original do |method, **args|
      allow(args[:stderr]).to receive(:read_nonblock).and_wrap_original do |read, *values, **options|
        data = read.call(*values, **options)
        child_errors << data if data.is_a?(String) && child_errors.bytesize < 16_384
        data
      end
      method.call(**args)
    end
    allow(worker).to receive(:launch).and_wrap_original do |method, **args|
      child_result = method.call(**args)
    end
    result = worker.invoke(source: b_source, implementation_sha256: sha(b_source))
    { result: result, worker: worker, child_result: child_result, child_errors: child_errors }
  end

  describe 'baseline, changed and restored B with stable A and task' do
    before do
      skip 'sandbox unavailable' unless Legion::Extensions::Exec::Helpers::IsolatedRuby.sandbox_available?
    end

    it 'produces changing reader diagnostic while unrelated missing API persists' do
      # --- Baseline B ---
      baseline = invoke_and_check(b_source: baseline_b_source)
      expect(baseline[:result]).to be_a(Hash),
                                   "baseline invoke failed: #{baseline[:child_result].inspect}\n#{baseline[:child_errors]}"
      baseline_input = Legion::JSON.load(baseline[:result][:input])
      baseline_missing = baseline_input.dig(:evidence, :missing_methods).sort
      # attr_accessor :status is recognized by baseline B → status is NOT missing
      expect(baseline_missing).to include('missing_api', 'reset')
      expect(baseline_missing).not_to include('status')

      # --- Changed B (accessor scanning removed) ---
      changed = invoke_and_check(b_source: changed_b_source)
      expect(changed[:result]).to be_a(Hash),
                                  "changed invoke failed: #{changed[:child_result].inspect}\n#{changed[:child_errors]}"
      changed_input = Legion::JSON.load(changed[:result][:input])
      changed_missing = changed_input.dig(:evidence, :missing_methods).sort
      # Without attr_reader scanning, status IS now missing
      expect(changed_missing).to include('missing_api', 'reset', 'status')

      # --- Restored B (identical to baseline) ---
      restored = invoke_and_check(b_source: baseline_b_source)
      expect(restored[:result]).to be_a(Hash),
                                   "restored invoke failed: #{restored[:child_result].inspect}\n#{restored[:child_errors]}"
      restored_input = Legion::JSON.load(restored[:result][:input])
      restored_missing = restored_input.dig(:evidence, :missing_methods).sort
      expect(restored_missing).to eq(baseline_missing)

      # Unrelated missing API persists across all three
      %w[missing_api reset].each do |name|
        expect(baseline_missing).to include(name)
        expect(changed_missing).to include(name)
        expect(restored_missing).to include(name)
      end

      # Sibling API contract is consistent (A unchanged)
      baseline_api = baseline_input.dig(:evidence, :sibling_api)
      expect(changed_input.dig(:evidence, :sibling_api)).to eq(baseline_api)
      expect(restored_input.dig(:evidence, :sibling_api)).to eq(baseline_api)

      # Process binding: child PID differs from host
      [baseline, changed, restored].each do |run|
        expect(run[:result].dig(:mechanism, :pid)).to be_a(Integer)
        expect(run[:result].dig(:mechanism, :pid)).not_to eq(Process.pid)
      end

      # Mechanism validation for each run
      [
        [baseline, baseline_b_source, baseline[:worker]],
        [changed, changed_b_source, changed[:worker]],
        [restored, baseline_b_source, restored[:worker]]
      ].each do |run, b_src, worker|
        m = run[:result][:mechanism]
        expect(worker.valid?(mechanism: m, input_sha256: sha(run[:result][:input]),
                             implementation_sha256: sha(b_src))).to be(true)
        # Source snapshot recorded
        expect(m[:source_snapshot]).to be_a(Hash)
        expect(m[:source_snapshot][:source_digests]).to include(SiblingTransferEntry::B_PATH => sha(b_src))
      end

      # Request binding: input contains grade data
      [baseline_input, changed_input, restored_input].each do |parsed|
        expect(parsed[:objective]).to eq('Fix the missing API calls.')
        expect(parsed[:code]).to eq(client_source)
        expect(parsed.dig(:evidence, :retained_checks)).to eq(%w[pool.connect pool.status])
        expect(parsed.dig(:counterexample, :failed_checks)).to eq(%w[pool.reset pool.missing_api])
      end
    end
  end

  describe 'rejection cases' do
    before do
      skip 'sandbox unavailable' unless Legion::Extensions::Exec::Helpers::IsolatedRuby.sandbox_available?
    end

    it 'rejects a mismatched A source digest' do
      worker = TransferWorker.new(
        practice: { source: a_source, sha256: '0' * 64,
                    a_path: SiblingTransferEntry::A_PATH, a_owner: SiblingTransferEntry::A_OWNER,
                    a_method: SiblingTransferEntry::A_METHOD,
                    b_path: SiblingTransferEntry::B_PATH, b_owner: SiblingTransferEntry::B_OWNER,
                    b_method: SiblingTransferEntry::B_METHOD },
        task: task, input_bytes: 131_072
      )
      result = worker.invoke(source: baseline_b_source, implementation_sha256: sha(baseline_b_source))
      expect(result).to be_nil
    end

    it 'rejects empty public_siblings' do
      empty_task = task.merge(public_siblings: [])
      worker = TransferWorker.new(
        practice: { source: a_source, sha256: sha(a_source),
                    a_path: SiblingTransferEntry::A_PATH, a_owner: SiblingTransferEntry::A_OWNER,
                    a_method: SiblingTransferEntry::A_METHOD,
                    b_path: SiblingTransferEntry::B_PATH, b_owner: SiblingTransferEntry::B_OWNER,
                    b_method: SiblingTransferEntry::B_METHOD },
        task: empty_task, input_bytes: 131_072
      )
      result = worker.invoke(source: baseline_b_source, implementation_sha256: sha(baseline_b_source))
      expect(result).to be_nil
    end

    it 'rejects an altered mechanism after invoke' do
      run = invoke_and_check(b_source: baseline_b_source)
      expect(run[:result]).to be_a(Hash)

      altered = Marshal.load(Marshal.dump(run[:result][:mechanism]))
      altered[:code_sha256] = '0' * 64
      expect(run[:worker].valid?(mechanism:             altered,
                                 input_sha256:          sha(run[:result][:input]),
                                 implementation_sha256: sha(baseline_b_source))).to be(false)
    end

    it 'rejects a discarded sibling digest' do
      run = invoke_and_check(b_source: baseline_b_source)
      expect(run[:result]).to be_a(Hash)

      altered = Marshal.load(Marshal.dump(run[:result][:mechanism]))
      altered[:sibling_digests] = [{ path: 'wrong.rb', sha256: '0' * 64 }]
      expect(run[:worker].valid?(mechanism:             altered,
                                 input_sha256:          sha(run[:result][:input]),
                                 implementation_sha256: sha(baseline_b_source))).to be(false)
    end

    it 'rejects a substituted implementation sha256' do
      run = invoke_and_check(b_source: baseline_b_source)
      expect(run[:result]).to be_a(Hash)

      m = run[:result][:mechanism]
      expect(run[:worker].valid?(mechanism:             m,
                                 input_sha256:          sha(run[:result][:input]),
                                 implementation_sha256: 'f' * 64)).to be(false)
    end
  end

  describe 'task validation' do
    it 'accepts a valid sibling task' do
      expect(SiblingTransferEntry.valid_task?(task: task)).to be(true)
    end

    it 'rejects nil siblings' do
      expect(SiblingTransferEntry.valid_task?(task: task.merge(public_siblings: nil))).to be(false)
    end

    it 'rejects siblings exceeding the limit' do
      oversized = (1..17).map { |i| { path: "f#{i}.rb", source: "# #{i}" } }
      expect(SiblingTransferEntry.valid_task?(task: task.merge(public_siblings: oversized))).to be(false)
    end

    it 'rejects a sibling with empty source' do
      bad = [{ path: 'pool.rb', source: '' }]
      expect(SiblingTransferEntry.valid_task?(task: task.merge(public_siblings: bad))).to be(false)
    end
  end
end
