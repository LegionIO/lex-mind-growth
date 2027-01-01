# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'

RSpec.describe 'c77 sealed transfer' do
  before(:context) do
    gem_root = Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path
    root = File.join(gem_root, 'spec/support/growth_controls/growth-v3-e9e0f4fc71247d6d/transfer')
    source = File.binread('generated.rb')
    @result = Legion::Extensions::MindGrowth::Helpers::TransferVerifier.new(root: root).verify(
      case_id: 'c77', source: source, source_sha256: Digest::SHA256.hexdigest(source),
      sealed_data_path: 'tmp/transfer-data.json', sealed_data_sha256: '326b11a7c2641ef1660836425194b9faf8809defee45b85abbc7f85866599f9d'
    )
  end

  it('c77.a') { expect(@result.fetch(:checks).fetch(0)).to eq(id: 'c77.a', passed: true) }
  it('c77.b') { expect(@result.fetch(:checks).fetch(1)).to eq(id: 'c77.b', passed: true) }
  it('c77.c') { expect(@result.fetch(:checks).fetch(2)).to eq(id: 'c77.c', passed: true) }
end
