# frozen_string_literal: true

require 'tmpdir'

RSpec.describe 'native Growth enrollment' do
  enrollment_file = ENV.fetch('LEGION_GROWTH_ENROLLMENT_FILE', nil)

  it 'does not accept an approving verdict on another route or a truncated review' do
    enrollment = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment
    route = { provider: 'vllm', instance: 'local', model: 'review' }
    metadata = { request_id: 'review-request', routing: route, stop: { reason: 'end_turn' }, tokens: { output: 150 },
                 output_limit: { requested_max_tokens: 2048, effective_max_tokens: 2048 } }
    review = { passed: true, recommendation: 'approve', metadata: metadata }
    expect(enrollment.review_observed?(review: review, route: route, limit: 2048)).to be(true)
    metadata[:routing] = route.merge(instance: 'fallback')
    expect(enrollment.review_observed?(review: review, route: route, limit: 2048)).to be(false)
    metadata[:routing] = route
    metadata[:stop] = { reason: 'max_tokens' }
    expect(enrollment.review_observed?(review: review, route: route, limit: 2048)).to be(false)
  end

  it 'accepts positive pinned output limits for generation and review' do
    enrollment = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment
    route = { provider: 'vllm', instance: 'local', model: 'review' }
    validation = { run_specs: true, llm_review: true, review_k: 1,
                   review_models: [route.merge(maximum_attempts: 1, max_tokens: 65_536)] }

    expect(enrollment.review_pinned?(validation: validation, route: route, limit: 65_536)).to be(true)
    lower_validation = validation.merge(review_models: [route.merge(maximum_attempts: 1, max_tokens: 2_048)])
    expect(enrollment.review_pinned?(validation: lower_validation, route: route, limit: 2_048)).to be(true)
    expect(enrollment.review_pinned?(validation: validation, route: route, limit: 0)).to be(false)
  end

  if enrollment_file
    it 'records the frozen A baseline and prepares one bounded repair input without generation' do
      profile = Legion::JSON.load(File.read(enrollment_file))
      configured = profile.fetch(:extensions).fetch(:mind_growth)
      validation = profile.fetch(:codegen).fetch(:self_generate).fetch(:validation)

      Dir.mktmpdir('growth-enrollment') do |workspace|
        defaults = Legion::Extensions::MindGrowth.default_settings
        enrolled = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.new.build(
          configured: configured, defaults: defaults
        )
        enrolled[:base_path] = workspace
        enrolled[:canary_limits] = enrolled[:canary_limits].merge(max_revisions: 1, output_tokens: 2048)
        job = enrolled.dig(:local_verification, :enrollment, :job)
        route = enrolled.dig(:local_verification, :enrollment, :route)
        expect(Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.review_pinned?(
                 validation: validation, route: route, limit: 2048
               )).to be(true)
        successor = enrolled.dig(:local_verification, :successor)
        expect(Legion::Extensions::MindGrowth::Helpers::SelectedGrowthRequest.new.successor(policy: successor, loaded: nil))
          .to include(success: false, reason: :selected_source_not_loaded)

        Legion::Settings.with_overlay(
          extensions: { mind_growth: enrolled },
          codegen:    { self_generate: { validation: validation } }
        ) do
          result = Legion::Extensions::MindGrowth::Runners::Orchestrator.run_growth_cycle
          records = Dir[File.join(workspace, 'evaluation-record-*.json')]
          record = (Legion::JSON.load(File.read(records.first)) if records.one?)
          native_detail = {
            result:       result,
            record_paths: records,
            counts:       record&.dig(:counts),
            stage:        record&.dig(:evaluation, :stages, :specs)
          }

          expect(result[:success]).to be(true), "native enrollment result: #{native_detail.inspect}"
          expect(result.dig(:verification, :status).to_s).to eq('baseline_recorded')
          expect(result.dig(:verification, :assessment_status).to_sym).to eq(:failed)

          expect(records.size).to eq(1)
          expect(record[:counts]).to include(examples: 12, failures: 4, pending: 0)
          expect(record.dig(:evaluation, :stages, :specs)).to include(passed: false, exit_code: 1)
          expect(record.dig(:evaluation, :stages, :specs, :evidence, :counts)).to include(passed: 8, failures: 4)
          expect(Dir[File.join(workspace, 'repair-*.json')]).to be_empty

          parent = { kind: 'evaluation', id: result.dig(:verification, :evaluation_id) }
          prepared = Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.with_job(job: job) do
            Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.advance(parent: parent, inspect_only: true)
          end
          expect(prepared).to include(success: true, status: :input_prepared, approved: false)
          expect(prepared.dig(:input_mechanism, :request_input)).to include(:path, :sha256)
          expect(prepared.dig(:input_mechanism, :location_input)).to include(:path, :sha256)
          expect(Dir[File.join(workspace, 'repair-*.json')]).to be_empty
        end
      end
    end
  end
end
