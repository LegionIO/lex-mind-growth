# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'

RSpec.describe 'c19 transfer' do
  before(:context) do
    source = File.binread('generated.rb')
    @result = Legion::Extensions::MindGrowth::Helpers::TransferVerifier.new.verify(
      case_id: 'c19', source: source, source_sha256: Digest::SHA256.hexdigest(source),
      sealed_data_path: 'tmp/transfer-data.json', sealed_data_sha256: '788fe85dc64abf50c4ad1d03b04c13637b8f2a16029ef76638058999767e7a85'
    )
  end

  it('c19.a') { expect(@result.fetch(:checks).fetch(0)).to eq(id: 'c19.a', passed: true) }
  it('c19.b') { expect(@result.fetch(:checks).fetch(1)).to eq(id: 'c19.b', passed: true) }
  it('c19.c') { expect(@result.fetch(:checks).fetch(2)).to eq(id: 'c19.c', passed: true) }
end
