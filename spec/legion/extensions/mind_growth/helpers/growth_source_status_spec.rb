# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/growth_source_status'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::GrowthSourceStatus do
  subject(:status) { described_class.new.capture }

  let(:namespace) { Legion::Extensions::MindGrowth::Helpers }
  let(:practice) { 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb' }
  let(:feedback) { 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb' }

  before { allow(namespace::LocalAdoption).to receive(:loaded).and_return(nil) }

  it 'reports the real post-bind original methods even when startup selection was disabled' do
    expect(status).to include(pid: Process.pid, status: :baseline, adoption: nil)
    expect(status[:methods].keys).to contain_exactly(practice, feedback)
    { practice => ['location_input', namespace::CanaryPractice], feedback => ['feedback_input', namespace::RevisionFeedback] }.each do |feature, (name, owner)|
      actual = status[:methods].fetch(feature)
      expected = File.realpath(File.expand_path("../../../../../#{feature}", __dir__))
      expect(actual).to include(method: name, owner: owner.name, path: expected, sha256: Digest::SHA256.file(expected).hexdigest)
      expect(actual[:line]).to be_positive
    end
    expect(status).not_to have_key(:invoked)
  end

  it 'keeps actual binding identity separate from a boot receipt and excludes source bodies' do
    receipt = { loaded: true, status: :loaded, generation_id: 'a' * 64, selection_id: 'b' * 64,
                worker_id: 'worker', feature_set: 'practice_feedback', source_set_sha256: 'c' * 64,
                source_digests: { practice => 'd' * 64 },
                loaded_sources: { practice => { owner: 'WRONG_OWNER', path: '/wrong', sha256: 'e' * 64 } },
                sources: { practice => 'PRIVATE_SOURCE_BODY' }, invoked: true }
    allow(namespace::LocalAdoption).to receive(:loaded).and_return(receipt)
    expect(status).to include(status: :bound, pid: Process.pid)
    expect(status[:adoption]).to include(generation_id: 'a' * 64, selection_id: 'b' * 64, worker_id: 'worker')
    expect(status[:methods][practice][:owner]).to eq(namespace::CanaryPractice.name)
    expect(status[:methods][practice][:path]).not_to eq('/wrong')
    expect(status.inspect).not_to include('PRIVATE_SOURCE_BODY', 'WRONG_OWNER')
    expect(status[:adoption]).not_to have_key(:invoked)
    status[:adoption][:source_digests][practice] = 'changed'
    expect(receipt[:source_digests][practice]).to eq('d' * 64)
  end

  it 'reports unbound code without requiring an absent or autoloaded Canary' do
    hide_const('Legion::Extensions::MindGrowth::Helpers::Canary')
    namespace.autoload(:Canary, '/must-not-be-required-by-status.rb')
    expect(status).to include(pid: Process.pid, status: :unbound, methods: {}, adoption: nil)
    expect(namespace.autoload?(:Canary, false)).to eq('/must-not-be-required-by-status.rb')
  end

  it 'resolves registered features for a known feature set and holds unknown' do
    v3 = described_class.new.capture(feature_set: 'mind_growth_context_v3')
    expect(v3[:methods].keys).to include('lib/legion/extensions/mind_growth/helpers/revision_feedback.rb')
    expect(v3[:status]).to eq(:unbound).or eq(:baseline)

    held = described_class.new.capture(feature_set: 'nonexistent_set')
    expect(held).to include(status: :held, reason: :unknown_feature_set, methods: {})
  end
end
