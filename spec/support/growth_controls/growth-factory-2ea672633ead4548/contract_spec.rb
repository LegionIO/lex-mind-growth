# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/extensions/mind_growth/contract'

RSpec.describe 'independent factory contract qualification' do
  let(:root) { __dir__ }
  let(:author) { Legion::Extensions::MindGrowth::Contract::Author }

  it 'verifies all references including sealed-data files' do
    checked = author.verify_digests(root: root)
    expect(checked[:errors]).to eq([])
    expect(checked[:success]).to be(true)
  end

  it 'confirms the weakness identity' do
    manifest = Legion::JSON.load(File.binread(File.join(root, 'manifest.json')))
    expected = author.weakness_id(owner: manifest[:weakness][:owner], method: manifest[:weakness][:method])
    expect(manifest[:weakness][:id]).to eq(expected)
    expect(manifest[:feature_set]).to eq('factory_context_v1')
    expect(manifest[:schema_version]).to eq(2)
    expect(manifest[:case_identities]).to eq(%w[c29 c57 c93])
  end

  it 'keeps controls and sealed answers out of the proposer projection' do
    manifest = Legion::JSON.load(File.binread(File.join(root, 'manifest.json')))
    expect(manifest[:proposer_policy]).to eq(may_author: false, may_alter: false, may_select: false)
    projected = Legion::JSON.dump(author.proposer_projection(manifest: manifest))
    %w[a b].each do |role|
      controls = Legion::JSON.load(File.binread(File.join(root, role, 'controls.json')))
      expect(projected).not_to include(controls[:good][:code])
    end
    manifest[:cases].each do |row|
      expect(projected).not_to include(row[:sealed_data_file][:sha256])
    end
  end
end
