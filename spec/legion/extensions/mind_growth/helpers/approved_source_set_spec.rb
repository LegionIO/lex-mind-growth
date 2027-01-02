# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet do
  let(:feature_set) { 'mind_growth_context_v1' }
  let(:features) { described_class.features(feature_set: feature_set) }
  let(:sources) do
    features.to_h { |name, item| [item.fetch(:path), "module SourceSet#{name.capitalize}; VALUE = :original; end\n"] }
  end
  let(:scopes) { { context: sha('context operator scope'), feedback: sha('feedback operator scope') } }
  let(:records) { {} }
  # Only the authenticated-reader boundary is doubled. These synthetic records
  # confer no runtime approval, model judgment, or activation authority.
  let(:authority) { instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification) }
  let(:set) { described_class.new(feature_set: feature_set, source_scopes: scopes, authority: authority) }
  let(:baseline) { set.baseline(sources: sources) }

  before { allow(authority).to receive(:verified) { |verification_id:| records[verification_id] } }

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  def reference(label)
    { worker_id: 'source-set-worker', generation_id: sha("generation #{label}"),
      selection_id: sha("selection #{label}"), manifest_sha256: sha("manifest #{label}") }
  end

  def metadata(state)
    state.slice(:reference, :feature_set, :source_set_sha256, :source_digests, :authorities)
  end

  def native_record(feature:, base:, id: sha('independent verification'), candidate: nil)
    path = features.fetch(feature.to_s).fetch(:path)
    before = base.fetch(:sources).fetch(path)
    candidate ||= before.sub(':original', ':candidate')
    binding = {
      request: { mode: 'baseline', source_layout: 'canonical', path: path, scope_sha256: scopes.fetch(feature.to_sym) },
      source_digests: { path => sha(before) }, before_digests: { path => sha(before) }, candidate_digests: { path => sha(candidate) },
      source_snapshot: { target_path: path, raw_target_sha256: sha(before), raw_target_bytes: before.bytesize,
                         source_digests: base.fetch(:source_digests), setup_sha256: sha('separate setup') },
      candidate_id: sha("candidate #{id}"),
      admission: { generation_id: sha("producer #{id}"), parent: { kind: 'evaluation', id: sha("parent #{id}") },
                   artifact_sha256: sha("artifact #{id}") }
    }
    if base[:reference]
      binding[:selected_baseline] = metadata(base)
      binding[:request][:selected_baseline] = base[:reference]
    end
    { verification_id: id, classification: 'model_generated_repair', qualified: true, approved: true,
      binding: binding, before_sources: { path => before }, candidate_sources: { path => candidate },
      execution_custody: { passed: true }, approval: { passed: true }, candidate: { passed: true, verdict: 'approve' } }
  end

  def transition(base:, feature:, label: feature.to_s)
    id = sha("verified #{label}")
    records[id] = native_record(feature: feature, base: base, id: id)
    draft = set.compose(base: base, verification_id: id)
    state = set.verify(manifest: draft.fetch(:manifest), sources: draft.fetch(:sources), base: base)
    [draft, state, id]
  end

  def expect_rejected_record
    id = sha('independent verification')
    record = native_record(feature: :context, base: baseline, id: id)
    yield record
    records[id] = record
    expect { set.compose(base: baseline, verification_id: id) }.to raise_error(described_class::Rejected)
  end

  it 'creates a canonical baseline without implying approval' do
    expect(baseline.keys.sort).to eq(%i[authorities feature_set reference source_digests source_set_sha256 sources])
    expect(baseline[:reference]).to be_nil
    expect(baseline[:sources]).to eq(sources)
    expect(baseline[:source_digests]).to eq(sources.transform_values { |bytes| sha(bytes) })
    expect(baseline[:authorities]).to eq(sources.transform_values { { kind: 'baseline' } })
    expect(authority).not_to have_received(:verified)
  end

  context 'with independently qualified managed source data' do
    let(:id) { sha('managed verification') }
    let(:path) { features.fetch('context').fetch(:path) }
    let(:candidate) { sources.fetch(path).sub(':original', ':managed') }
    let(:managed) do
      record = native_record(feature: :context, base: baseline, id: id, candidate: candidate)
      record.delete(:approved)
      record.delete(:approval)
      record.merge!(schema_version: 2, record_kind: 'managed_qualification', classification: 'managed_assessment',
                    assessment: { reference: 'assessment-fixture', digest: sha('assessment'), artifact: { source_set_digest: sha('exec source vector') } },
                    source_material: { before: sources, after: sources.merge(path => candidate),
                                       implementation: { manifest: { source_set_digest: sha('exec source vector') }, runtime: { adapter: 'ruby' } } })
      record[:binding].merge!(project_ref: 'project-fixture', request_ref: 'request-fixture', request_revision: 1,
                              request_digest: sha('original immutable request'), scope_ref: 'scope-fixture')
      record[:binding][:request][:scope_sha256] = record[:binding][:request_digest]
      record
    end

    before { records[id] = managed }

    it 'composes exact source bytes and native implementation evidence without inventing release approval' do
      draft = set.compose(base: baseline, verification_id: id)
      restored = set.verify(manifest: draft[:manifest], sources: draft[:sources], base: baseline)

      expect(restored[:sources]).to eq(sources.merge(path => candidate))
      expect(draft[:manifest]).to include(schema_version: 2, execution_descriptor: described_class.canonical(managed[:source_material][:implementation]))
      expect(draft[:manifest][:original_request]).to include('project_ref' => 'project-fixture', 'request_revision' => 1)
      expect(managed).not_to have_key(:approved)
      expect(restored[:authorities][path][:provenance]).to include(classification: 'managed_assessment')
    end

    it 'refuses an independently qualified candidate against changed parent bytes' do
      other = set.baseline(sources: sources.transform_values { |bytes| "#{bytes}# intervening edit\n" })

      expect { set.compose(base: other, verification_id: id) }.to raise_error(described_class::Rejected, /parent source vector/)
    end

    it 'refuses a changed readonly sibling and a changed execution descriptor on replay' do
      draft = set.compose(base: baseline, verification_id: id)
      changed = Marshal.load(Marshal.dump(draft[:manifest]))
      changed[:execution_descriptor]['runtime']['adapter'] = 'python'
      expect { set.verify(manifest: changed, sources: draft[:sources], base: baseline) }.to raise_error(described_class::Rejected)
      sibling = features.fetch('feedback').fetch(:path)
      managed[:source_material][:after] = sources.merge(path => candidate, sibling => 'unqualified sibling')

      expect { set.compose(base: baseline, verification_id: id) }.to raise_error(described_class::Rejected, /parent source vector/)
    end
  end

  it 'composes one registered source from the native target-only record and pinned readonly sibling' do
    draft, state, id = transition(base: baseline, feature: :context)
    path = features.fetch('context').fetch(:path)
    sibling = features.fetch('feedback').fetch(:path)
    expect(records[id][:binding][:source_digests].keys).to eq([path])
    expect(records[id][:candidate_sources].keys).to eq([path])
    expect(draft[:manifest].dig(:transition, :feature)).to eq('context')
    expect(state[:sources].fetch(path)).to eq(records[id][:candidate_sources].fetch(path))
    expect(state[:sources].fetch(sibling)).to eq(sources.fetch(sibling))
    expect(state[:authorities].fetch(path)).to include(kind: 'verified', verification_id: id, scope_sha256: scopes[:context])
    expected = { classification: 'model_generated_repair' }.merge(records[id][:binding][:admission])
    expect(state[:authorities].fetch(path)[:provenance]).to eq(expected)
    expect(state[:authorities].fetch(sibling)).to eq(kind: 'baseline')
    expect(state[:source_set_sha256]).not_to eq(baseline[:source_set_sha256])
  end

  %i[context feedback].each do |first|
    it "preserves approved #{first} while independently approving the other registered source" do
      _, first_state, = transition(base: baseline, feature: first)
      selected = set.with_reference(state: first_state, reference: reference(first))
      other = first == :context ? :feedback : :context
      draft, mixed, id = transition(base: selected, feature: other, label: "#{first} then #{other}")
      kept = features.fetch(first.to_s).fetch(:path)
      changed = features.fetch(other.to_s).fetch(:path)
      expect(mixed[:sources].fetch(kept)).to eq(selected[:sources].fetch(kept))
      expect(mixed[:authorities].fetch(kept)).to eq(selected[:authorities].fetch(kept))
      expect(mixed[:sources].fetch(changed)).to eq(records[id][:candidate_sources].fetch(changed))
      expect(mixed[:authorities].values).to all(include(kind: 'verified'))
      expect(draft[:manifest].dig(:transition, :parent_reference)).to eq(selected[:reference])
      expect(draft[:manifest].dig(:transition, :parent_source_set_sha256)).to eq(selected[:source_set_sha256])
      expect(selected[:sources].fetch(changed)).to eq(sources.fetch(changed))
    end
  end

  it 'replays an immutable manifest and refuses a different selected parent reference' do
    _, first, = transition(base: baseline, feature: :context)
    selected = set.with_reference(state: first, reference: reference('first'))
    draft, state, = transition(base: selected, feature: :feedback)
    expect(set.verify(manifest: draft[:manifest], sources: draft[:sources], base: selected)).to eq(state)
    other = set.with_reference(state: first, reference: reference('different selection'))
    expect { set.verify(manifest: draft[:manifest], sources: draft[:sources], base: other) }.to raise_error(described_class::Rejected)
  end

  it 'rejects scope drift instead of borrowing the other feature approval' do
    expect_rejected_record { |record| record[:binding][:request][:scope_sha256] = scopes[:feedback] }
    expect_rejected_record { |record| record[:binding][:request].delete(:scope_sha256) }
  end

  it 'rejects missing authority and nonpromotable classifications truthfully' do
    expect { set.compose(base: baseline, verification_id: sha('missing authority')) }.to raise_error(described_class::Rejected)
    %w[behavioral_revision assisted_mechanics_only].each do |classification|
      expect_rejected_record { |record| record[:classification] = classification }
    end
    %i[qualified approved].each { |field| expect_rejected_record { |record| record[field] = false } }
  end

  it 'requires a separate feedback scope pin' do
    expect do
      ungranted = described_class.new(feature_set: feature_set, source_scopes: scopes.except(:feedback), authority: authority)
      id = sha('feedback without grant')
      records[id] = native_record(feature: :feedback, base: baseline, id: id)
      ungranted.compose(base: baseline, verification_id: id)
    end.to raise_error(described_class::Rejected)
  end

  it 'rejects missing, extra and multiple candidate sources' do
    expect_rejected_record { |record| record[:candidate_sources] = {} }
    expect_rejected_record { |record| record[:candidate_sources]['lib/unregistered.rb'] = 'unregistered bytes' }
    expect_rejected_record do |record|
      sibling = features.fetch('feedback').fetch(:path)
      record[:candidate_sources][sibling] = sources.fetch(sibling).sub(':original', ':second_change')
      record[:binding][:candidate_digests][sibling] = sha(record[:candidate_sources][sibling])
    end
  end

  it 'rejects raw bytes, candidate digests and origin digests that disagree' do
    expect_rejected_record { |record| record[:candidate_sources].transform_values! { |bytes| "#{bytes}# drift\n" } }
    expect_rejected_record { |record| record[:binding][:candidate_digests].transform_values! { sha('different code') } }
    expect_rejected_record { |record| record[:binding][:source_digests].transform_values! { sha('different origin') } }
  end

  it 'rejects missing or changed readonly siblings and manifest source substitution' do
    expect_rejected_record do |record|
      path = features.fetch('feedback').fetch(:path)
      snapshot = record[:binding][:source_snapshot]
      record[:binding][:source_snapshot] = snapshot.merge(source_digests: baseline[:source_digests].merge(path => sha('drift')))
    end
    expect_rejected_record { |record| record[:binding].delete(:source_snapshot) }
    draft, = transition(base: baseline, feature: :context)
    changed = draft[:sources].merge(features.fetch('feedback').fetch(:path) => 'different sibling')
    expect { set.verify(manifest: draft[:manifest], sources: changed, base: baseline) }.to raise_error(described_class::Rejected)
  end

  it 'rejects symbol and string aliases in source, scope and candidate maps' do
    path = features.fetch('context').fetch(:path)
    expect { set.baseline(sources: sources.merge(path.to_sym => sources.fetch(path))) }.to raise_error(described_class::Rejected)
    expect do
      described_class.new(feature_set: feature_set, source_scopes: scopes.merge('context' => scopes[:context]), authority: authority)
    end.to raise_error(described_class::Rejected)
    expect_rejected_record { |record| record[:candidate_sources][path.to_sym] = record[:candidate_sources].fetch(path) }
    expect_rejected_record { |record| record[:binding][:candidate_digests][path.to_sym] = record[:binding][:candidate_digests].fetch(path) }
  end

  it 'rejects metadata digest corruption, raw base drift and additional state fields' do
    tampered = Marshal.load(Marshal.dump(baseline))
    tampered[:source_set_sha256] = sha('unrelated source set')
    expect { set.with_reference(state: tampered, reference: reference('bad digest')) }.to raise_error(described_class::Rejected)
    path = features.fetch('context').fetch(:path)
    tampered = Marshal.load(Marshal.dump(baseline))
    tampered[:sources][path] = 'different raw base'
    expect { set.with_reference(state: tampered, reference: reference('raw drift')) }.to raise_error(described_class::Rejected)
    expect { set.with_reference(state: baseline.merge(unregistered: true), reference: reference('extra')) }.to raise_error(described_class::Rejected)
  end

  it 'requires the exact four-field reference and valid identities' do
    [reference('extra').merge(path: '/caller/chosen'), reference('missing').except(:selection_id),
     reference('wrong').merge(generation_id: 'invalid'), reference('worker').merge(worker_id: '../outside')].each do |invalid|
      expect { set.with_reference(state: baseline, reference: invalid) }.to raise_error(described_class::Rejected)
    end
  end

  it 'deep-freezes states and references without mutating caller sources' do
    originals = Marshal.dump(sources)
    _, first, = transition(base: baseline, feature: :context)
    selected = set.with_reference(state: first, reference: reference('immutable'))
    path = features.fetch('context').fetch(:path)
    expect { selected[:sources][path].replace('overwrite') }.to raise_error(FrozenError)
    expect { selected[:authorities][path][:provenance][:parent][:id].replace('overwrite') }.to raise_error(FrozenError)
    expect { selected[:reference][:worker_id].replace('overwrite') }.to raise_error(FrozenError)
    expect { selected[:source_digests]['lib/extra.rb'] = sha('extra') }.to raise_error(FrozenError)
    expect(Marshal.dump(sources)).to eq(originals)
  end

  it 'rejects stale inherited authority before composing another source' do
    _, first, id = transition(base: baseline, feature: :context)
    selected = set.with_reference(state: first, reference: reference('stale'))
    records.delete(id)
    expect do
      set.compose(base: selected, verification_id: sha('next verification'))
    end.to raise_error(described_class::Rejected)
  end

  it 'preserves a retained parent authority while a distinct contract approves the next edit' do
    _, first, = transition(base: baseline, feature: :context)
    parent = set.with_reference(state: first, reference: reference('retained parent'))
    next_scopes = { context: sha('next context scope'), feedback: sha('next feedback scope') }
    next_set = described_class.new(feature_set: feature_set, source_scopes: next_scopes, authority: authority)
    id = sha('next contract feedback approval')
    records[id] = native_record(feature: :feedback, base: parent, id: id)
    records[id][:binding][:request][:scope_sha256] = next_scopes[:feedback]

    draft = next_set.compose(base: parent, verification_id: id)
    child = next_set.verify(manifest: draft[:manifest], sources: draft[:sources], base: parent)
    retained_path = features.fetch('context').fetch(:path)
    changed_path = features.fetch('feedback').fetch(:path)
    expect(child[:authorities][retained_path]).to eq(parent[:authorities][retained_path])
    expect(child[:sources][retained_path]).to eq(parent[:sources][retained_path])
    expect(child[:authorities][changed_path]).to include(verification_id: id, scope_sha256: next_scopes[:feedback])
    expect(child[:sources][changed_path]).to eq(records[id][:candidate_sources][changed_path])
    expect(draft[:manifest][:transition][:parent_reference]).to eq(parent[:reference])
  end

  it 'does not let inherited approval authorize a new edit under an obsolete contract scope' do
    _, first, = transition(base: baseline, feature: :context)
    parent = set.with_reference(state: first, reference: reference('old contract parent'))
    next_set = described_class.new(feature_set: feature_set,
                                   source_scopes: scopes.merge(feedback: sha('new feedback scope')), authority: authority)
    id = sha('new edit with old scope')
    records[id] = native_record(feature: :feedback, base: parent, id: id)

    expect { next_set.compose(base: parent, verification_id: id) }.to raise_error(described_class::Rejected, 'scope mismatch')
  end

  it 'rejects an inherited approval whose authenticated scope no longer matches its descriptor' do
    _, first, id = transition(base: baseline, feature: :context)
    parent = set.with_reference(state: first, reference: reference('original scope'))
    records[id][:binding][:request][:scope_sha256] = sha('substituted original scope')

    expect { set.with_reference(state: parent, reference: parent[:reference]) }
      .to raise_error(described_class::Rejected, 'inherited authority mismatch')
  end

  it 'rejects unknown feature sets before consuming authority' do
    expect { described_class.new(feature_set: 'unknown', source_scopes: scopes, authority: authority) }.to raise_error(described_class::Rejected)
    expect(authority).not_to have_received(:verified)
  end

  describe 'factory cross-gem feature set registration' do
    it 'resolves factory_context_v1 with the correct owner, method and paths' do
      factory = described_class.features(feature_set: 'factory_context_v1')
      expect(factory.keys).to contain_exactly('context', 'feedback')
      expect(factory['context']).to include(
        owner: 'Legion::Extensions::Factory::Runners::Factory', method: 'run_pipeline',
        path: 'lib/legion/extensions/factory/runners/factory.rb'
      )
      expect(factory['feedback']).to include(
        owner: 'Legion::Extensions::Factory::Helpers::QualityGate', method: 'measure',
        path: 'lib/legion/extensions/factory/helpers/quality_gate.rb'
      )
    end

    it 'preserves the v1, v2 and v3 mind_growth tuples byte-for-byte' do
      expected = {
        'mind_growth_context_v1' => {
          'context'  => { path: 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb',
                         owner: 'Legion::Extensions::MindGrowth::Helpers::CanaryPractice', method: 'location_input' },
          'feedback' => { path: 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb',
                          owner: 'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback', method: 'feedback_input' }
        },
        'mind_growth_context_v2' => {
          'context'  => { path: 'lib/legion/extensions/mind_growth/runners/governance.rb',
                          owner: 'Legion::Extensions::MindGrowth::Runners::Governance', method: 'governance_stats' },
          'feedback' => { path: 'lib/legion/extensions/mind_growth/helpers/proposal_store.rb',
                          owner: 'Legion::Extensions::MindGrowth::Helpers::ProposalStore', method: 'stats' }
        },
        'mind_growth_context_v3' => {
          'context'  => { path: 'lib/legion/extensions/mind_growth/helpers/verification_request_input.rb',
                          owner: 'Legion::Extensions::MindGrowth::Helpers::VerificationRequestInput', method: 'prepare_verification_input' },
          'feedback' => { path: 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb',
                          owner: 'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback', method: 'feedback_input' }
        }
      }
      expected.each do |name, roles|
        actual = described_class.features(feature_set: name)
        roles.each do |role, tuple|
          expect(actual[role].slice(:path, :owner, :method)).to eq(tuple),
                                                                "#{name}/#{role} tuple drift"
        end
      end
    end

    it 'resolves source_root for the factory checkout and falls back for mind_growth' do
      factory_root = described_class.source_root(feature_set: 'factory_context_v1', fallback: nil)
      expect(factory_root).to be_a(String)
      expect(File.directory?(factory_root)).to be(true)
      expect(File.file?(File.join(factory_root, 'lib/legion/extensions/factory/runners/factory.rb'))).to be(true)

      mind_root = described_class.source_root(feature_set: 'mind_growth_context_v1', fallback: '/fallback')
      expect(mind_root).to eq('/fallback')
    end

    it 'raises Rejected when no companion checkout or installed gem provides the source root' do
      allow(Gem).to receive(:loaded_specs).and_return(Gem.loaded_specs.except('lex-factory'))
      Dir.mktmpdir('no-factory-') do |tmp|
        stub_const("#{described_class}::PROJECT_ROOT", tmp)
        expect { described_class.source_root(feature_set: 'factory_context_v1', fallback: nil) }
          .to raise_error(described_class::Rejected, /unresolvable source root/)
      end
    end

    it 'raises Rejected when the checkout directory exists without a gemspec' do
      allow(Gem).to receive(:loaded_specs).and_return(Gem.loaded_specs.except('lex-factory'))
      Dir.mktmpdir('no-gemspec-') do |tmp|
        ci_deps = File.join(tmp, '.ci-dependencies', 'lex-factory')
        FileUtils.mkdir_p(ci_deps)
        stub_const("#{described_class}::PROJECT_ROOT", tmp)
        expect { described_class.source_root(feature_set: 'factory_context_v1', fallback: nil) }
          .to raise_error(described_class::Rejected, /unresolvable source root/)
      end
    end

    it 'verifies every registered feature file under the resolved companion root' do
      factory_root = described_class.source_root(feature_set: 'factory_context_v1', fallback: nil)
      described_class.features(feature_set: 'factory_context_v1').each_value do |feature|
        full = File.join(factory_root, feature[:path])
        expect(File.file?(full)).to be(true), "missing registered source #{feature[:path]}"
      end
      expect(File.file?(File.join(factory_root, 'lex-factory.gemspec'))).to be(true)
    end
  end
end
