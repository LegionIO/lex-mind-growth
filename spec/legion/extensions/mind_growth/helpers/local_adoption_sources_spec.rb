# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/local_adoption_sources'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::LocalAdoptionSources do
  let(:policy) { { feature_set: 'mind_growth_context_v1' } }
  let(:adopter) do
    instance = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new
    instance.extend(described_class)
    instance.instance_variable_set(:@policy, policy)
    instance.instance_variable_set(:@directory, @directory)
    instance
  end
  let(:generation_id) { 'a' * 64 }
  let(:sources) do
    Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: policy[:feature_set]).to_h do |name, feature|
      [feature[:path], "# inert #{name} persistence fixture\n"]
    end
  end

  around do |example|
    parent = File.expand_path('tmp', Dir.pwd)
    FileUtils.mkdir_p(parent)
    Dir.mktmpdir('source-tree-', parent) do |directory|
      @directory = File.realpath(directory)
      example.run
    end
  end

  it 'returns the registered G0 source set and keeps pending selection read-only' do
    scopes = { context: 'a' * 64, feedback: 'b' * 64 }
    adopter.instance_variable_set(:@policy, policy.merge(source_scopes: scopes, worker_id: 'source-set-worker', mode: 'verified_scope'))
    allow(adopter).to receive(:prepare!).and_return(nil)

    baseline = adopter.baseline_snapshot
    pending = adopter.pending_selection
    expect(baseline).to include(reference: nil, feature_set: policy[:feature_set], sources: kind_of(Hash),
                                source_digests: kind_of(Hash), authorities: kind_of(Hash), source_set_sha256: kind_of(String))
    expect(baseline[:sources].keys).to match_array(sources.keys)
    expect(pending).to include(success: true, status: :baseline, generation_id: nil, verification_id: nil, reference: nil)
    expect(File.exist?(File.join(@directory, 'selected.json'))).to be(false)
  end

  it 'persists only the registered canonical files once without an activation pointer' do
    adopter.send(:stage_source_tree, id: generation_id, sources: sources)
    tree = File.join(@directory, "generation-#{generation_id}")
    expect(adopter.send(:read_source_tree, id: generation_id)).to eq(sources)
    timestamps = sources.keys.to_h { |path| [path, File.stat(File.join(tree, path)).mtime] }
    adopter.send(:stage_source_tree, id: generation_id, sources: sources)
    expect(sources.keys.to_h { |path| [path, File.stat(File.join(tree, path)).mtime] }).to eq(timestamps)
    expect(sources.keys.map { |path| File.stat(File.join(tree, path)).mode & 0o777 }).to eq([0o400, 0o400])
    expect(File.exist?(File.join(@directory, 'selected.json'))).to be(false)
  end

  it 'rejects extra files in a closed generation tree' do
    adopter.send(:stage_source_tree, id: generation_id, sources: sources)
    tree = File.join(@directory, "generation-#{generation_id}")
    File.write(File.join(tree, 'extra.rb'), '# unsupported')
    expect { adopter.send(:read_source_tree, id: generation_id) }.to raise_error(
      Legion::Extensions::MindGrowth::Helpers::LocalAdoption::Rejected, /Unexpected/
    )
  end

  it 'rejects a registered path replaced with a symlink' do
    adopter.send(:stage_source_tree, id: generation_id, sources: sources)
    path = File.join(@directory, "generation-#{generation_id}", sources.keys.first)
    other = File.join(@directory, 'outside.rb')
    File.write(other, sources.values.first)
    FileUtils.rm(path)
    File.symlink(other, path)
    expect { adopter.send(:read_source_tree, id: generation_id) }.to raise_error(
      Legion::Extensions::MindGrowth::Helpers::LocalAdoption::Rejected, /Unexpected/
    )
  end

  it 'rejects an unregistered source before creating any generation directory' do
    expect { adopter.send(:stage_source_tree, id: generation_id, sources: sources.merge('../outside.rb' => '# unsupported')) }.to raise_error(
      Legion::Extensions::MindGrowth::Helpers::LocalAdoption::Rejected, /Unregistered/
    )
    expect(Dir.children(@directory)).to be_empty
  end

  it 'leaves an interrupted source-tree write unpublished and preserves its evidence' do
    allow(File).to receive(:rename).and_raise(Errno::EIO)
    expect { adopter.send(:stage_source_tree, id: generation_id, sources: sources) }.to raise_error(Errno::EIO)
    expect(File.exist?(File.join(@directory, "generation-#{generation_id}"))).to be(false)
    expect(Dir.glob(File.join(@directory, "generation-#{generation_id}-*.tmp")).size).to eq(1)
    expect(File.exist?(File.join(@directory, 'selected.json'))).to be(false)
  end
end
