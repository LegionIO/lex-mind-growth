# frozen_string_literal: true

require 'open3'
require 'rbconfig'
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

  it 'revalidates an archived parent under its original approval scope after a contract changes' do
    scopes = { context: 'c' * 64, feedback: 'd' * 64 }
    policy.replace(feature_set: 'mind_growth_context_v1', source_scopes: scopes, worker_id: 'archive-worker', mode: 'verified_scope')
    adopter.instance_variable_set(:@root, @directory)
    allow(adopter).to receive(:prepare!).and_return(nil)
    baseline = adopter.baseline_snapshot
    path = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: policy[:feature_set]).fetch('context')[:path]
    original = baseline[:sources][path]
    candidate = "#{original}\n# Archived selection fixture.\n"
    id = 'e' * 64
    # Only the native approval reader is doubled; selection, archive and
    # source-vector verification use the production consumers.
    record = {
      verification_id: id, qualified: true, approved: true, classification: 'generated',
      candidate_sources: { path => candidate },
      binding: {
        candidate_id:      'f' * 64,
        request:           { path: path, scope_sha256: scopes[:context] },
        source_digests:    { path => Digest::SHA256.hexdigest(original) },
        candidate_digests: { path => Digest::SHA256.hexdigest(candidate) },
        source_snapshot:   { target_path: path, raw_target_sha256: Digest::SHA256.hexdigest(original),
                           raw_target_bytes: original.bytesize, source_digests: baseline[:source_digests] }
      }
    }
    authority = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification, verified: record)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(authority)
    adopter.instance_variable_set(:@source_set_authority, authority)
    adopter.instance_variable_set(:@source_set_engine, nil)
    selected = adopter.select(verification_id: id)
    expect(selected[:success]).to be(true)
    reference = selected.fetch(:reference)
    original_snapshot = adopter.snapshot(reference: reference, current: true)
    manifest_path = selected.fetch(:selected_manifest_path)
    original_manifest = File.binread(manifest_path)

    policy[:source_scopes] = { context: '1' * 64, feedback: '2' * 64 }
    adopter.instance_variable_set(:@source_set_engine, nil)
    continued = adopter.snapshot(reference: reference, current: true)
    expect(continued).to eq(original_snapshot)
    expect(continued[:sources][path]).to eq(candidate)
    expect(continued[:authorities][path][:scope_sha256]).to eq(scopes[:context])
    expect(File.binread(manifest_path)).to eq(original_manifest)

    record[:binding][:request][:scope_sha256] = policy[:source_scopes][:context]
    expect(adopter.snapshot(reference: reference, current: true)).to be_nil
    expect(File.binread(manifest_path)).to eq(original_manifest)
  end

  it 'cold-loads every registered role even when the context source does not require its sibling' do
    features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: policy[:feature_set])
    fixtures = features.to_h do |role, feature|
      source = "module #{feature[:owner]}\n  def #{feature[:method]}(**)\n    '#{role}'\n  end\nend\n"
      [feature[:path], source]
    end
    adopter.send(:stage_source_tree, id: generation_id, sources: fixtures)
    program = <<~'RUBY'
      require 'legion/extensions/mind_growth/helpers/local_adoption'
      helpers = Legion::Extensions::MindGrowth::Helpers
      directory, generation, feature_set = ARGV
      features = helpers::ApprovedSourceSet.features(feature_set: feature_set)
      paths = features.to_h { |role, feature| [feature[:path], File.join(directory, "generation-#{generation}", feature[:path])] }
      adopter = helpers::LocalAdoption.new
      adopter.instance_variable_set(:@policy, { feature_set: feature_set })
      adopter.instance_variable_set(:@directory, directory)
      adopter.send(:require_source_set, paths: paths, manifest: { schema_version: 2, generation_id: generation })
      observed = features.to_h do |role, feature|
        owner = Object.const_get(feature[:owner])
        method = owner.instance_method(feature[:method])
        [role, { result: method.bind_call(Object.new.extend(owner)), path: method.source_location.first }]
      end
      puts "COLD_REGISTERED=#{Legion::JSON.dump(observed)}"
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', program, @directory, generation_id, policy[:feature_set])
    expect(status.success?).to be(true), "#{stdout}\n#{stderr}"
    line = stdout.lines.find { |entry| entry.start_with?('COLD_REGISTERED=') }
    observed = Legion::JSON.load(line.delete_prefix('COLD_REGISTERED='))
    features.each do |role, feature|
      expect(observed.fetch(role.to_sym)).to eq(result: role, path: File.join(@directory, "generation-#{generation_id}", feature[:path]))
    end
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
