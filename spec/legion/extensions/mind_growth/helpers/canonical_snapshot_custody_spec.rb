# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/canonical_snapshot_custody'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CanonicalSnapshotCustody do
  let(:path) { 'lib/example/target.rb' }
  let(:source) { 'module ExampleTarget; end' }
  let(:setup) { 'require "legion/settings"' }
  let(:dependency) { { path: 'lib/example/readonly.rb', source: 'FUTURE_PRIVATE_SENTINEL', sha256: sha('FUTURE_PRIVATE_SENTINEL') } }
  let(:document) { Legion::JSON.dump({ schema_version: 1, readonly_sources: [dependency] }) }
  let(:helper_sha) { sha('native snapshot implementation') }
  let(:digests) { { path => sha(source), dependency[:path] => dependency[:sha256] } }
  let(:record) do
    { binding: {
      request:         { mode: 'baseline', source_layout: 'canonical', path: path, verification_dependencies_path: '/private/dependencies.json',
                 verification_dependencies_sha256: sha(document) },
      source_digests:  { path => sha(source) },
      source_snapshot: { target_path: path, raw_target_sha256: sha(source), raw_target_bytes: source.bytesize,
                         source_digests: digests, setup_sha256: sha(setup) },
      verifier:        { source_snapshot: { path: '/private/source_snapshot.rb', sha256: helper_sha } }
    }, evaluation: { stages: { specs: { evidence: { source_snapshot: {
      target_path: path, source_digests: digests.dup, setup_sha256: sha(setup), loader_sha256: sha('native generated loader')
    } } } } } }
  end

  def sha(value)
    Digest::SHA256.hexdigest(value)
  end

  def valid(bytes = document, kind: 'evaluation', sources: { path => source })
    described_class.new.valid?(record: record, kind: kind, sources: sources, setup: setup,
                               verification_dependencies: bytes, snapshot_helper_sha256: helper_sha)
  end

  it 'binds only raw target bytes while separately attesting all execution dependencies and setup' do
    expect(valid).to be(true)
    expect(Legion::JSON.dump(record)).not_to include('FUTURE_PRIVATE_SENTINEL')
    decoded = Legion::JSON.load(Legion::JSON.dump(record))
    expect(described_class.new.valid?(record: decoded, kind: 'evaluation', sources: { path => source }, setup: setup,
                                      verification_dependencies: document, snapshot_helper_sha256: helper_sha)).to be(true)
  end

  it 'rejects a wrapper alias and dependency bodies in the proposer source map' do
    record[:binding][:source_snapshot][:raw_target_sha256] = sha("#{setup}\n#{source}")
    expect(valid).to be(false)
    record[:binding][:source_snapshot][:raw_target_sha256] = sha(source)
    expect(valid(sources: { path => source, dependency[:path] => dependency[:source] })).to be(false)
  end

  it 'rejects changed private manifest bytes, unpinned content and duplicate canonical paths' do
    expect(valid("#{document}\n")).to be(false)
    dependency[:source] += 'changed'
    changed = Legion::JSON.dump({ schema_version: 1, readonly_sources: [dependency] })
    record[:binding][:request][:verification_dependencies_sha256] = sha(changed)
    expect(valid(changed)).to be(false)
    dependency[:source] = 'FUTURE_PRIVATE_SENTINEL'
    duplicate = Legion::JSON.dump({ schema_version: 1, readonly_sources: [dependency, dependency] })
    record[:binding][:request][:verification_dependencies_sha256] = sha(duplicate)
    expect(valid(duplicate)).to be(false)
  end

  it 'requires exact native dependency, setup and loader attestations' do
    snapshot = record[:evaluation][:stages][:specs][:evidence][:source_snapshot]
    snapshot[:source_digests][dependency[:path]] = sha('another dependency')
    expect(valid).to be(false)
    snapshot[:source_digests] = digests.dup
    snapshot[:setup_sha256] = sha('another setup')
    expect(valid).to be(false)
    snapshot[:setup_sha256] = sha(setup)
    snapshot[:loader_sha256] = nil
    expect(valid).to be(false)
  end

  it 'refuses an unbound helper implementation or snapshot fields containing private source text' do
    record[:binding][:verifier][:source_snapshot][:sha256] = sha('another implementation')
    expect(valid).to be(false)
    record[:binding][:verifier][:source_snapshot][:sha256] = helper_sha
    record[:evaluation][:stages][:specs][:evidence][:source_snapshot][:readonly_sources] = [dependency]
    expect(valid).to be(false)
  end

  context 'with selected execution sources from the reader boundary' do
    let(:path) { 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb' }
    let(:dependency) do
      { path: 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb', source: 'FUTURE_PRIVATE_SENTINEL',
        sha256: sha('FUTURE_PRIVATE_SENTINEL') }
    end
    let(:selected_state) do
      klass = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet
      reader = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification, verified: nil)
      set = klass.new(feature_set: 'mind_growth_context_v1', source_scopes: {}, authority: reader)
      base = set.baseline(sources: { path => source, dependency[:path] => dependency[:source] })
      set.with_reference(state: base, reference: { worker_id: 'comparison-worker', generation_id: sha('generation'),
                                                  selection_id: sha('selection'), manifest_sha256: sha('manifest') })
    end

    before do
      record[:binding][:request].delete(:verification_dependencies_path)
      record[:binding][:request].delete(:verification_dependencies_sha256)
      record[:binding][:request][:selected_baseline] = selected_state[:reference]
      record[:binding][:selected_baseline] = Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.metadata(snapshot: selected_state)
    end

    def selected_valid(bytes = nil)
      described_class.new.valid?(record: record, kind: 'evaluation', sources: { path => source }, setup: setup,
                                 verification_dependencies: bytes, snapshot_helper_sha256: helper_sha, selected_snapshot: selected_state)
    end

    it 'binds private dependencies directly without a file handoff or proposer source' do
      expect(selected_valid).to be(true)
      expect(record[:binding][:request]).not_to have_key(:verification_dependencies_path)
      expect(Legion::JSON.dump(record)).not_to include('FUTURE_PRIVATE_SENTINEL')
    end

    it 'checks an explicit manifest rather than dropping or replacing a mismatch' do
      record[:binding][:request].merge!(verification_dependencies_path: '/private/operator.json', verification_dependencies_sha256: sha(document))
      expect(selected_valid(document)).to be(true)
      altered = dependency.merge(source: 'different bytes', sha256: sha('different bytes'))
      bytes = Legion::JSON.dump({ schema_version: 1, readonly_sources: [altered] })
      record[:binding][:request][:verification_dependencies_sha256] = sha(bytes)
      expect(selected_valid(bytes)).to be(false)
    end

    it 'requires a complete manifest pair and the same selected reference' do
      record[:binding][:request][:verification_dependencies_path] = '/private/incomplete.json'
      expect(selected_valid).to be(false)
      record[:binding][:request].delete(:verification_dependencies_path)
      record[:binding][:request][:selected_baseline] = selected_state[:reference].merge(selection_id: sha('another selection'))
      expect(selected_valid).to be(false)
    end
  end

  it 'preserves flat and untyped verification boundaries' do
    expect(valid(kind: 'verification')).to be(false)
    record[:binding][:request][:source_layout] = 'flat'
    expect(valid).to be(false)
  end
end
