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

  it 'requires the same provider for a separately pinned trial review' do
    enrollment = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment
    route = { provider: 'ollama', instance: 'separate-trial', model: 'fixed-model' }
    validation = { run_specs: true, llm_review: true, review_k: 1,
                   review_models: [route.merge(maximum_attempts: 1, max_tokens: 2048)] }
    expect(enrollment.review_pinned?(validation: validation, route: route, limit: 2048)).to be(true)
    validation[:review_models] = [route.merge(provider: 'vllm', maximum_attempts: 1, max_tokens: 2048)]
    expect(enrollment.review_pinned?(validation: validation, route: route, limit: 2048)).to be(false)
    metadata = { request_id: 'alternate-review', routing: route.merge(provider: 'vllm'), stop: { reason: 'end_turn' },
                 tokens: { output: 150 }, output_limit: { requested_max_tokens: 2048, effective_max_tokens: 2048 } }
    review = { passed: true, recommendation: 'approve', metadata: metadata }
    expect(enrollment.review_observed?(review: review, route: route, limit: 2048)).to be(false)
  end

  context 'with a persisted rejected A episode' do
    let(:enrollment) { Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment }
    let(:request) { { mode: 'baseline', trial_id: 'growth-trial', run_id: 'context' } }
    let(:job) { { canary: {}, local_verification: { request: request, repair: { enabled: true } } } }

    around do |example|
      Dir.mktmpdir('growth-episode') do |workspace|
        @workspace = File.realpath(workspace)
        example.run
      end
    end

    def write_record(name:, record:)
      File.binwrite(File.join(@workspace, name), Legion::JSON.dump(record))
    end

    def digest(value)
      Digest::SHA256.hexdigest(Legion::JSON.dump(value))
    end

    def rejected_record(for_request:)
      evaluation = { binding: { request: for_request }, classification: 'independent_baseline' }
      evaluation[:evaluation_id] = digest(evaluation)
      write_record(name: "evaluation-record-#{evaluation[:evaluation_id]}.json", record: evaluation)

      record = {
        binding: { request:   for_request,
                   admission: { parent: { kind: 'evaluation', id: evaluation[:evaluation_id] },
                                 generation_id: 'g' * 64, artifact_sha256: 'h' * 64 } },
        classification: 'model_generated_repair', qualified: false, approved: false,
        execution_custody: { passed: true },
        candidate: { passed: false, verdict: 'revise', stages: { specs: { passed: false, exit_code: 1 } } }
      }
      record[:verification_id] = digest(record)
      write_record(name: "verification-record-#{record[:verification_id]}.json", record: record)
      record
    end

    it 'derives one fresh request and reuses its marker without re-proposing the stale episode' do
      rejected = rejected_record(for_request: request)

      first = enrollment.continuation(job: job, root: @workspace)
      second = enrollment.continuation(job: job, root: @workspace)

      expect(first[:status]).to eq(:derived)
      expect(first.dig(:job, :local_verification, :request)).to include(
        run_id:           "a-#{rejected[:verification_id]}",
        rejected_history: { kind: 'verification', id: rejected[:verification_id],
                            record_sha256: Digest::SHA256.file(File.join(@workspace, "verification-record-#{rejected[:verification_id]}.json")).hexdigest }
      )
      expect(second).to eq(first)
      expect(Dir[File.join(@workspace, 'successor-a-episode.json')].size).to eq(1)
    end

    it 'parks a rejected continuation durably instead of deriving a third episode' do
      rejected_record(for_request: request)
      derived = enrollment.continuation(job: job, root: @workspace)
      fresh = derived.dig(:job, :local_verification, :request)
      continuation = rejected_record(for_request: fresh)

      parked = enrollment.continuation(job: job, root: @workspace)
      again = enrollment.continuation(job: job, root: @workspace)

      expect(parked).to include(status: :held, reason: :continuation_rejected)
      expect(parked[:reference][:id]).to eq(continuation[:verification_id])
      expect(again).to eq(parked)
      expect(File).to exist(File.join(@workspace, 'successor-a-held.json'))
      expect(Dir[File.join(@workspace, 'successor-a-episode.json')].size).to eq(1)
    end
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
