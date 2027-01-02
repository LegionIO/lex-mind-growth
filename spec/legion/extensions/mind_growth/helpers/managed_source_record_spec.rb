# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/candidate_verification'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateVerification, 'managed source custody' do
  subject(:verifier) { described_class.new }

  let(:identity) do
    { project_ref: 'project-001', request_ref: 'request-001', request_revision: 1, request_digest: 'a' * 64, scope_ref: 'scope-001' }
  end
  let(:before) { { 'lib/context.rb' => "module Context; VALUE = :before; end\n", 'lib/feedback.rb' => "module Feedback; VALUE = :same; end\n" } }
  let(:after) { before.merge('lib/context.rb' => before.fetch('lib/context.rb').sub(':before', ':after')) }
  let(:context) { { tenant_id: 'tenant-001' } }
  let(:owner) { Module.new }
  let(:implementation) do
    { scope_ref: 'scope-001', parent_ref: { reference: 'parent-control-001', digest: 'b' * 64 }, source_set_digest: 'c' * 64,
      original_request: identity.slice(:project_ref, :request_ref, :request_revision, :request_digest),
      parent_source_manifest: original[:request][:source_manifest],
      manifest: { entries: after.map { |path, bytes| { path: path, bytes: bytes, byte_length: bytes.bytesize, sha256: sha(bytes) } } } }
  end
  let(:candidate) { identity.merge(schema: 1, claim: 'project_candidate', sources: after) }
  let(:materials) do
    { 'candidate-001' => Legion::JSON.dump(candidate), 'implementation-001' => Legion::JSON.dump(implementation),
      'original-context' => before.fetch('lib/context.rb'), 'original-feedback' => before.fetch('lib/feedback.rb') }
  end
  let(:original) do
    identity.merge(request: {
                     source_manifest: { entries: before.map do |path, bytes|
                       { path: path, role: 'source', material_ref: path.include?('context') ? 'original-context' : 'original-feedback',
                         byte_length: bytes.bytesize, sha256: sha(bytes) }
                     end },
                     operations:      { 'construct-001': { action: 'construct', outputs: { candidate: { role: 'candidate', reference: 'candidate-001' } } } }
                   })
  end
  let(:record) do
    implementation_ref = { reference: 'implementation-001', digest: sha(materials.fetch('implementation-001')) }
    { schema_version: 2, record_kind: 'managed_qualification', classification: 'managed_assessment', verification_id: 'd' * 64, qualified: true,
      binding: identity.merge(custody: { kind: 'fleet', tenant_id: 'tenant-001' }),
      terminal: { result: { candidate_ref: 'candidate-001', candidate_digest: sha(materials.fetch('candidate-001')) } },
      assessment: { operation_id: 'grade-001', artifact: { source_set_digest: 'c' * 64, parent_ref: implementation[:parent_ref],
                                                         implementation_ref: implementation_ref } } }
  end

  before do
    # Only the already authenticated receipt boundary is doubled. These are
    # technical data controls, not live grades, approvals or daemon effects.
    allow(verifier).to receive(:verified).with(verification_id: 'd' * 64).and_return(record)
    allow(verifier).to receive(:resolve_project_custody)
      .with(project_ref: 'project-001', request_ref: 'request-001')
      .and_return(success: true, original: original, owner: owner, task_context: context, custody: :fleet)
    allow(owner).to receive(:read_material) do |scope_ref:, operation_id:, reference:, role:, task_context:, **|
      expect(scope_ref).to eq('scope-001')
      expect(task_context).to eq(context)
      expect(operation_id).to eq(reference == 'implementation-001' ? 'grade-001' : 'construct-001')
      expect(role).to eq(if reference == 'implementation-001'
                           'implementation'
                         else
                           (reference == 'candidate-001' ? 'candidate' : 'source')
                         end)
      { success: true, material: materials.fetch(reference) }
    end
  end

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  it 'resolves original bytes and the exact independently assessed implementation without treating controls as parent source' do
    result = verifier.source_verified(verification_id: 'd' * 64)

    expect(result[:source_material]).to include(before: before, after: after)
    expect(result[:source_material][:implementation][:parent_ref]).to eq(implementation[:parent_ref])
    expect(result[:binding][:source_snapshot][:source_digests]).to eq(before.transform_values { |bytes| sha(bytes) })
    expect(result[:candidate_sources]).to eq('lib/context.rb' => after.fetch('lib/context.rb'))
    expect(result).not_to have_key(:approved)
  end

  it 'refuses original source drift even when the independent grade remains present' do
    record
    materials['original-feedback'] = 'intervening source bytes'

    expect(verifier.source_verified(verification_id: 'd' * 64)).to be_nil
  end

  it 'refuses candidate bytes that differ from the actually assessed implementation' do
    implementation[:manifest][:entries].first[:bytes] = 'different implementation'
    materials['implementation-001'] = Legion::JSON.dump(implementation)
    record[:assessment][:artifact][:implementation_ref][:digest] = sha(materials.fetch('implementation-001'))

    expect(verifier.source_verified(verification_id: 'd' * 64)).to be_nil
  end

  it 'refuses a different native owner before opening candidate or original source material' do
    record[:binding][:custody][:tenant_id] = 'different-tenant'
    expect(owner).not_to receive(:read_material)

    expect(verifier.source_verified(verification_id: 'd' * 64)).to be_nil
  end
end
