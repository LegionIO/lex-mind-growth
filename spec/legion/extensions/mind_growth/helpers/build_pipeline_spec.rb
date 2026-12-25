# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Helpers::BuildPipeline do
  let(:proposal) do
    Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
      name:        'lex-pipeline-test',
      module_name: 'PipelineTest',
      category:    :cognition,
      description: 'Test proposal for build pipeline'
    )
  end

  subject(:pipeline) { described_class.new(proposal) }

  describe '#initialize' do
    it 'starts at scaffold stage' do
      expect(pipeline.stage).to eq(:scaffold)
    end

    it 'has empty errors' do
      expect(pipeline.errors).to be_empty
    end

    it 'records started_at' do
      expect(pipeline.started_at).to be_a(Time)
    end

    it 'leaves completed_at nil' do
      expect(pipeline.completed_at).to be_nil
    end
  end

  describe '#run_stage!' do
    it 'does not retry a missing dependency or advance to a later stage' do
      calls = 0
      pipeline.run_stage!(stage: :scaffold) do
        calls += 1
        { success: false, retryable: false, reason: :codegen_unavailable, error: 'missing generator' }
      end
      expect(calls).to eq(1)
      expect(pipeline.errors).to contain_exactly(include(stage: :scaffold, reason: :codegen_unavailable))
      expect(pipeline).to be_failed
      expect(pipeline.artifacts).to be_empty
      expect { |block| pipeline.run_stage!(stage: :implement, &block) }.not_to yield_control
    end

    it 'shares the configured failure limit across stages and stops when it runs out' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { build: { max_fix_attempts: 2 } } }) do
        attempts = 0
        pipeline.run_stage!(stage: :scaffold, trace: true) { { success: (attempts += 1) == 2, error: 'retry' } }
        pipeline.run_stage!(stage: :implement) { { success: false, error: 'no implementation' } }
        expect { |block| pipeline.run_stage!(stage: :test, &block) }.not_to yield_control
        expect(pipeline).to be_failed
        expect(pipeline.errors.map { |error| error[:stage] }).to eq(%i[scaffold implement])
      end
    end

    it 'rejects invalid limits and settings that exceed the permitted work' do
      [{ max_fix_attempts: 0 }, { max_fix_attempts: 4 }, { max_fix_attempts: false },
       { timeout_ms: 0 }, { timeout_ms: 600_001 }, { timeout_ms: 1.5 }].each do |invalid|
        Legion::Settings.with_overlay(extensions: { mind_growth: { build: invalid } }) do
          expect { described_class.new(proposal: proposal) }.to raise_error(ArgumentError, /build\./)
        end
      end
    end

    it 'takes the budget at construction and checks the deadline before starting a stage' do
      limited = Legion::Settings.with_overlay(extensions: { mind_growth: { build: { timeout_ms: 100 } } }) do
        described_class.new(proposal: proposal)
      end
      allow(limited).to receive(:duration_ms).and_return(100)
      expect { |block| limited.run_stage!(stage: :scaffold, &block) }.not_to yield_control
      expect(limited).to be_failed
      expect(limited.errors.last).to include(stage: :scaffold, error: 'build timeout exceeded')
      allow(pipeline).to receive(:duration_ms).and_return(100)
      expect(pipeline).not_to be_timed_out
    end
  end

  describe '#advance!' do
    context 'with successful result' do
      it 'advances to next stage' do
        pipeline.advance!({ success: true })
        expect(pipeline.stage).to eq(:implement)
      end

      it 'progresses through all stages' do
        described_class::STAGES[0...-2].each do
          pipeline.advance!({ success: true })
        end
        expect(pipeline.stage).to eq(:complete)
      end

      it 'sets completed_at on :complete' do
        described_class::STAGES[0...-2].each do
          pipeline.advance!({ success: true })
        end
        expect(pipeline.completed_at).to be_a(Time)
      end
    end

    context 'with failed result' do
      it 'records the error' do
        pipeline.advance!({ success: false, error: 'something went wrong' })
        expect(pipeline.errors.size).to eq(1)
        expect(pipeline.errors.first[:error]).to eq('something went wrong')
      end

      it 'does not advance stage on failure' do
        pipeline.advance!({ success: false, error: 'err' })
        expect(pipeline.stage).to eq(:scaffold)
      end

      it 'transitions to :failed after three errors by default' do
        3.times do
          pipeline.advance!({ success: false, error: 'repeated error' })
        end
        expect(pipeline.stage).to eq(:failed)
      end

      it 'records stage in each error entry' do
        pipeline.advance!({ success: false, error: 'err' })
        expect(pipeline.errors.first[:stage]).to eq(:scaffold)
      end

      it 'records timestamp in each error entry' do
        pipeline.advance!({ success: false, error: 'err' })
        expect(pipeline.errors.first[:at]).to be_a(Time)
      end
    end

    it 'retains the real failed check phase and counts without raw review bodies' do
      pipeline.advance!(success: true)
      review = { reason: :project_verification_failed, verdict: 'revise',
                 code: 'PRIVATE_REVIEW_BODY', spec_code: 'PRIVATE_REVIEW_BODY',
                 verification: { success: false,
                                 rspec:   { success: true, exit_code: 0,
                            parsed: { examples: 3, failures: 0, pending: 0, errors_outside_of_examples: 0, passed: true },
                            stdout: 'PRIVATE_REVIEW_BODY' },
                                 rubocop: { success: false, exit_code: 1, parsed: { files: 2, offenses: 1, clean: false },
                              output: 'PRIVATE_REVIEW_BODY' } },
                 reviews: { 'lib/product.rb' => { code:   'PRIVATE_REVIEW_BODY',
                                                  stages: { syntax: { passed: true, output: 'PRIVATE_REVIEW_BODY' } } } } }
      pipeline.advance!(success: false, reason: :project_review_failed, review: review, retryable: false)
      diagnostic = pipeline.errors.last.fetch(:review_failure)
      expect(diagnostic).to include(reason: 'project_verification_failed', phase: :project_lint, verdict: 'revise')
      expect(diagnostic[:checks][:rspec]).to include(success: true, exit_code: 0,
                                                     counts: { examples: 3, failures: 0, pending: 0, errors_outside_of_examples: 0, passed: true })
      expect(diagnostic[:checks][:rubocop]).to eq(success: false, exit_code: 1, counts: { files: 2, offenses: 1, clean: false })
      expect(diagnostic[:files]).to eq('lib/product.rb' => { syntax: { passed: true } })
      expect(diagnostic.inspect).not_to include('PRIVATE_REVIEW_BODY')
    end

    it 'omits invalid reason prose and unmeasured counts instead of inventing diagnostics' do
      pipeline.advance!(success: false, review: { reason:       'private prose is not a phase',
                                                  verification: { rspec: { success: false, parsed: { examples: '3', failures: -1, pending: nil } } } })
      diagnostic = pipeline.errors.last.fetch(:review_failure)
      expect(diagnostic).not_to have_key(:reason)
      expect(diagnostic[:checks][:rspec][:counts]).to eq({})
      expect(diagnostic[:phase]).to eq(:project_specs)
    end

    it 'retains a later actual file failure rather than truncating earlier passing records' do
      reviews = (1..9).to_h do |number|
        ["lib/file_#{number}.rb", { stages: { security: { passed: number < 9 } } }]
      end
      pipeline.advance!(success: false, review: { reason: :source_preflight_failed, reviews: reviews })
      diagnostic = pipeline.errors.last.fetch(:review_failure)
      expect(diagnostic[:phase]).to eq(:security)
      expect(diagnostic[:files].size).to eq(9)
      expect(diagnostic[:files]['lib/file_9.rb']).to eq(security: { passed: false })
    end

    it 'forwards only actual structured failed-lint locations without source or messages' do
      location = { path: 'lib/product.rb', cop_name: 'Layout/LineLength', line: 7, column: 3, severity: 'convention' }
      pipeline.advance!(success: false, review: { reason:       :project_verification_failed,
                                                  verification: { rubocop: { success: false, exit_code: 1, parsed: { files: 2, offenses: 1, clean: false,
                    offense_locations: [location.merge(message: 'PRIVATE_LINT_BODY', source: 'PRIVATE_LINT_BODY')] } } } })
      diagnostic = pipeline.errors.last.fetch(:review_failure)
      expect(diagnostic[:phase]).to eq(:project_lint)
      expect(diagnostic[:checks][:rubocop][:offense_locations]).to eq([location])
      expect(diagnostic.inspect).not_to include('PRIVATE_LINT_BODY')
    end

    it 'does not add lint failure locations to successful checks or other check types' do
      location = { path: 'lib/product.rb', cop_name: 'Layout/LineLength', line: 7, column: 3, severity: 'convention' }
      pipeline.advance!(success: false, review: { reason:       :review_not_approved,
                                                  verification: { rubocop: { success: true, parsed: { offense_locations: [location] } },
                                                                  rspec:   { success: false, parsed: { offense_locations: [location] } } } })
      checks = pipeline.errors.last.fetch(:review_failure).fetch(:checks)
      expect(checks[:rubocop]).not_to have_key(:offense_locations)
      expect(checks[:rspec]).not_to have_key(:offense_locations)
    end

    context 'when already complete' do
      before do
        described_class::STAGES[0...-2].each { pipeline.advance!({ success: true }) }
      end

      it 'ignores further advance! calls' do
        pipeline.advance!({ success: true })
        expect(pipeline.stage).to eq(:complete)
      end

      it 'does not add errors after completion' do
        pipeline.advance!({ success: false, error: 'too late' })
        expect(pipeline.errors).to be_empty
      end
    end

    context 'when already failed' do
      before do
        3.times do
          pipeline.advance!({ success: false, error: 'err' })
        end
      end

      it 'ignores further advance! calls with success' do
        pipeline.advance!({ success: true })
        expect(pipeline.stage).to eq(:failed)
      end

      it 'does not accumulate more errors' do
        count_before = pipeline.errors.size
        pipeline.advance!({ success: false, error: 'extra' })
        expect(pipeline.errors.size).to eq(count_before)
      end
    end
  end

  describe '#timed_out?' do
    it 'returns false when within time budget' do
      expect(pipeline.timed_out?).to be false
    end

    it 'returns true when duration exceeds the default ten minutes' do
      pipeline.instance_variable_set(:@started_at, Time.now.utc - 700)
      expect(pipeline.timed_out?).to be true
    end

    it 'transitions to failed on advance! when timed out' do
      pipeline.instance_variable_set(:@started_at, Time.now.utc - 700)
      pipeline.advance!({ success: true })
      expect(pipeline.stage).to eq(:failed)
    end

    it 'records timeout error message' do
      pipeline.instance_variable_set(:@started_at, Time.now.utc - 700)
      pipeline.advance!({ success: true })
      expect(pipeline.errors.last[:error]).to eq('build timeout exceeded')
    end

    it 'records the stage where timeout occurred' do
      pipeline.instance_variable_set(:@started_at, Time.now.utc - 700)
      pipeline.advance!({ success: true })
      expect(pipeline.errors.last[:stage]).to eq(:scaffold)
    end
  end

  describe '#complete?' do
    it 'returns false initially' do
      expect(pipeline.complete?).to be false
    end

    it 'returns true after all stages complete' do
      described_class::STAGES[0...-2].each do
        pipeline.advance!({ success: true })
      end
      expect(pipeline.complete?).to be true
    end
  end

  describe '#failed?' do
    it 'returns false initially' do
      expect(pipeline.failed?).to be false
    end

    it 'returns true after three failures by default' do
      3.times do
        pipeline.advance!({ success: false, error: 'err' })
      end
      expect(pipeline.failed?).to be true
    end
  end

  describe '#duration_ms' do
    it 'returns a non-negative integer' do
      expect(pipeline.duration_ms).to be >= 0
    end
  end

  describe '#to_h' do
    it 'includes proposal_id' do
      expect(pipeline.to_h[:proposal_id]).to eq(proposal.id)
    end

    it 'includes current stage' do
      expect(pipeline.to_h[:stage]).to eq(:scaffold)
    end

    it 'includes errors array' do
      expect(pipeline.to_h[:errors]).to eq([])
    end

    it 'includes duration_ms' do
      expect(pipeline.to_h[:duration_ms]).to be >= 0
    end

    it 'includes artifacts hash' do
      expect(pipeline.to_h[:artifacts]).to eq({})
    end

    it 'records artifacts for completed stages' do
      pipeline.advance!({ success: true, path: '/tmp/lex-test' })
      expect(pipeline.to_h[:artifacts][:scaffold]).to include(path: '/tmp/lex-test')
    end
  end

  describe '#artifacts' do
    it 'is empty initially' do
      expect(pipeline.artifacts).to eq({})
    end

    it 'stores artifact for each successful stage' do
      pipeline.advance!({ success: true, files: 12 })
      expect(pipeline.artifacts[:scaffold][:files]).to eq(12)
    end
  end
end
