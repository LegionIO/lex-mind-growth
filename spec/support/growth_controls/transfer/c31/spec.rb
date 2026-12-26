# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'

RSpec.describe 'c31 transfer' do
  before(:context) do
    source = File.binread('generated.rb')
    @result = Legion::Extensions::MindGrowth::Helpers::TransferVerifier.new.verify(
      case_id: 'c31', source: source, source_sha256: Digest::SHA256.hexdigest(source),
      sealed_data_path: 'tmp/transfer-data.json', sealed_data_sha256: '3856626a2569fa7d0a7928141a1489d00f8fffd97401afd7bf91f752e9b5eabd'
    )
  end

  it('c31.a') { expect(@result.fetch(:checks).fetch(0)).to eq(id: 'c31.a', passed: true) }
  it('c31.b') { expect(@result.fetch(:checks).fetch(1)).to eq(id: 'c31.b', passed: true) }
  it('c31.c') { expect(@result.fetch(:checks).fetch(2)).to eq(id: 'c31.c', passed: true) }
end
