# frozen_string_literal: true

require 'digest/sha2'
require 'etc'
require 'fileutils'
require 'securerandom'
require 'tmpdir'
require 'time'
require 'spec_helper'
require 'legion/extensions/mind_growth/helpers/successor_confirmation'
require 'legion/extensions/mind_growth/helpers/retention_decision'
require_relative '../../../../support/retained_use/confirmation_fixture'

# Permanent behavioral regressions for recorded refusal reading,
# cost envelope authentication and the read-only disposition contract.
# Never generates a proposal, never modifies original comparison artifacts.
RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation, 'recorded refusal and cost authentication' do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:codec) { Legion::Extensions::Eval::Helpers::ComparisonCodec }
  let(:store_class) { Legion::Extensions::Eval::Helpers::ComparisonStore }
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:rule) do
    { schema_version:         1,
      native_path:            { sealed_case_ids: %w[c07 c19 c31], min_case_lead: 1,
                     prior_positives_preserved: true, cold_invocation_on_win: true, recovery_drill_on_win: true },
      winner_confirmation:    { planned: true, additional_case_ids: (1..20).map { |i| "p#{i.to_s.rjust(2, '0')}" },
                             min_case_lead_per_control: 2, protected_losses_allowed: 0, blind_assignment: true },
      assistance_cost_bounds: { max_output_tokens: 65_536, max_revisions: 1 },
      decisions:              { decline_reasons: %w[margin_missed], defer_reasons: %w[panel_unavailable_at_freeze] } }
  end
  let(:subject_sha) { 'c' * 64 }
  let(:winner_reference) do
    { kind: 'repair_generation', arm_id: 'arm-subject', parent: parent,
      generation_id: '1' * 64, admission_sha256: '2' * 64, artifact_sha256: '3' * 64 }
  end
  let(:winner) do
    { success: true, status: :win, promotable: true,
      plan_id: '4' * 64, scorecard_id: '5' * 64, decision_id: '6' * 64,
      reference: winner_reference, candidate_sha256: subject_sha }
  end

  def sha(text) = Digest::SHA256.hexdigest(text)

  around do |example|
    Dir.mktmpdir('confirmation-refusal-', Etc.systmpdir) do |dir|
      @root = File.realpath(dir)
      enroll = enrollment
      Legion::Settings.with_overlay(
        extensions: { mind_growth: { base_path:          @root,
                                     canary_limits:      { max_revisions: 1, output_tokens: 65_536, output_bytes: 262_144, input_bytes: 131_072 },
                                     local_verification: { enrollment: enroll } } }
      ) { example.run }
    end
  end

  let(:enrollment) { { trial_id: 'refusal-regression' } }

  before do
    allow_any_instance_of(helpers::SuccessorOutcome).to receive(:winner).with(parent: parent).and_return(winner)
    workspace = instance_double(helpers::BuildWorkspace, resolve: { success: true, path: @root })
    allow(helpers::BuildWorkspace).to receive(:new).and_return(workspace)
  end

  def build_fixture_panel!
    g1_ref = { reference: winner_reference, candidate_sha256: subject_sha }
    g0_ref = { reference: { kind: 'repair_generation', arm_id: 'arm-g0' }, candidate_sha256: 'd' * 64 }
    evidence = { plan_id: sha('orig-plan'), base: { parent: parent, source_sha256: sha('original-source') },
                 second_proposals: { g0: g0_ref, g1: g1_ref },
                 comparison_arm_roles: { 'arm-subject' => 'subject', 'arm-g0' => 'g0', 'arm-unchanged' => 'unchanged' } }
    File.open(File.join(@root, 'recursion-evidence.json'), 'wx', 0o600) { |f| f.write(Legion::JSON.dump(evidence)) }

    Legion::Extensions::MindGrowth::SpecSupport::RetainedConfirmationFixture.build(
      root: @root, enrollment: enrollment, winner: winner.merge(parent: parent), rule: rule
    )
  end

  describe 'authenticated cost validation' do
    before { build_fixture_panel! }

    it 'reads scored panel with authenticated invocation envelopes joining request_id, call_id and observed_at' do
      result = described_class.new(root: @root).read(parent: parent, enrollment: enrollment)
      expect(result).to include(success: true, status: :scored)
      expect(result[:costs][:provider_calls]).to eq(60)
      expect(result[:costs][:output_tokens]).to eq(60)
      expect(result[:costs][:max_revisions]).to eq(1)

      # Verify the frozen plan definition matches what confirmation_plan produces
      conf = described_class.new(root: @root)
      context = conf.send(:authenticate_read_context, parent: parent, enrollment: enrollment)
      expected_plan = conf.send(:confirmation_plan, trial: context[:trial], parent: parent)
      public_store = store_class.read_only(root: File.join(@root, 'confirmation'), bytes: 4_194_304)
      actual_plan = public_store.read(name: 'plan.json')[:payload]
      expect(actual_plan[:definition]).to eq(expected_plan)
      expect(actual_plan[:input_digest]).to eq(codec.digest(value: expected_plan))
    end

    it 'rejects duplicate request IDs across slots' do
      private_store = store_class.read_only(root: File.join(@root, 'confirmation-private'), bytes: 4_194_304)
      trial = private_store.read(name: 'trial.json')[:payload]
      first_slot = trial[:order].first
      second_slot = trial[:order][1]
      first_key = codec.digest(value: first_slot)
      second_key = codec.digest(value: second_slot)
      first_record = private_store.read(name: "conf-slot-#{first_key}.json")[:payload]
      first_request_id = first_record[:transfer_proof][:request_id]

      dup_store = store_class.new(root: File.join(@root, 'confirmation-private'), bytes: 4_194_304)
      second_record = dup_store.read(name: "conf-slot-#{second_key}.json")[:payload]
      second_record[:transfer_proof] = second_record[:transfer_proof].merge(request_id: first_request_id)
      second_record[:request_id] = first_request_id
      path = File.join(@root, 'confirmation-private', "conf-slot-#{second_key}.json")
      File.chmod(0o600, path)
      File.delete(path)
      dup_store.write(name: "conf-slot-#{second_key}.json", payload: second_record)

      result = described_class.new(root: @root).read(parent: parent, enrollment: enrollment)
      expect(result[:status].to_s).not_to eq('scored')
    end

    it 'rejects mismatched invocation request_id vs proof' do
      private_store = store_class.read_only(root: File.join(@root, 'confirmation-private'), bytes: 4_194_304)
      trial = private_store.read(name: 'trial.json')[:payload]
      first_slot = trial[:order].first
      first_key = codec.digest(value: first_slot)

      dup_store = store_class.new(root: File.join(@root, 'confirmation-private'), bytes: 4_194_304)
      first_record = dup_store.read(name: "conf-slot-#{first_key}.json")[:payload]
      first_record[:transfer_proof] = first_record[:transfer_proof].merge(request_id: 'tampered-request-id')
      path = File.join(@root, 'confirmation-private', "conf-slot-#{first_key}.json")
      File.chmod(0o600, path)
      File.delete(path)
      dup_store.write(name: "conf-slot-#{first_key}.json", payload: first_record)

      result = described_class.new(root: @root).read(parent: parent, enrollment: enrollment)
      expect(result[:status].to_s).not_to eq('scored')
    end

    it 'preserves original 3-case artifacts after read' do
      orig_evidence = File.binread(File.join(@root, 'recursion-evidence.json'))
      orig_private_files = Dir.glob(File.join(@root, 'comparison-private', '*.json')).to_h { |p| [p, File.binread(p)] }

      described_class.new(root: @root).read(parent: parent, enrollment: enrollment)

      expect(File.binread(File.join(@root, 'recursion-evidence.json'))).to eq(orig_evidence)
      orig_private_files.each { |p, bytes| expect(File.binread(p)).to eq(bytes) }
    end
  end

  describe 'recorded refusal' do
    before { build_fixture_panel! }

    it 'returns :confirmation_incomplete when result.json is absent and slots are still pending' do
      result_path = File.join(@root, 'confirmation-private', 'result.json')
      File.chmod(0o600, result_path)
      File.delete(result_path)

      Dir.glob(File.join(@root, 'confirmation-private', 'conf-slot-*.json')).each do |path|
        File.chmod(0o600, path)
        File.delete(path)
      end

      result = described_class.new(root: @root).read(parent: parent, enrollment: enrollment)
      expect(result).to include(success: false, status: :unassessed, reason: :confirmation_incomplete)
      expect(result[:terminal]).to be_nil
    end

    it 'returns :confirmation_incomplete (not terminal) when all existing slots are assessed but result.json missing' do
      result_path = File.join(@root, 'confirmation-private', 'result.json')
      File.chmod(0o600, result_path)
      File.delete(result_path)

      result = described_class.new(root: @root).read(parent: parent, enrollment: enrollment)
      expect(result).to include(success: false, status: :unassessed, reason: :confirmation_incomplete)
      expect(result[:terminal]).to be_nil
    end

    def record_failed_slot
      private_store_path = File.join(@root, 'confirmation-private')
      priv = store_class.read_only(root: private_store_path, bytes: 4_194_304)
      raw_trial = priv.read(name: 'trial.json')[:payload]
      trial = described_class.new(root: @root).send(:normalize_trial, trial: raw_trial)
      public_store = store_class.read_only(root: File.join(@root, 'confirmation'), bytes: 4_194_304)
      plan = public_store.read(name: 'plan.json')

      # Pick the second slot: first is assessed, second becomes rejected
      target_slot = trial[:order][1]
      key = codec.digest(value: target_slot)
      slot_key = key

      File.delete(File.join(private_store_path, 'result.json'))
      trial[:order][2..].each do |slot|
        File.delete(File.join(private_store_path, "conf-slot-#{codec.digest(value: slot)}.json"))
      end

      # Rewrite second slot as an unassessed transfer rejection
      rw_store = store_class.new(root: private_store_path, bytes: 4_194_304)
      path = File.join(private_store_path, "conf-slot-#{key}.json")
      FileUtils.rm_f(path)
      rw_store.write(name: "conf-slot-#{key}.json", payload: target_slot.merge(
        status: 'unassessed', reason: :transfer_repair_call_failed
      ))

      write_failed_attempt(trial: trial, target_slot: target_slot, slot_key: slot_key, plan: plan)
    end

    def write_failed_attempt(trial:, target_slot:, slot_key:, plan:)
      row = trial[:cases].find { |r| r[:case_id] == target_slot[:case_id] }
      control = row.except(:baseline, :prior_positive_check_ids, :raw_source_sha256, :reset_sha256, :common_pins)
      request = target_slot.merge(
        plan_id: plan[:id], parent: row[:baseline][:parent], baseline: row[:baseline],
        implementation: trial[:alias_record][:implementation_references].fetch(target_slot[:arm_id]),
        control: control, store: File.join(@root, 'confirmation-arms', target_slot[:arm_id])
      )
      arm_root = File.join(@root, 'confirmation-arms', target_slot[:arm_id])
      arm_store = store_class.new(root: arm_root, bytes: 4_194_304)
      admission = { request: request, input_sha256: sha('test-input'), mechanism: {},
                    call_id: "refusal-call-#{slot_key}", started_at: Time.now.utc.iso8601(6) }
      arm_store.write(name: "transfer-attempt-#{slot_key}.json", payload: admission)
      arm_store.write(name: "transfer-#{slot_key}.json", payload: {
                        status: 'rejected', kind: 'native_growth_transfer_repair',
                        reason: 'transfer_repair_call_failed', request: request, error: 'simulated'
                      })
    end

    it 'returns a terminal hold for a recorded transfer failure' do
      record_failed_slot
      result = described_class.new(root: @root).read(parent: parent, enrollment: enrollment)
      expect(result).to include(success: false, status: :unassessed, terminal: true)
      expect(result[:reason].to_s).to eq('transfer_repair_call_failed')
      expect(result[:reference]).to include(kind: 'confirmation_refusal')
      expect(result[:reference][:id]).to match(/\A[0-9a-f]{64}\z/)

      # Fresh reader yields the same terminal result
      fresh_result = described_class.new(root: @root).read(parent: parent, enrollment: enrollment)
      expect(fresh_result).to eq(result)
    end

    it 'exposes terminal refusal through RetentionDecision.confirmation_disposition' do
      record_failed_slot
      # Stub recovery evidence for confirmation_disposition
      recovery_state = { status: 'recovered', terminal: true, reason: 'original_behavior_restored',
                         parent: parent,
                         original: { pid: 10, behavior: { input_sha256: sha('orig') } },
                         activation: { pid: 20, behavior: { input_sha256: sha('act') }, invocation: 'act.json', record_hash: 'rh' },
                         restart: { pid: 30, behavior: { input_sha256: sha('act') }, invocation: 'rst.json' },
                         restoration: { pid: 40, behavior: { input_sha256: sha('orig') }, invocation: 'res.json' },
                         successor: { reference: { generation_id: '1' * 64 }, verification_id: '2' * 64, source_set_sha256: '3' * 64 },
                         rollback: { generation_id: '4' * 64, rolled_back_from: '1' * 64,
                                     selected_manifest_sha256: '5' * 64, source_set_sha256: '6' * 64 } }
      File.write(File.join(@root, 'successor-recovery.json'), Legion::JSON.dump(recovery_state))
      allow(helpers::RecoveryEvidenceReader).to receive(:authenticate).and_return(
        parent: parent, verification_id: '2' * 64
      )

      disposition = Legion::Settings.with_overlay(extensions: { mind_growth: { local_verification: { enrollment: enrollment } } }) do
        helpers::RetentionDecision.confirmation_disposition(root: @root)
      end
      expect(disposition).to include(status: :held, reason: 'transfer_repair_call_failed')
      expect(disposition[:reference]).to include(kind: 'confirmation_refusal')
    end

    it 'returns nil from confirmation_disposition when no refusal exists (incomplete)' do
      File.write(File.join(@root, 'successor-recovery.json'), Legion::JSON.dump(
                                                                { status: 'recovered', terminal: true, parent: parent }
                                                              ))
      allow(helpers::RecoveryEvidenceReader).to receive(:authenticate).and_return(
        parent: parent, verification_id: '2' * 64
      )

      disposition = helpers::RetentionDecision.confirmation_disposition(root: @root)
      expect(disposition).to be_nil
    end
  end
end
