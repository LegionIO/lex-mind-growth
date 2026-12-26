# frozen_string_literal: true

require 'legion/extensions/eval/helpers/comparison_store'

module ComparisonOutcomeVerifier
  CODEC = Legion::Extensions::Eval::Helpers::ComparisonCodec

  def verify_comparison_outcome(root:, evidence_path:)
    expect(File.file?(evidence_path)).to be(true), "comparison evidence missing at #{evidence_path}"
    evidence = Legion::JSON.load(File.binread(evidence_path))
    store = Legion::Extensions::Eval::Helpers::ComparisonStore.read_only(root: root)
    expect(File.file?(File.join(root, 'early-origin.json'))).to be(false)

    plan = store.read(name: 'plan.json')
    plan_id = plan.fetch(:id)
    expect(plan_id).to eq(evidence.fetch(:plan_id))
    plan_payload = plan.fetch(:payload)
    definition = plan_payload.fetch(:definition)
    arms = definition.fetch(:arms)
    cases = definition.fetch(:cases)
    roles = evidence.fetch(:comparison_arm_roles).transform_keys(&:to_s)
    expect(arms).to match_array(roles.keys)
    expect(arms.size).to eq(3)
    expect(definition.fetch(:origin_commitment_sha256)).to(satisfy { |value| CODEC.checksum?(value: value) })
    expected_slots = cases.flat_map { |row| arms.map { |arm| { arm_id: arm, case_id: row.fetch(:case_id) } } }
    expect(definition.fetch(:order)).to match_array(expected_slots)

    implementation_digests = comparison_implementation_digests(roles: roles, evidence: evidence)
    comparison_execution_records(store: store, plan_id: plan_id, plan_payload: plan_payload,
                                 definition: definition, digests: implementation_digests)
    verify_comparison_decision(store: store, evidence: evidence,
                               vectors: @comparison_vectors, roles: roles)
  end

  private

  def comparison_implementation_digests(roles:, evidence:)
    expect(roles.values).to contain_exactly('subject', 'g0', 'unchanged')
    proposals = evidence.fetch(:second_proposals)
    base = evidence.fetch(:base).fetch(:source_sha256)
    g0 = proposals.fetch(:g0).fetch(:candidate_sha256)
    g1 = proposals.fetch(:g1).fetch(:candidate_sha256)
    [base, g0, g1].each { |value| expect(CODEC.checksum?(value: value)).to be(true) }
    expect([base, g0, g1].uniq.size).to eq(3)
    expected = { 'subject' => g1, 'g0' => g0, 'unchanged' => base }
    roles.to_h { |arm, role| [arm, expected.fetch(role)] }
  end

  def comparison_execution_records(store:, plan_id:, plan_payload:, definition:, digests:)
    prepared_cases = plan_payload.fetch(:prepared_cases)
    @comparison_vectors = definition.fetch(:order).map do |slot|
      key = CODEC.digest(value: slot)
      execution = store.read(name: "execution-#{key}.json")
      vector = store.read(name: "vector-#{key}.json")
      execution_payload = execution.fetch(:payload)
      vector_payload = vector.fetch(:payload)
      expect(execution_payload).to include(plan_id: plan_id, arm_id: slot.fetch(:arm_id), case_id: slot.fetch(:case_id))
      expect(vector_payload).to include(plan_id: plan_id, arm_id: slot.fetch(:arm_id), case_id: slot.fetch(:case_id),
                                        assessment_status: 'assessed', execution_id: execution.fetch(:id))
      prepared_case = prepared_cases.find { |item| item.fetch(:case_id) == slot.fetch(:case_id) }
      expect(prepared_case).not_to be_nil
      expect(prepared_case.fetch(:parent_record_sha256)).to(satisfy { |value| CODEC.checksum?(value: value) })
      expected_check_ids = prepared_case.fetch(:mapping).map { |check| check.fetch(:check_id) }
      expect(vector_payload.fetch(:checks).map { |check| check.fetch(:id) }).to match_array(expected_check_ids)
      proof = execution_payload.fetch(:proof)
      verify_execution_identity(proof: proof, slot: slot, definition: definition,
                                expected_digest: digests.fetch(slot.fetch(:arm_id)))
      vector.fetch(:id)
    end
  end

  def verify_execution_identity(proof:, slot:, definition:, expected_digest:)
    row = definition.fetch(:cases).find { |item| item.fetch(:case_id) == slot.fetch(:case_id) }
    expect(row).not_to be_nil
    expect(proof).to include(case_id: slot.fetch(:case_id), arm_id: slot.fetch(:arm_id),
                             parent: row.fetch(:shared_parent), reset_sha256: row.fetch(:reset_sha256),
                             common_pins: definition.fetch(:common_pins))
    expect(proof.fetch(:implementation_sha256)).to eq(expected_digest)
    expect(CODEC.checksum?(value: proof.fetch(:implementation_sha256))).to be(true)
    expect(CODEC.checksum?(value: proof.fetch(:raw_source_sha256))).to be(true)
    expect(proof.fetch(:request_id)).to be_a(String)
    expect(CODEC.checksum?(value: proof.fetch(:input_digest))).to be(true)
  end

  def verify_comparison_decision(store:, evidence:, vectors:, roles:)
    subject_id = roles.find { |_arm, role| role == 'subject' }&.first
    expect(subject_id).not_to be_nil
    scorecard = store.read(name: 'scorecard.json')
    expect(scorecard.fetch(:id)).to eq(evidence.fetch(:scorecard_id))
    payload = scorecard.fetch(:payload)
    expect(payload).to include(plan_id: evidence.fetch(:plan_id), status: 'scored', vector_ids: vectors)
    scores = payload.fetch(:scores).transform_keys(&:to_s)
    losses = payload.fetch(:lost_prior_positives).transform_keys(&:to_s)
    expect(scores.keys).to match_array(roles.keys)
    expect(losses.keys).to match_array(roles.keys)
    expect(losses.fetch(subject_id)).to eq([])
    comparator_scores = roles.reject { |arm, _| arm == subject_id }.keys.map { |arm| scores.fetch(arm) }
    expect(scores.fetch(subject_id)).to be > comparator_scores.max

    decision = store.read(name: 'decision.json')
    expect(decision.fetch(:id)).to eq(evidence.fetch(:decision_id))
    expect(decision.fetch(:payload)).to include(plan_id: evidence.fetch(:plan_id), scorecard_id: scorecard.fetch(:id),
                                                subject_arm_id: subject_id, status: 'win', reason: nil)
  end
end
