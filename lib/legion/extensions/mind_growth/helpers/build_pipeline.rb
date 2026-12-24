# frozen_string_literal: true

require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'
require 'legion/logging'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        class BuildPipeline
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          STAGES = %i[scaffold implement test validate register complete failed].freeze

          attr_reader :proposal, :stage, :errors, :artifacts, :started_at, :completed_at

          def initialize(item = nil, proposal: item, **)
            raise ArgumentError, 'proposal is required' if proposal.nil?

            # The retry loop and failure counter must use the same budget for this build.
            build = settings[:build]
            validate_counts!(section: :build, values: build, keys: %i[max_fix_attempts timeout_ms])
            ceilings = Legion::Extensions::MindGrowth.default_settings[:build]
            raise ArgumentError, 'build.max_fix_attempts exceeds the build failure ceiling' if build[:max_fix_attempts] > ceilings[:max_fix_attempts]
            raise ArgumentError, 'build.timeout_ms exceeds the build duration ceiling' if build[:timeout_ms] > ceilings[:timeout_ms]

            @max_fix_attempts = build[:max_fix_attempts]
            @timeout_ms       = build[:timeout_ms]
            @proposal         = proposal
            @stage            = :scaffold
            @errors           = []
            @artifacts        = {}
            @started_at       = Time.now.utc
            @completed_at     = nil
          end

          def run_stage!(stage:, current: nil, **)
            return unless stage == @stage && !complete? && !failed?

            @max_fix_attempts.times do |attempt|
              return expire! if timed_out?
              break if proposal.status == :rejected
              if current && !current.call
                return advance!({ success: false, error: :stale_workspace, reason: :stale_workspace, retryable: false, unavailable: true })
              end

              result = yield
              break if proposal.status == :rejected

              advance!(result)
              log.debug do
                "operation=run_stage proposal_id=#{proposal.id} stage=#{stage} attempt=#{attempt + 1} next=#{@stage} " \
                  "elapsed_ms=#{duration_ms} timeout_ms=#{@timeout_ms}"
              end
              break unless @stage == stage
            end
          end

          def advance!(result)
            return if complete? || failed?
            return expire! if timed_out?

            if result[:success] == true
              @artifacts[@stage] = result
              next_idx      = STAGES.index(@stage) + 1
              @stage        = STAGES[next_idx] || :complete
              @completed_at = Time.now.utc if @stage == :complete
            else
              @errors << { stage: @stage, error: result[:error], at: Time.now.utc }.merge(result.slice(:reason, :step, :unavailable))
              @stage = :failed if result[:retryable] == false || @errors.size >= @max_fix_attempts
            end
          end

          def complete?
            @stage == :complete
          end

          def failed?
            @stage == :failed
          end

          def timed_out?
            duration_ms >= @timeout_ms
          end

          def to_h
            {
              proposal_id:  @proposal.id,
              stage:        @stage,
              errors:       @errors,
              artifacts:    @artifacts,
              started_at:   @started_at,
              completed_at: @completed_at,
              duration_ms:  duration_ms
            }
          end

          def duration_ms
            end_time = @completed_at || Time.now.utc
            ((end_time - @started_at) * 1000).round
          end

          private

          def expire!
            @errors << { stage: @stage, error: 'build timeout exceeded', at: Time.now.utc }
            @stage = :failed
          end
        end
      end
    end
  end
end
