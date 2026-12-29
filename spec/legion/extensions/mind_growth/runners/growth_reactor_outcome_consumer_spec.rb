# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/growth_reactor'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::GrowthReactor, 'outcome consumer' do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:generation_id) { 'a' * 64 }
  let(:selection) do
    { status: :active, generation_id: generation_id, selection_id: 'b' * 64,
      verification_id: 'c' * 64, reference: { generation_id: generation_id } }
  end
  let(:policy) { { canary: {}, cases: [{}], repair: { scope: {} }, request: {} } }

  around do |example|
    Dir.mktmpdir('reactor-consumer-') do |dir|
      @root = dir
      Legion::Settings.with_overlay(extensions: { mind_growth: { local_verification: { successor: policy } } }) { example.run }
    end
  end

  def reactor
    described_class.new(root: @root)
  end

  def events
    path = File.join(@root, 'growth-reactor-events.jsonl')
    return [] unless File.file?(path)

    File.readlines(path).map { |line| Legion::JSON.load(line) }
  end

  # ── Rejection ──────────────────────────────────────────────────────

  it 'consumes a terminal rejection with admit_other_work and a durable event' do
    result = { success: false, status: :terminal_rejection, reason: :baseline_generation_required }
    action = reactor.consume(result: result, selection: selection)

    expect(action).to include(next_action: :admit_other_work, reason: :baseline_generation_required)
    expect(events.size).to eq(1)
    expect(events.first).to include(classification: 'rejection')
  end

  it 'consumes a stale terminal with consume_continuation when a new selection exists' do
    # Write an old-selection terminal
    old_terminal = { success: false, status: :held, reason: :old, selection_id: 'x' * 64 }
    File.write(File.join(@root, 'successor-terminal.json'), Legion::JSON.dump(old_terminal))

    result = { success: false, status: :terminal_rejection, reason: :baseline_generation_required }
    action = reactor.consume(result: result, selection: selection)

    expect(action).to include(next_action: :consume_continuation, continuation: :new_episode)
  end

  # ── Held ───────────────────────────────────────────────────────────

  it 'consumes a held result with yield_worker and a wake-up event' do
    result = { success: false, status: :held, reason: :successor_not_loaded }
    action = reactor.consume(result: result, selection: selection)

    expect(action).to include(next_action: :yield_worker, reason: :successor_not_loaded, wake_up: :cold_worker_loaded)
    expect(events.size).to eq(1)
  end

  it 'yields a recorded recovery hold without turning it into a rejection or rewriting its evidence' do
    result = helpers::SuccessorRecovery.new(root: @root).advance(loaded: { loaded: false })
    expect(result).to include(status: :held, terminal: true, reason: :invalid_cold_worker)
    original = File.binread(result[:artifact])

    action = reactor.consume(result: result, selection: selection)
    expect(action).to include(next_action: :yield_worker, reason: :invalid_cold_worker)
    expect(events.last[:classification]).to eq('held')
    first = reactor.recorded_disposition
    expect(first).to include(status: :held, reason: 'invalid_cold_worker',
                             reference: a_hash_including(kind: 'successor_recovery'))
    expect(reactor.recorded_disposition).to eq(first)
    expect(File.binread(result[:artifact])).to eq(original)
  end

  # ── Tie / Loss ─────────────────────────────────────────────────────

  it 'consumes a tie with admit_other_work keeping the parent active' do
    result = { success: true, status: 'tie', promotable: false }
    action = reactor.consume(result: result, selection: selection)

    expect(action).to include(next_action: :admit_other_work, parent: :active_selection)
  end

  it 'consumes a loss with admit_other_work' do
    result = { success: true, status: 'loss', promotable: false }
    action = reactor.consume(result: result, selection: selection)

    expect(action).to include(next_action: :admit_other_work)
  end

  # ── Interrupted / incomplete ───────────────────────────────────────

  it 'consumes an interrupted result by resuming the pending recovery slot' do
    # Write a non-terminal recovery state
    File.write(File.join(@root, 'successor-recovery.json'),
               Legion::JSON.dump(status: 'restart_required', terminal: false, reason: 'awaiting_cold_worker'))

    result = { success: true, status: :restart_required }
    action = reactor.consume(result: result, selection: selection)

    expect(action).to include(next_action: :resume, slot: :recovery)
  end

  it 'resumes the pending dispatch role from progress' do
    progress = { g0: { success: true, status: 'revision_ready', reference: {}, store: '/tmp/g0' },
                 g1: { success: true, status: 'revision_generated', reference: {}, store: '/tmp/g1' } }
    File.write(File.join(@root, 'successor-b-progress.json'), Legion::JSON.dump(progress))

    result = { success: true, status: :restart_required }
    action = reactor.consume(result: result, selection: selection)

    expect(action).to include(next_action: :resume, role: :g1, slot: :dispatch)
  end

  # ── No ready work ──────────────────────────────────────────────────

  it 'consumes a recovered terminal with no eligible child as no-ready' do
    File.write(File.join(@root, 'successor-recovery.json'),
               Legion::JSON.dump(status: 'recovered', terminal: true))

    result = { success: true, status: :recovered, terminal: true }
    action = reactor.consume(result: result, selection: selection)

    expect(action).to include(next_action: :prepare_candidate)
    expect(action[:missing]).to include(:progress, :recursion_evidence, :trial_verdict)
  end

  it 'resumes an unfinished confirmation panel instead of admitting another proposal' do
    result = { success: true, status: :recovered, terminal: true,
               retention: { success: true, status: :pending, reason: :confirmation_in_progress } }

    expect(reactor.consume(result: result, selection: selection))
      .to include(next_action: :resume, slot: :confirmation, wake_up: :actor_tick)
    expect(events.last).to include(classification: 'retention')
  end

  it 'does not release a retained parent on a caller-supplied activation alone and yields on decline without evidence' do
    retained = { success: true, status: :recovered, terminal: true,
                 retention: { success: true, decision: 'retained', activation: { generation_id: generation_id } } }
    expect(reactor.consume(result: retained, selection: selection))
      .to include(next_action: :yield_worker, reason: :retained_parent_unavailable, wake_up: :actor_tick)

    # Decline/defer without a real recovery descriptor on disk yields :restored_parent_unavailable
    declined = retained.merge(retention: { success: true, decision: 'declined', reason: 'regression' })
    expect(reactor.consume(result: declined, selection: selection))
      .to include(next_action: :yield_worker, reason: :restored_parent_unavailable, wake_up: :actor_tick)
  end

  it 'carries the restored descriptor through decline when recovery evidence exists' do
    descriptor = { schema_version: 1, kind: 'restored_g1', root: @root, store_root: @root,
                   feature_set: 'mind_growth_context_v1', reference: { generation_id: generation_id },
                   source_set_sha256: 'd' * 64, decision_sha256: 'e' * 64, recovery_sha256: 'f' * 64 }
    allow(helpers::RetainedRepairUse).to receive(:restored_parent_descriptor).with(root: @root).and_return(descriptor)

    declined = { success: true, status: :recovered, terminal: true,
                 retention: { success: true, decision: 'declined', reason: 'regression' } }
    action = reactor.consume(result: declined, selection: selection)
    expect(action).to include(next_action: :admit_other_work, parent: :active_selection,
                              retained_parent: descriptor, reason: 'regression')
    expect(action).not_to have_key(:parent_generation_id)
    expect(events.last).to include(classification: 'retention')
  end

  it 'carries the restored descriptor through defer when recovery evidence exists' do
    descriptor = { schema_version: 1, kind: 'restored_g1', root: @root, store_root: @root,
                   feature_set: 'mind_growth_context_v1', reference: { generation_id: generation_id },
                   source_set_sha256: 'd' * 64, decision_sha256: 'e' * 64, recovery_sha256: 'f' * 64 }
    allow(helpers::RetainedRepairUse).to receive(:restored_parent_descriptor).with(root: @root).and_return(descriptor)

    deferred = { success: true, status: :recovered, terminal: true,
                 retention: { success: true, decision: 'deferred', reason: 'panel_unavailable_at_freeze' } }
    action = reactor.consume(result: deferred, selection: selection)
    expect(action).to include(next_action: :admit_other_work, parent: :active_selection,
                              retained_parent: descriptor, reason: 'panel_unavailable_at_freeze')
  end

  it 'does not treat failed retention authentication as a retained parent or fresh proposal budget' do
    result = { success: true, status: :recovered, terminal: true,
               retention: { success: false, status: :rejected, reason: :recovery_not_verified } }
    expect(reactor.consume(result: result, selection: selection))
      .to include(next_action: :yield_worker, reason: :recovery_not_verified)
  end

  # ── Permanent regression: terminal replay with eligible work ───────

  it 'does not replay a stale terminal when a new eligible selection is active' do
    # Write a selection-scoped terminal for an old selection
    old_terminal = { success: false, status: :held, reason: :old_failure, selection_id: 'e' * 64 }
    File.write(File.join(@root, 'successor-terminal.json'), Legion::JSON.dump(old_terminal))

    allow(helpers::LocalAdoption).to receive(:loaded).and_return(
      loaded: true, pid: Process.pid, generation_id: generation_id
    )

    resolver = instance_double(helpers::SelectedGrowthRequest)
    allow(helpers::SelectedGrowthRequest).to receive(:new).and_return(resolver)
    allow(resolver).to receive(:successor).and_return(success: false, reason: :no_request)

    result = reactor.advance(selection: selection)

    # The advance must NOT return the old terminal; it must proceed to dispatch work
    expect(result[:reason]).not_to eq(:old_failure)
  end

  # ── Recorded disposition: restored parent for decline/defer ────────

  it 'returns a closed disposition with the restored descriptor for a declined decision' do
    descriptor = { schema_version: 1, kind: 'restored_g1', root: @root, store_root: @root,
                   feature_set: 'mind_growth_context_v1', reference: { generation_id: 'x' * 64 },
                   source_set_sha256: 'd' * 64, decision_sha256: 'e' * 64, recovery_sha256: 'f' * 64 }
    allow(helpers::RetainedRepairUse).to receive(:restored_parent_descriptor).with(root: @root).and_return(descriptor)
    decision_id = 'g' * 64
    decision = { decision: 'declined', reason: 'regression', decision_id: decision_id }
    allow(helpers::RetentionDecision).to receive(:read).with(root: @root).and_return(decision)

    disposition = reactor.recorded_disposition
    expect(disposition).to include(status: :closed, reason: 'regression', retained_parent: descriptor,
                                   reference: { kind: 'retention_decision', id: decision_id })
  end

  it 'returns a held disposition when decline decision exists but restored descriptor is unavailable' do
    allow(helpers::RetainedRepairUse).to receive(:restored_parent_descriptor).with(root: @root).and_return(nil)
    decision_id = 'g' * 64
    decision = { decision: 'declined', reason: 'margin_missed', decision_id: decision_id }
    allow(helpers::RetentionDecision).to receive(:read).with(root: @root).and_return(decision)

    disposition = reactor.recorded_disposition
    expect(disposition).to include(status: :held, reason: :restored_parent_unavailable,
                                   reference: { kind: 'retention_decision', id: decision_id })
  end

  it 'returns a held disposition for a tampered decision receipt' do
    File.write(File.join(@root, 'retention-decision.json'), '{"decision":"retained","decision_id":"bad"}')
    disposition = reactor.recorded_disposition
    expect(disposition).to include(status: :held, reason: :restored_parent_unavailable)
    expect(disposition).not_to have_key(:retained_parent)
  end

  it 'does not turn a deferred decision into a permanent closure when restored evidence is missing' do
    decision_id = 'h' * 64
    decision = { decision: 'deferred', reason: 'panel_unavailable_at_freeze', decision_id: decision_id }
    allow(helpers::RetentionDecision).to receive(:read).with(root: @root).and_return(decision)
    allow(helpers::RetainedRepairUse).to receive(:restored_parent_descriptor).with(root: @root).and_return(nil)

    disposition = reactor.recorded_disposition
    expect(disposition).to include(status: :held, reason: :restored_parent_unavailable)
    expect(disposition[:status]).not_to eq(:closed)
  end
end
