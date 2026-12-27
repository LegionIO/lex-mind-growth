# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'

RSpec.describe 'c45 transfer' do
  before(:context) do
    source = File.binread('generated.rb')
    @result = Legion::Extensions::MindGrowth::Helpers::TransferVerifier.new.verify(
      case_id: 'c45', source: source, source_sha256: Digest::SHA256.hexdigest(source),
      sealed_data_path: 'tmp/transfer-data.json', sealed_data_sha256: 'bc817f9df9812c01579dc9c92b8914251d1ab3b1fafd489e3794b3363d9bbe76'
    )
  end

  it('c45.a') { expect(@result.fetch(:checks).fetch(0)).to eq(id: 'c45.a', passed: true) }
  it('c45.b') { expect(@result.fetch(:checks).fetch(1)).to eq(id: 'c45.b', passed: true) }
  it('c45.c') { expect(@result.fetch(:checks).fetch(2)).to eq(id: 'c45.c', passed: true) }
end
