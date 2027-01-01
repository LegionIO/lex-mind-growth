# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CandidateVerification, 'cold approval scope' do
  let(:reader) { described_class.new }
  let(:scope) { { source: 'operator', repository: 'example/extension', base_revision: 'a' * 40 } }
  let(:record) do
    { binding: { scope: scope }, qualified: true, approved: true, qualification: { passed: true },
      approval: { passed: true, verdict: 'approve', method: 'review_generated' } }
  end

  it 'refuses fixture assets even if every remaining approval gate is reported valid' do
    scope[:asset] = { kind: 'behavioral_fixture', id: 'unit', sha256: 'b' * 64 }
    allow(reader).to receive(:consumed_binding?).and_return(true)
    id = Digest::SHA256.hexdigest(Legion::JSON.dump(record))
    record[:verification_id] = id
    expect(reader.send(:valid_approved_record?, record: record, verification_id: id)).to be false
  end

  it 'retains consumed-binding validation for non-asset scope' do
    allow(reader).to receive(:consumed_binding?).and_return(false)
    id = Digest::SHA256.hexdigest(Legion::JSON.dump(record))
    record[:verification_id] = id
    expect(reader.send(:valid_approved_record?, record: record, verification_id: id)).to be false
    expect(reader).to have_received(:consumed_binding?).with(record: record)
  end
end
