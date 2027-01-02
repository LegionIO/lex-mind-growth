# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/successor_settings'
require 'legion/extensions/mind_growth/helpers/candidate_repair'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::SuccessorSettings do
  let(:reader) { Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new }
  let(:adoption) { { enabled: true, mode: 'verified_scope', worker_id: 'worker-a', feature_set: 'mind_growth_context_v1' } }
  let(:successor) { { enabled: true, canary: { operator: 'successor' }, request: { route: 'successor' } } }
  let(:routing) { { provider: 'provider-b', instance: 'instance-b', model: 'model-b' } }
  let(:job) do
    {
      canary:             { operator: 'canary-b', dependencies: ['only-b'] },
      local_verification: {
        enabled:      true,
        input_action: 'dispatch',
        request:      { id: 'request-b', dependencies: ['request-b'], local_context: { span: 2 } },
        repair:       {
          enabled: true, scope: { path: 'lib/example.rb', task: 'repair b', statements: ['only-b'] },
          provider: routing[:provider], instance: routing[:instance], model: routing[:model], seed: 7,
          temperature: 0.0, top_p: 1.0
        }
      }
    }
  end
  let(:outer) do
    {
      canary:             { operator: 'canary-a', dependencies: ['stale-a'] },
      local_verification: {
        enabled: true, input_action: 'dispatch',
        request: { id: 'request-a', dependencies: ['stale-a'], local_context: { span: 99 } },
        repair: {
          enabled: true, scope: { path: 'lib/stale.rb', task: 'stale a', statements: ['stale-a'] },
          provider: 'provider-a', instance: 'instance-a', model: 'model-a', seed: 3,
          temperature: 0.8, top_p: 0.9
        }, successor: successor
      },
      local_adoption:     adoption,
      actor:              { id: 'actor-a' },
      routing:            { provider: 'provider-a', model: 'model-a' }
    }
  end

  around do |example|
    Legion::Settings.with_overlay(extensions: { mind_growth: outer }) { example.run }
  end

  it 'accepts a pinned route through the public chat facade without a version-specific helper contract' do
    allow(Legion::LLM).to receive(:respond_to?).with(:chat).and_return(true)

    expect(described_class.pinned_generation_supported?(route: routing)).to be(true)
  end

  it 'leaves an unspecified reviewer dynamic through the actual enrolled-job projection' do
    validation = { syntax_check: true, run_specs: true, llm_review: true }
    enrolled = job.merge(local_adoption: adoption, local_verification: job[:local_verification].merge(
      enrollment: { route: routing }, successor: successor
    ))
    expect(Legion::LLM).not_to receive(:chat)
    Legion::Settings.with_overlay(codegen: { self_generate: { validation: nil } }) do
      Legion::Settings.with_overlay(codegen: { self_generate: { validation: validation } }) do
        expect(described_class.review_policy(route: routing)).to eq(validation)
        described_class.with_job(job: enrolled) do
          current = Legion::Settings.dig(:codegen, :self_generate, :validation)
          expect(current).to eq(validation)
          expect(current).not_to have_key(:review_models)
          expect(current).not_to have_key(:review_k)
          expect(reader.settings.dig(:local_verification, :repair)).to eq(job[:local_verification][:repair])
          expect(Legion::Settings.dig(:llm, :structured_output)).to include(retry_on_parse_failure: false, max_retries: 0)
        end
        expect(Legion::Settings.dig(:codegen, :self_generate, :validation)).to eq(validation)
      end
    end
  end

  it 'preserves an explicit reviewer determination without replacing it from the generation route' do
    explicit = { run_specs: true, llm_review: true, review_k: 1, review_models: [routing.merge(model: 'caller-review-model')] }
    enrolled = job.merge(local_adoption: adoption, local_verification: job[:local_verification].merge(
      enrollment: { route: routing }, successor: successor
    ))
    Legion::Settings.with_overlay(codegen: { self_generate: { validation: nil } }) do
      Legion::Settings.with_overlay(codegen: { self_generate: { validation: explicit } }) do
        expect(described_class.review_policy(route: routing)).to be_nil
        described_class.with_job(job: enrolled) do
          expect(Legion::Settings.dig(:codegen, :self_generate, :validation)).to eq(explicit)
        end
        expect(Legion::Settings.dig(:codegen, :self_generate, :validation)).to eq(explicit)
      end
    end
  end

  it 'treats a nil reviewer as unspecified without inventing a review model' do
    validation = { run_specs: true, llm_review: true, review_models: nil }
    Legion::Settings.with_overlay(codegen: { self_generate: { validation: nil } }) do
      Legion::Settings.with_overlay(codegen: { self_generate: { validation: validation } }) do
        expect(described_class.review_policy(route: routing)).to eq(validation)
        expect(validation[:review_models]).to be_nil
      end
    end
  end

  it 'projects only B into the request thread while preserving controls and route pins' do
    result = nil
    block_result = described_class.with_job(job: job) do
      result = reader.settings
      :success
    end
    expect(block_result).to eq(:success)

    expect(result[:canary]).to eq(job[:canary])
    expect(result[:local_verification]).to include(job[:local_verification])
    expect(result[:local_verification][:request]).to eq(job[:local_verification][:request])
    expect(result[:local_verification][:repair]).to eq(job[:local_verification][:repair])
    expect(result[:local_verification][:request]).not_to include(dependencies: ['stale-a'])
    expect(result[:local_verification][:repair][:scope]).not_to include(statements: ['stale-a'])
    expect(result[:local_adoption]).to include(adoption)
    expect(result[:local_verification][:successor]).to eq(successor)
    expect(result[:routing]).to eq(outer[:routing])
  end

  it 'projects B from a standalone startup profile with the enrolled job nested' do
    profile = {
      canary: nil,
      local_verification: {
        enabled: true, input_action: 'dispatch', request: nil,
        repair: { enabled: true, scope: nil, provider: 'provider-a', instance: 'instance-a', model: 'model-a' },
        enrollment: { job: job }, successor: successor
      },
      local_adoption: adoption, actor: outer[:actor], routing: outer[:routing]
    }

    Legion::Settings.with_overlay(extensions: { mind_growth: profile }) do
      result = described_class.with_job(job: job) { reader.settings }
      expect(result[:canary]).to eq(job[:canary])
      expect(result[:local_verification][:request]).to eq(job[:local_verification][:request])
      expect(result[:local_verification][:repair]).to eq(job[:local_verification][:repair])
      expect(result[:local_adoption]).to include(adoption)
      expect(result[:local_verification][:successor]).to eq(successor)
      expect(result[:routing]).to eq(outer[:routing])
    end
  end

  it 'restores A after normal and exceptional block exits' do
    before = reader.settings
    described_class.with_job(job: job) { expect(reader.settings[:canary]).to eq(job[:canary]) }
    expect(reader.settings).to eq(before)

    expect do
      described_class.with_job(job: job) { raise 'failure' }
    end.to raise_error('failure')
    expect(reader.settings).to eq(before)
  end

  it 'restores the outer job after a nested successor job' do
    inner = job.merge(canary: { operator: 'canary-c' }, local_verification: job[:local_verification].merge(request: { id: 'request-c' }))

    described_class.with_job(job: job) do
      expect(reader.settings[:canary]).to eq(job[:canary])
      described_class.with_job(job: inner) { expect(reader.settings[:canary]).to eq(inner[:canary]) }
      expect(reader.settings[:canary]).to eq(job[:canary])
      expect(reader.settings[:local_verification][:request]).to eq(job[:local_verification][:request])
    end
    expect(reader.settings[:canary]).to eq(outer[:canary])
  end

  it 'isolates concurrent B jobs in their request threads' do
    threads = [job, job.merge(canary: { operator: 'canary-c' })].map do |current|
      Thread.new { described_class.with_job(job: current) { reader.settings[:canary][:operator] } }
    end

    expect(threads.map(&:value)).to contain_exactly('canary-b', 'canary-c')
    expect(reader.settings[:canary]).to eq(outer[:canary])
  end
end
