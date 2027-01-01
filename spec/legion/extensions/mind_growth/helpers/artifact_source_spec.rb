# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/artifact_source'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ArtifactSource do
  let(:source) { "# inert original source\n" }

  it 'uses the exact pinned generated or snapshot artifact without an alias fallback' do
    ['generated.rb', 'snapshot/lib/example.rb'].each do |path|
      contract = { schema_version: 1, layout: path == 'generated.rb' ? 'generated' : 'snapshot', target_path: 'lib/example.rb',
                   artifact: { path: path, sha256: Digest::SHA256.hexdigest(source) } }
      expect(described_class.resolve(source_contract: contract, artifacts: { path => source })).to include(success: true, source: source, path: path)
      expect(described_class.resolve(source_contract: contract, artifacts: { 'candidate_a.rb' => source })).to include(success: false)
      expect(described_class.resolve(source_contract: contract, artifacts: { path => "#{source}changed" })).to include(success: false)
    end
  end
end
