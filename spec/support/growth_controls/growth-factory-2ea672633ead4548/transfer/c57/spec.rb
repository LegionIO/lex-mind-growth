# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'

RSpec.describe 'c57 sealed transfer' do
  before(:context) do
    gem_root = Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path
    root = File.join(gem_root, 'spec/support/growth_controls/growth-factory-2ea672633ead4548/transfer')
    source = File.binread('generated.rb')
    @result = Legion::Extensions::MindGrowth::Helpers::TransferVerifier.new(root: root).verify(
      case_id: 'c57', source: source, source_sha256: Digest::SHA256.hexdigest(source),
      sealed_data_path: 'tmp/transfer-data.json', sealed_data_sha256: 'f9f16769cb76cbea9083ec4bea1ec21b1a7b175fb01ac98b5b9e707bcac1d105'
    )
  end

  it('c57.a') { expect(@result.fetch(:checks).fetch(0)).to eq(id: 'c57.a', passed: true) }
  it('c57.b') { expect(@result.fetch(:checks).fetch(1)).to eq(id: 'c57.b', passed: true) }
  it('c57.c') { expect(@result.fetch(:checks).fetch(2)).to eq(id: 'c57.c', passed: true) }
end
