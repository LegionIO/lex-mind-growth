# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'

RSpec.describe 'c52 transfer' do
  before(:context) do
    source = File.binread('generated.rb')
    @result = Legion::Extensions::MindGrowth::Helpers::TransferVerifier.new.verify(
      case_id: 'c52', source: source, source_sha256: Digest::SHA256.hexdigest(source),
      sealed_data_path: 'tmp/transfer-data.json', sealed_data_sha256: '239701dd6e6ff8a62661fbe97603480d4d337391757122815e54dbbffecabbdd'
    )
  end

  it('c52.a') { expect(@result.fetch(:checks).fetch(0)).to eq(id: 'c52.a', passed: true) }
  it('c52.b') { expect(@result.fetch(:checks).fetch(1)).to eq(id: 'c52.b', passed: true) }
  it('c52.c') { expect(@result.fetch(:checks).fetch(2)).to eq(id: 'c52.c', passed: true) }
end
