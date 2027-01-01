# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'

RSpec.describe 'c07 transfer' do
  before(:context) do
    source = File.binread('generated.rb')
    @result = Legion::Extensions::MindGrowth::Helpers::TransferVerifier.new.verify(
      case_id: 'c07', source: source, source_sha256: Digest::SHA256.hexdigest(source),
      sealed_data_path: 'tmp/transfer-data.json', sealed_data_sha256: '2c72195d2b62e13e858eb2d1971de2a435f2cb41afef2e7c742e7f75bcf7ac74'
    )
  end

  it('c07.a') { expect(@result.fetch(:checks).fetch(0)).to eq(id: 'c07.a', passed: true) }
  it('c07.b') { expect(@result.fetch(:checks).fetch(1)).to eq(id: 'c07.b', passed: true) }
  it('c07.c') { expect(@result.fetch(:checks).fetch(2)).to eq(id: 'c07.c', passed: true) }
end
