# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/selected_baseline_custody'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody do
  subject(:custody) { described_class.new }

  let(:source_set) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet }
  let(:features) { source_set.features(feature_set: 'mind_growth_context_v1') }
  let(:target) { features.fetch('feedback').fetch(:path) }
  let(:sibling) { features.fetch('context').fetch(:path) }
  let(:sources) { { sibling => "module ComparisonContext; end\n", target => "module ComparisonFeedback; end\n" } }
  let(:reference) do
    { worker_id: 'comparison-worker', generation_id: sha('generation'), selection_id: sha('selection'), manifest_sha256: sha('manifest') }
  end
  # These are comparison inputs, not a storage authority or earned selection.
  # The controller obtains its State only from the real authenticated reader.
  let(:snapshot) do
    authority = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification, verified: nil)
    set = source_set.new(feature_set: 'mind_growth_context_v1', source_scopes: {}, authority: authority)
    set.with_reference(state: set.baseline(sources: sources), reference: reference)
  end
  let(:binding) do
    { request: { mode: 'baseline', source_layout: 'canonical', path: target, selected_baseline: reference },
      selected_baseline: custody.metadata(snapshot: snapshot), source_digests: { target => sha(sources[target]) },
      source_snapshot: { source_digests: snapshot[:source_digests] } }
  end
  let(:evaluation) do
    { binding: binding, input_sources: { target => sources[target] }, evaluation: execution(sources[target]), approved: false }
  end

  def sha(value) = Digest::SHA256.hexdigest(value)

  def execution(code)
    digests = snapshot[:source_digests].merge(target => sha(code))
    { stages: { specs: { evidence: { code_sha256: sha(code), source_snapshot: { source_digests: digests } } } } }
  end

  def copy(value) = Marshal.load(Marshal.dump(value))

  it 'joins a target-only baseline to the complete selected execution map without granting approval' do
    expect(custody.valid?(record: evaluation, kind: 'evaluation', snapshot: snapshot)).to be(true)
    expect(evaluation[:approved]).to be(false)
    expect(custody.metadata(snapshot: snapshot).keys.sort).to eq(described_class::FIELDS.sort)
    expect(custody.metadata(snapshot: snapshot)).not_to have_key(:sources)
  end

  it 'joins distinct raw before and candidate arms while preserving the same readonly sibling' do
    candidate = "#{sources[target]}# independent candidate\n"
    record = { binding: binding, before_sources: { target => sources[target] }, candidate_sources: { target => candidate },
               baseline: execution(sources[target]), candidate: execution(candidate), approved: false }
    expect(custody.valid?(record: record, kind: 'verification', snapshot: snapshot)).to be(true)
    expect(record[:approved]).to be(false)
    record[:candidate][:stages][:specs][:evidence][:source_snapshot][:source_digests][sibling] = sha('another sibling')
    expect(custody.valid?(record: record, kind: 'verification', snapshot: snapshot)).to be(false)
  end

  it 'rejects stale selection identity and tampered metadata before accepting native evidence' do
    changed = copy(evaluation)
    changed[:binding][:request][:selected_baseline][:selection_id] = sha('stale selection')
    expect(custody.valid?(record: changed, kind: 'evaluation', snapshot: snapshot)).to be(false)
    changed = copy(evaluation)
    changed[:binding][:selected_baseline][:source_set_sha256] = sha('different source set')
    expect(custody.valid?(record: changed, kind: 'evaluation', snapshot: snapshot)).to be(false)
  end

  it 'rejects changed raw target or readonly evidence even when the requested reference matches' do
    changed = copy(evaluation)
    changed[:input_sources][target] = 'different target'
    expect(custody.valid?(record: changed, kind: 'evaluation', snapshot: snapshot)).to be(false)
    changed = copy(evaluation)
    changed[:evaluation][:stages][:specs][:evidence][:source_snapshot][:source_digests].delete(sibling)
    expect(custody.valid?(record: changed, kind: 'evaluation', snapshot: snapshot)).to be(false)
  end

  it 'requires the exact complete source map during live snapshot preparation' do
    expect(custody.sources_match?(sources: sources, snapshot: snapshot)).to be(true)
    expect(custody.sources_match?(sources: sources.except(sibling), snapshot: snapshot)).to be(false)
    expect(custody.sources_match?(sources: sources.merge('lib/extra.rb' => 'extra'), snapshot: snapshot)).to be(false)
    expect(custody.sources_match?(sources: sources.merge(sibling.to_sym => sources[sibling]), snapshot: snapshot)).to be(false)
  end

  it 'rejects an internally inconsistent reader State rather than trusting its reference alone' do
    changed = copy(snapshot)
    changed[:sources][sibling] = 'unbound bytes'
    expect(custody.metadata(snapshot: changed)).to be_nil
    expect(custody.valid?(record: evaluation, kind: 'evaluation', snapshot: nil)).to be(false)
  end

  it 'binds generation and verification metadata to the same authenticated parent projection' do
    parent = { request: binding[:request], selected_baseline: binding[:selected_baseline] }
    expect(custody.parent?(binding: binding, parent: parent)).to be(true)
    changed = copy(binding)
    changed[:selected_baseline][:authorities].delete(sibling)
    expect(custody.parent?(binding: changed, parent: parent)).to be(false)
  end

  it 'retains complete absence for earlier jobs and rejects unsolicited source-set metadata' do
    old = { request: { path: target } }
    expect(custody.binding?(binding: old, snapshot: nil)).to be(true)
    expect(custody.parent?(binding: old, parent: old)).to be(true)
    expect(custody.binding?(binding: old.merge(selected_baseline: {}), snapshot: nil)).to be(false)
  end
end
