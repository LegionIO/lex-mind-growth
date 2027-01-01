# frozen_string_literal: true

# Permanent regression: given a v3 enrollment (trial_id growth-v3-e9e0f4fc71247d6d),
# the effective job MUST have the v3 contract's A/B lines and case pins —
# NOT the v1 hardcodes.  This catches a v1-renamed v3 before any scored launch.

require 'tmpdir'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

RSpec.describe 'v3 enrollment effective job regression' do
  let(:helpers) { Legion::Extensions::MindGrowth::Helpers }
  let(:enrollment_class) { helpers::SuccessorEnrollment }
  let(:v3_trial_id) { 'growth-v3-e9e0f4fc71247d6d' }
  let(:v1_flat_trial_id) { 'v1-flat-enrollment' }

  around do |example|
    Dir.mktmpdir('v3-enrollment-regression', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      example.run
    end
  end

  def build_enrollment(trial_id:, transfer_data_root: nil)
    route = { provider: 'vllm', instance: 'helios-0001', model: 'gemma-4-31b-it' }
    enrollment = { trial_id: trial_id, route: route }
    enrollment[:transfer_data_root] = transfer_data_root if transfer_data_root
    configured = {
      enabled:            true,
      autonomous_build:   true,
      base_path:          @root,
      local_adoption:     { enabled: true, worker_id: 'test-worker', mode: 'verified_scope' },
      local_verification: { enabled: true, enrollment: enrollment, repair: {} },
      canary_limits:      { output_tokens: 65_536 }
    }
    defaults = Legion::Extensions::MindGrowth.default_settings
    enrollment_class.new.build(configured: configured, defaults: defaults)
  end

  context 'with v3 trial_id growth-v3-e9e0f4fc71247d6d' do
    it 'derives the A job from the v3 package with A at L257 and v3 feature set' do
      transfer_data_root = File.join(@root, 'sealed')
      FileUtils.mkdir_p(transfer_data_root)
      %w[c77 c83 c91].each do |cid|
        # Create dummy sealed data files for the v3 cases
        File.binwrite(File.join(transfer_data_root, "#{cid}.json"), '{}')
      end

      enrolled = build_enrollment(trial_id: v3_trial_id, transfer_data_root: transfer_data_root)
      expect(enrolled[:local_adoption][:feature_set]).to eq('mind_growth_context_v3')

      # A job: the context role targets verification_request_input.rb
      a_job = enrolled.dig(:local_verification, :enrollment, :job)
      a_request = a_job.dig(:local_verification, :request)
      v3_context_path = helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v3').fetch('context')[:path]
      expect(a_request[:path]).to eq(v3_context_path)

      # A repair scope statements must include L257 (NOT v1's L110)
      a_scope = a_job.dig(:local_verification, :repair, :scope)
      a_lines = a_scope[:statements].map { |s| s[:line] }
      expect(a_lines).to include(257)
      expect(a_lines).not_to include(110)

      # B (successor) must target revision_feedback.rb with L215 (NOT v1's L201/L202)
      successor = enrolled.dig(:local_verification, :successor)
      b_request = successor[:request]
      v3_feedback_path = helpers::ApprovedSourceSet.features(feature_set: 'mind_growth_context_v3').fetch('feedback')[:path]
      expect(b_request[:path]).to eq(v3_feedback_path)

      b_scope = successor[:repair][:scope]
      b_lines = b_scope[:statements].map { |s| s[:line] }
      expect(b_lines).to include(215)
      expect(b_lines).not_to include(201)
      expect(b_lines).not_to include(202)

      # Cases must be v3's c77/c83/c91 (NOT v1's c07/c19/c31)
      case_ids = successor[:cases].map { |c| c[:case_id] }
      expect(case_ids).to eq(%w[c77 c83 c91])
      expect(case_ids).not_to include('c07', 'c19', 'c31')
    end
  end

  context 'with a v1-style trial_id (no matching package directory)' do
    it 'resolves the v1 flat manifest and feature set, not v3' do
      enrollment = enrollment_class.new
      resolved = enrollment.send(:resolve_package, trial_id: v1_flat_trial_id)
      expect(resolved[:feature_set]).to eq('mind_growth_context_v1')
      expect(resolved[:manifest][:schema_version]).to eq(1)
      # The v1 flat manifest does NOT have v3 case IDs
      case_ids = resolved[:manifest][:cases].map { |c| c[:case_id] }
      expect(case_ids).to eq(%w[c07 c19 c31])
      expect(case_ids).not_to include('c77', 'c83', 'c91')
    end
  end

  it 'resolves the v3 package when trial_id matches and falls back to v1 otherwise' do
    enrollment = enrollment_class.new
    v3 = enrollment.send(:resolve_package, trial_id: v3_trial_id)
    v1 = enrollment.send(:resolve_package, trial_id: 'nonexistent-trial')

    expect(v3[:feature_set]).to eq('mind_growth_context_v3')
    expect(v3[:manifest][:trial_id]).to eq(v3_trial_id)

    expect(v1[:feature_set]).to eq('mind_growth_context_v1')
    expect(v1[:manifest][:schema_version]).to eq(1)
  end
end
