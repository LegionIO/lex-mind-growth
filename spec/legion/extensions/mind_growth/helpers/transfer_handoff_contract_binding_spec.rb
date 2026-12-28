# frozen_string_literal: true

require 'digest/sha2'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/transfer_input'
require 'legion/extensions/mind_growth/helpers/transfer_worker'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

RSpec.describe 'transfer handoff contract A binding' do
  let(:attempt) { Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new }
  let(:worker_class) { Legion::Extensions::MindGrowth::Helpers::TransferWorker }
  let(:v1_a_path) { 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb' }
  let(:v1_b_path) { 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb' }
  let(:v3_a_path) { 'lib/legion/extensions/mind_growth/helpers/verification_request_input.rb' }
  let(:v3_b_path) { 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb' }
  let(:selected_reference) do
    { worker_id: 'unit-worker', generation_id: 'b' * 64, selection_id: 'c' * 64, manifest_sha256: 'd' * 64 }
  end
  let(:task_id) { 'a' * 64 }
  let(:task) do
    { source: "module T; end\n", path: 'source.rb', method: 'call', objective: 'Keep the method.',
      id: task_id, raw_source_sha256: sha("module T; end\n"),
      counts: { examples: 3, failures: 1 }, failed_checks: ['c.a'], retained_checks: ['c.b', 'c.c'] }
  end

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  def build_state(feature_set:, a_path:, b_path:, a_source:, b_source:)
    sources = { a_path => a_source, b_path => b_source }
    authorities = { a_path => { kind: 'verified', verification_id: 'e' * 64, scope_sha256: 'f' * 64,
                                provenance: { classification: 'generated' } },
                    b_path => { kind: 'baseline' } }
    values = { reference: selected_reference, feature_set: feature_set, sources: sources,
               source_digests: sources.transform_values { |bytes| sha(bytes) }, authorities: authorities }
    values.merge(source_set_sha256: Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(
      value: values.slice(:feature_set, :source_digests, :authorities)
    ))
  end

  def build_target(state:, b_path:)
    { request:           { path: b_path, selected_baseline: selected_reference },
      selected_baseline: state.except(:sources),
      limits:            { input_bytes: 4096 } }
  end

  def stub_adoption(state:)
    adoption = double('adoption')
    allow(adoption).to receive(:snapshot).and_return(state)
    allow(Legion::Extensions::MindGrowth::Helpers::LocalAdoption).to receive(:new).and_return(adoption)
  end

  # -- TransferInput#selected_practice contract binding --

  describe Legion::Extensions::MindGrowth::Helpers::TransferInput do
    let(:input) { described_class.new(root: '/tmp') }

    context 'with a v3 selection (mind_growth_context_v3)' do
      let(:v3_source) { "# v3 candidate context source\n" }
      let(:b_source) { "# baseline feedback source\n" }
      let(:state) { build_state(feature_set: 'mind_growth_context_v3', a_path: v3_a_path, b_path: v3_b_path, a_source: v3_source, b_source: b_source) }
      let(:target) { build_target(state: state, b_path: v3_b_path) }

      before { stub_adoption(state: state) }

      it 'resolves the v3 A target from the contract feature set' do
        practice = input.send(:selected_practice, target: target, current: true)
        expect(practice).not_to be_nil, 'selected_practice returned nil — the v3 A was not resolved'
        expect(practice[:a_path]).to eq(v3_a_path)
        expect(practice[:a_owner]).to eq('Legion::Extensions::MindGrowth::Helpers::VerificationRequestInput')
        expect(practice[:a_method]).to eq('prepare_verification_input')
        expect(practice[:source]).to eq(v3_source)
        expect(practice[:sha256]).to eq(sha(v3_source))
        expect(practice[:b_path]).to eq(v3_b_path)
      end
    end

    context 'with a v1 selection (mind_growth_context_v1)' do
      let(:v1_source) { "# v1 candidate context source\n" }
      let(:b_source) { "# baseline feedback source\n" }
      let(:state) { build_state(feature_set: 'mind_growth_context_v1', a_path: v1_a_path, b_path: v1_b_path, a_source: v1_source, b_source: b_source) }
      let(:target) { build_target(state: state, b_path: v1_b_path) }

      before { stub_adoption(state: state) }

      it 'keeps the v1 A target (canary_practice) for a v1 selection' do
        practice = input.send(:selected_practice, target: target, current: true)
        expect(practice).not_to be_nil, 'selected_practice returned nil — the v1 A was not resolved'
        expect(practice[:a_path]).to eq(v1_a_path)
        expect(practice[:a_owner]).to eq('Legion::Extensions::MindGrowth::Helpers::CanaryPractice')
        expect(practice[:a_method]).to eq('location_input')
        expect(practice[:source]).to eq(v1_source)
        expect(practice[:sha256]).to eq(sha(v1_source))
      end
    end
  end

  # -- TransferWorker staging + validation contract binding --

  describe Legion::Extensions::MindGrowth::Helpers::TransferWorker do
    let(:v3_source) { "# v3 context\n" }
    let(:b_source) { "# feedback\n" }
    let(:v3_practice) do
      { source: v3_source, sha256: sha(v3_source),
        a_path: v3_a_path, a_owner: 'Legion::Extensions::MindGrowth::Helpers::VerificationRequestInput',
        a_method: 'prepare_verification_input',
        b_path: v3_b_path, b_owner: 'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback',
        b_method: 'feedback_input' }
    end
    let(:v1_practice) do
      { source: "# v1 context\n", sha256: sha("# v1 context\n") }
    end

    context 'with v3 practice' do
      let(:worker) { described_class.new(practice: v3_practice, task: task, input_bytes: 4096) }

      it 'stages the v3 A as the target, not canary_practice' do
        Dir.mktmpdir('v3-staging') do |dir|
          worker.send(:source_snapshot, source: b_source).stage(dir: dir, code: v3_source)
          expect(File.exist?(File.join(dir, v3_a_path))).to be(true), 'v3 A not staged at verification_request_input.rb'
          expect(File.exist?(File.join(dir, v1_a_path))).to be(false), 'v1 A staged when it should not be'
          expect(File.exist?(File.join(dir, v3_b_path))).to be(true), 'B not staged at revision_feedback.rb'
        end
      end

      it 'accepts a mechanism bound to the v3 A identity' do
        impl_sha = sha(b_source)
        input_str = '{"retained_checks":["c.b","c.c"]}'
        input_sha = sha(input_str)
        expected_feedback = task.slice(:counts, :failed_checks, :retained_checks).merge(
          source: 'independent_execution', parent: { kind: 'comparison_baseline', id: task_id }
        )
        mechanism = {
          pid: 999, implementation_sha256: impl_sha, input_sha256: input_sha,
          prepare_verification_input: {
            owner: 'Legion::Extensions::MindGrowth::Helpers::VerificationRequestInput',
            method: 'prepare_verification_input',
            path: "/staged/#{v3_a_path}", sha256: sha(v3_source), output_sha256: input_sha, line: 1
          },
          feedback_input: {
            owner: 'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback',
            method: 'feedback_input',
            path: "/staged/#{v3_b_path}", sha256: impl_sha, output_sha256: input_sha,
            feedback_digest: task_id, direct_grade: task_id,
            feedback: expected_feedback, external_feedback: expected_feedback,
            parent: { comparison_baseline: task_id, failed_checks: task[:failed_checks] },
            scope: { objective: task[:objective], location: { path: task[:path] } }
          }
        }
        expect(worker.valid?(mechanism: mechanism, input_sha256: input_sha, implementation_sha256: impl_sha)).to be(true)
      end

      it 'rejects a mechanism that uses the v1 A identity' do
        impl_sha = sha(b_source)
        input_sha = sha('input')
        mechanism = {
          pid: 999, implementation_sha256: impl_sha, input_sha256: input_sha,
          location_input: {
            owner: 'Legion::Extensions::MindGrowth::Helpers::CanaryPractice',
            method: 'location_input',
            path: "/staged/#{v1_a_path}", sha256: sha(v3_source), output_sha256: input_sha
          },
          feedback_input: {
            owner: 'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback',
            method: 'feedback_input',
            path: "/staged/#{v3_b_path}", sha256: impl_sha, output_sha256: input_sha,
            feedback_digest: task_id, direct_grade: task_id
          }
        }
        expect(worker.valid?(mechanism: mechanism, input_sha256: input_sha, implementation_sha256: impl_sha)).to be(false)
      end
    end

    context 'with v1 practice (default)' do
      let(:worker) { described_class.new(practice: v1_practice, task: task, input_bytes: 4096) }

      it 'stages the v1 A as the target' do
        Dir.mktmpdir('v1-staging') do |dir|
          worker.send(:source_snapshot, source: b_source).stage(dir: dir, code: v1_practice[:source])
          expect(File.exist?(File.join(dir, v1_a_path))).to be(true), 'v1 A not staged at canary_practice.rb'
          expect(File.exist?(File.join(dir, v3_a_path))).to be(false), 'v3 A staged when it should not be'
        end
      end
    end
  end
end
