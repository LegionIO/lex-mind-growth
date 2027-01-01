# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'

RSpec.describe 'c29 sealed transfer' do
  before(:context) do
    gem_root = Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path
    root = File.join(gem_root, 'spec/support/growth_controls/growth-factory-2ea672633ead4548/transfer')
    source = File.binread('generated.rb')
    @result = Legion::Extensions::MindGrowth::Helpers::TransferVerifier.new(root: root).verify(
      case_id: 'c29', source: source, source_sha256: Digest::SHA256.hexdigest(source),
      sealed_data_path: 'tmp/transfer-data.json', sealed_data_sha256: '438cf547a54f9e49612472684e4bfaf5c504579976d9b3541d06e00c6fdb5d08'
    )
  end

  it('c29.a') { expect(@result.fetch(:checks).fetch(0)).to eq(id: 'c29.a', passed: true) }
  it('c29.b') { expect(@result.fetch(:checks).fetch(1)).to eq(id: 'c29.b', passed: true) }
  it('c29.c') { expect(@result.fetch(:checks).fetch(2)).to eq(id: 'c29.c', passed: true) }
end
