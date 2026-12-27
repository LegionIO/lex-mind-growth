# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'

RSpec.describe 'c68 transfer' do
  before(:context) do
    source = File.binread('generated.rb')
    @result = Legion::Extensions::MindGrowth::Helpers::TransferVerifier.new.verify(
      case_id: 'c68', source: source, source_sha256: Digest::SHA256.hexdigest(source),
      sealed_data_path: 'tmp/transfer-data.json', sealed_data_sha256: 'f68b2d57730a0c990039b0f5427928d93ee8b6b86c0db37b4a7752e2f70243f0'
    )
  end

  it('c68.a') { expect(@result.fetch(:checks).fetch(0)).to eq(id: 'c68.a', passed: true) }
  it('c68.b') { expect(@result.fetch(:checks).fetch(1)).to eq(id: 'c68.b', passed: true) }
  it('c68.c') { expect(@result.fetch(:checks).fetch(2)).to eq(id: 'c68.c', passed: true) }
end
