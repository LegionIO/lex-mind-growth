# frozen_string_literal: true

require 'etc'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/helpers/recovery_lineage'
require 'legion/extensions/mind_growth/helpers/recovery_evidence_reader'
require 'legion/extensions/mind_growth/helpers/successor_outcome'

RSpec.describe 'retained source lineage across episode workspaces' do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:feedback_path) { helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v1').fetch('feedback')[:path] }
  let(:original_statement) { 'data = context.merge(counterexample: @feedback)' }
  let(:retained_statement) { "data = context.merge(counterexample: @feedback, episode_mark: 'retained')" }
  let(:child_statement) { "data = context.merge(counterexample: @feedback, episode_mark: 'child')" }

  around do |example|
    Dir.mktmpdir('retained-lineage-', Etc.systmpdir) do |directory|
      @store_root = File.realpath(directory)
      @next_root = File.join(@store_root, 'next-episode')
      @other_root = File.join(@store_root, 'other-episode')
      FileUtils.mkdir_p([@next_root, @other_root], mode: 0o700)
      @records = Hash.new { |hash, key| hash[key] = {} }
      example.run
    end
  end

  def growth(root:)
    { enabled: true, autonomous_build: true, base_path: root,
      canary: { objective: 'Preserve the selected feedback behavior.' },
      local_verification: { enrollment: nil },
      local_adoption: { enabled: true, mode: 'verified_scope', worker_id: 'retained-lineage',
                        feature_set: 'mind_growth_context_v1', source_scopes: { context: 'a' * 64, feedback: 'b' * 64 },
                        retained_parent: @descriptor, rollback: { enabled: false, expected_generation_id: nil } } }
  end

  before do
    # Upstream independent approval and retention are fixture boundaries here.
    # The native retained-use integration separately authenticates real retention.
    # Storage, context routing, source composition, cold loading and rollback below
    # are the production consumers; no verification receipts or LOADED are copied.
    authority = instance_double(helpers::CandidateVerification)
    allow(authority).to receive(:verified) do |verification_id:|
      @records[Legion::Settings.dig(:extensions, :mind_growth, :base_path)][verification_id]
    end
    allow(helpers::CandidateVerification).to receive(:new).and_return(authority)
    Legion::Settings.with_overlay(extensions: { mind_growth: growth(root: @store_root) }) do
      initial = helpers::LocalAdoption.new.baseline_snapshot
      @retained_selection, @retained_snapshot = select_control(base: initial, before: original_statement, after: retained_statement)
      @retained = { root: @store_root, store_root: @store_root, snapshot: @retained_snapshot,
                    decision: { retained_context: helpers::RetainedRepairUse.context(root: @store_root) } }
    end
    @descriptor = { schema_version: 1, root: @store_root, store_root: @store_root,
                    feature_set: 'mind_growth_context_v1', reference: @retained_snapshot[:reference],
                    source_set_sha256: @retained_snapshot[:source_set_sha256] }
    allow(helpers::RetainedRepairUse).to receive(:authenticate_parent) do |descriptor:, feature_set:|
      @retained if descriptor == @descriptor && feature_set == 'mind_growth_context_v1'
    end
  end

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  def select_control(base:, before:, after:)
    source = base[:sources].fetch(feedback_path)
    expect(source.scan(before).size).to eq(1)
    candidate = source.sub(before, after)
    id = sha(candidate)
    request = { path: feedback_path, scope_sha256: 'b' * 64 }
    request[:selected_baseline] = base[:reference] if base[:reference]
    binding = { candidate_id: id, request: request,
                source_digests: { feedback_path => sha(source) }, candidate_digests: { feedback_path => sha(candidate) },
                source_snapshot: { target_path: feedback_path, raw_target_sha256: sha(source), raw_target_bytes: source.bytesize,
                                   source_digests: base[:source_digests] } }
    binding[:selected_baseline] = base.except(:sources) if base[:reference]
    root = Legion::Settings.dig(:extensions, :mind_growth, :base_path)
    @records[root][id] = { verification_id: id, approved: true, qualified: true, classification: 'generated',
                           candidate_sources: { feedback_path => candidate }, binding: binding }
    adopter = helpers::LocalAdoption.new
    selected = adopter.select(verification_id: id)
    expect(selected).to include(success: true, status: :selected)
    [selected, adopter.snapshot(reference: selected.fetch(:reference), current: true)]
  end

  def cold_observation(root:)
    program = <<~'RUBY'
      require 'legion/extensions/mind_growth/helpers/local_adoption'
      payload = Legion::JSON.load(STDIN.read)
      helpers = Legion::Extensions::MindGrowth::Helpers
      records = payload[:records].transform_keys(&:to_s).transform_values { |value| value.transform_keys(&:to_s) }
      authority = Object.new
      authority.define_singleton_method(:verified) do |verification_id:|
        records.fetch(Legion::Settings.dig(:extensions, :mind_growth, :base_path), {})[verification_id]
      end
      helpers::CandidateVerification.define_singleton_method(:new) { authority }
      helpers::RetainedRepairUse.define_singleton_method(:authenticate_parent) do |descriptor:, feature_set:|
        payload[:retained] if descriptor == payload[:descriptor] && feature_set == 'mind_growth_context_v1'
      end
      Legion::Settings.with_overlay(extensions: { mind_growth: payload[:growth] }) do
        require 'legion/extensions/mind_growth/helpers/canary'
        instance = helpers::Canary.new
        { parent: {}, feedback: { failed: ['next'] }, scope: {}, limits: { input_bytes: 8192 } }.each do |key, value|
          instance.instance_variable_set(:"@#{key}", value)
        end
        input = Legion::JSON.load(instance.send(:feedback_input, context: { task: 'next' }))
        puts "COLD_EPISODE=#{Legion::JSON.dump({ input: input, loaded: helpers::LocalAdoption.loaded })}"
      end
    RUBY
    payload = { records: @records, retained: @retained, descriptor: @descriptor, growth: growth(root: root) }
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', program, stdin_data: Legion::JSON.dump(payload))
    expect(status.success?).to be(true), "#{stdout}\n#{stderr}"
    line = stdout.lines.find { |entry| entry.start_with?('COLD_EPISODE=') }
    expect(line).not_to be_nil
    Legion::JSON.load(line.delete_prefix('COLD_EPISODE='))
  end

  it 'authenticates the new child in its own workspace and cold-loads its unchanged native lineage' do
    original_manifest = File.binread(@retained_selection[:selected_manifest_path])
    Legion::Settings.with_overlay(extensions: { mind_growth: growth(root: @next_root) }) do
      child, state = select_control(base: @retained_snapshot, before: retained_statement, after: child_statement)
      expect(child[:worker_store_path]).to eq(@store_root)
      expect(child[:parent_generation_id]).to eq(@retained_selection[:generation_id])
      expect(helpers::LocalAdoption.new.parent_snapshot(reference: child[:reference], current: true)).to eq(@retained_snapshot)
      manifest = Legion::JSON.load(File.binread(child[:selected_manifest_path]))
      expect(manifest.dig(:verification_context, :root)).to eq(@next_root)
      expect(@records[@store_root]).not_to have_key(child[:verification_id])
      expect(helpers::LocalAdoption.new.snapshot(reference: child[:reference], current: true)).to eq(state)
      observed = cold_observation(root: @next_root)
      expect(observed[:input]).to include(episode_mark: 'child', counterexample: { failed: ['next'] })
      expect(observed[:loaded][:reference]).to eq(child[:reference])
      expect(observed[:loaded][:pid]).not_to eq(Process.pid)
    end
    expect(File.binread(@retained_selection[:selected_manifest_path])).to eq(original_manifest)
    expect(File).not_to exist(File.join(@next_root, 'local-adoption'))
  end

  it 'keeps another episode from adopting an unconfirmed child through an older retained descriptor' do
    child = Legion::Settings.with_overlay(extensions: { mind_growth: growth(root: @next_root) }) do
      select_control(base: @retained_snapshot, before: retained_statement, after: child_statement).first
    end
    Legion::Settings.with_overlay(extensions: { mind_growth: growth(root: @other_root) }) do
      adopter = helpers::LocalAdoption.new
      expect(adopter.pending_selection).to include(success: false, status: :held, reason: :adoption_rejected)
      expect(adopter.snapshot(reference: child[:reference], current: true)).to be_nil
    end
  end

  it 'rolls back, cold-invokes the retained parent and reselects the exact approved child without copying records' do
    Legion::Settings.with_overlay(extensions: { mind_growth: growth(root: @next_root) }) do
      child, = select_control(base: @retained_snapshot, before: retained_statement, after: child_statement)
      rolled_back = helpers::LocalAdoption.new.rollback(expected_generation_id: child[:generation_id])
      expect(rolled_back).to include(success: true, status: :rolled_back, generation_id: @retained_selection[:generation_id])
      expect(cold_observation(root: @next_root)[:input]).to include(episode_mark: 'retained')
      restored = helpers::LocalAdoption.new.select(verification_id: child[:verification_id])
      expect(restored).to include(success: true, status: :selected, generation_id: child[:generation_id])
      expect(cold_observation(root: @next_root)[:input]).to include(episode_mark: 'child')
      expect(@records[@store_root]).not_to have_key(child[:verification_id])
    end
  end

  it 'keeps child activation, recovery authentication and rollback in the original append-only ledger' do
    ledger_path = File.join(@store_root, 'lineage.jsonl')
    ledger = Legion::Extensions::MindGrowth::Lineage::Ledger.new(path: ledger_path)
    ledger.append_record(
      generation_id: @retained_selection[:generation_id], parent_generation_id: nil,
      base_snapshot_digest: @retained_snapshot[:source_set_sha256], selection_ref: @retained_selection[:selected_manifest_path],
      approval_ref: @retained_selection[:verification_id], restart_proof_ref: 'upstream-control',
      rollback_target: 'original-source', actor: 'upstream-fixture'
    )
    original = File.binread(ledger_path)

    Legion::Settings.with_overlay(extensions: { mind_growth: growth(root: @next_root) }) do
      child, = select_control(base: @retained_snapshot, before: retained_statement, after: child_statement)
      observed = cold_observation(root: @next_root)
      invocation = File.join(@next_root, 'invocation.json')
      File.write(invocation, Legion::JSON.dump(observed[:input]))
      outcome = helpers::SuccessorOutcome.new(root: @next_root)
      # Independent activation custody is an upstream fixture in this ledger
      # control, not an earned comparison. The cold source and ledger are real.
      allow(outcome).to receive(:activation_evidence_status).and_return(true)
      activation = outcome.record_activation(loaded: observed[:loaded], invocation: invocation)
      expect(activation).to include(success: true, status: :activated, artifact: ledger_path, generation_id: child[:generation_id])
      record = { activation: activation, successor: { reference: child[:reference] } }
      expect(helpers::RecoveryEvidenceReader.send(:validate_activation_lineage, root: @next_root, record: record)).to be(true)

      rolled_back = helpers::LocalAdoption.new.rollback(expected_generation_id: child[:generation_id])
      event = helpers::RecoveryLineage.rollback_event(
        root: @next_root, rolled_back_from: child[:generation_id], restored_generation_id: rolled_back[:generation_id],
        selection_ref: rolled_back[:reference], approval_ref: child[:verification_id], restart_proof_ref: invocation
      )
      expect(event).to include(success: true, status: :recorded, path: ledger_path)
      reselected = helpers::LocalAdoption.new.select(verification_id: child[:verification_id])
      reselect = helpers::RecoveryLineage.reselection_event(
        root: @next_root, reselected_generation_id: reselected[:generation_id],
        selection_ref: reselected[:reference], approval_ref: reselected[:verification_id]
      )
      expect(reselect).to include(success: true, status: :recorded, path: ledger_path)
    end
    rows = ledger.read
    expect(rows.map { |row| row[:event] }).to eq([nil, nil, 'rollback', 'reselection'])
    expect(rows[1][:parent_generation_id]).to eq(@retained_selection[:generation_id])
    expect(rows.last[:rollback_target]).to eq(rows[1][:generation_id])
    expect(ledger.validate!).to eq(:ok)
    expect(File.binread(ledger_path)).to start_with(original)
    expect(File).not_to exist(File.join(@next_root, 'lineage.jsonl'))
  end

  it 'refuses a substituted parent or a different workspace instead of starting a replacement ledger' do
    Legion::Settings.with_overlay(extensions: { mind_growth: growth(root: @next_root) }) do
      expect { helpers::RecoveryLineage.ledger_path(root: @other_root) }.to raise_error(IOError, /workspace/)
    end
    substituted = growth(root: @next_root)
    substituted[:local_adoption][:retained_parent] = @descriptor.merge(store_root: @other_root)
    Legion::Settings.with_overlay(extensions: { mind_growth: substituted }) do
      result = helpers::RecoveryLineage.reselection_event(
        root: @next_root, reselected_generation_id: @retained_selection[:generation_id],
        selection_ref: @retained_selection[:reference], approval_ref: @retained_selection[:verification_id]
      )
      expect(result).to include(success: false, reason: :recovery_lineage_unavailable)
    end
    expect(Dir.glob(File.join(@store_root, '**', 'lineage.jsonl'))).to be_empty
  end

  it 'authenticates a third episode through compose, select and archive with the full ancestor chain' do
    next_context = nil
    child = nil
    child_snapshot = nil
    Legion::Settings.with_overlay(extensions: { mind_growth: growth(root: @next_root) }) do
      next_context = helpers::RetainedRepairUse.context(root: @next_root)
      child, child_snapshot = select_control(base: @retained_snapshot, before: retained_statement, after: child_statement)
    end

    next_descriptor = { schema_version: 1, root: @next_root, store_root: @store_root,
                        feature_set: 'mind_growth_context_v1', reference: child_snapshot[:reference],
                        source_set_sha256: child_snapshot[:source_set_sha256] }
    next_retained = { root: @next_root, store_root: @store_root, snapshot: child_snapshot,
                      decision: { retained_context: next_context } }
    allow(helpers::RetainedRepairUse).to receive(:authenticate_parent) do |descriptor:, feature_set:|
      if descriptor == @descriptor && feature_set == 'mind_growth_context_v1'
        @retained
      elsif descriptor == next_descriptor && feature_set == 'mind_growth_context_v1'
        next_retained
      end
    end

    third_root = File.join(@store_root, 'third-episode')
    FileUtils.mkdir_p(third_root, mode: 0o700)
    third_statement = "data = context.merge(counterexample: @feedback, episode_mark: 'third')"
    third_growth = growth(root: third_root).dup
    third_growth[:local_adoption] = third_growth[:local_adoption].merge(retained_parent: next_descriptor)

    Legion::Settings.with_overlay(extensions: { mind_growth: third_growth }) do
      g3, g3_snapshot = select_control(base: child_snapshot, before: child_statement, after: third_statement)

      # G3 authenticates through the full chain: G3(third) → G2(next) → G1(store)
      expect(g3[:parent_generation_id]).to eq(child[:generation_id])
      expect(g3[:success]).to be(true)
      expect(g3[:status]).to eq(:selected)

      # Selected manifest path is in the shared store under the right worker
      expect(g3[:selected_manifest_path]).to start_with(File.join(@store_root, 'local-adoption', 'retained-lineage'))
      expect(File.file?(g3[:selected_manifest_path])).to be(true)

      # Current snapshot is readable
      expect(helpers::LocalAdoption.new.snapshot(reference: g3[:reference], current: true)).to eq(g3_snapshot)

      # Historical: G2's parent archive resolves to the original G1 snapshot
      expect(helpers::LocalAdoption.new.parent_snapshot(reference: child[:reference], current: false)).to eq(@retained_snapshot)

      # Manifest persists ancestor provenance for future episodes
      manifest = Legion::JSON.load(File.binread(g3[:selected_manifest_path]))
      expect(manifest[:parent_episode_context]).to be_a(Hash)
      expect(manifest[:parent_episode_context][:root]).to eq(@next_root)
      expect(manifest[:verification_context][:root]).to eq(third_root)
    end
  end

  it 'rejects a substituted ancestor context that does not match the descriptor chain' do
    next_context = nil
    child_snapshot = nil
    Legion::Settings.with_overlay(extensions: { mind_growth: growth(root: @next_root) }) do
      next_context = helpers::RetainedRepairUse.context(root: @next_root)
      _, child_snapshot = select_control(base: @retained_snapshot, before: retained_statement, after: child_statement)
    end

    next_descriptor = { schema_version: 1, root: @next_root, store_root: @store_root,
                        feature_set: 'mind_growth_context_v1', reference: child_snapshot[:reference],
                        source_set_sha256: child_snapshot[:source_set_sha256] }
    third_root = File.join(@store_root, 'third-episode')
    FileUtils.mkdir_p(third_root, mode: 0o700)
    third_growth = growth(root: third_root).dup
    third_growth[:local_adoption] = third_growth[:local_adoption].merge(retained_parent: next_descriptor)

    # From the third workspace the descriptor chain expects @store_root as ancestor
    Legion::Settings.with_overlay(extensions: { mind_growth: third_growth }) do
      authority = helpers::SourceSetAuthority.new(parent_context: next_context)

      # Substituted ancestor: @other_root does not match the expected @store_root descriptor
      substituted = { root:   @other_root,
                      growth: { base_path:      @other_root,
                                local_adoption: { worker_id:   'retained-lineage',
                                                  feature_set: 'mind_growth_context_v1' } } }
      expect { authority.register_ancestor(context: substituted) }
        .to raise_error(SecurityError, /does not match the authenticated descriptor/)

      # Same context cannot be registered for a specific verification either
      expect { authority.register(verification_id: 'a' * 64, context: substituted) }
        .to raise_error(SecurityError, /outside the approved ancestry/)
    end
  end
end
