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
              @errors << { stage: @stage, error: result[:error], at: Time.now.utc }
                         .merge(result.slice(:reason, :step, :unavailable)).merge(review_failure(result[:review]))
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

          def review_failure(review)
            return {} unless review.is_a?(Hash)

            verification = review[:verification]
            summary = %i[rspec rubocop].to_h do |check|
              [check, check_summary(verification.is_a?(Hash) && verification[check], lint: check == :rubocop)]
            end
            summary = summary.reject { |_, value| value.empty? }
            { review_failure: { reason: diagnostic_token(review[:reason]), phase: review_phase(review),
                                verdict: diagnostic_token(review[:verdict]), checks: summary,
                                files: review_files(review[:reviews]) }.compact }
          end

          def check_summary(value, lint: false)
            return {} unless value.is_a?(Hash)

            summary = value.slice(:success, :passed, :pass, :clean).select { |_, flag| [true, false].include?(flag) }
            summary[:exit_code] = value[:exit_code] if value[:exit_code].is_a?(Integer) && value[:exit_code].between?(0, 255)
            summary[:error] = diagnostic_token(value[:error]) if diagnostic_token(value[:error])
            parsed = value[:parsed] || value.dig(:evidence, :counts)
            summary[:counts] = diagnostic_counts(parsed) if parsed.is_a?(Hash)
            if lint && value[:success] == false && parsed.is_a?(Hash)
              locations = lint_locations(parsed[:offense_locations])
              summary[:offense_locations] = locations unless locations.empty?
            end
            summary
          end

          def lint_locations(value)
            return [] unless value.is_a?(Array)

            string_keys = %i[path cop_name severity]
            position_keys = %i[line column]
            value.filter_map do |row|
              next unless row.is_a?(Hash)

              fields = row.slice(:path, :cop_name, :line, :column, :severity)
              next unless string_keys.all? { |key| fields[key].is_a?(String) }
              next unless position_keys.all? { |key| fields[key].is_a?(Integer) && fields[key].positive? }

              fields
            end
          end

          def diagnostic_counts(value)
            keys = %i[examples passed failures pending errors errors_outside_of_examples files offenses clean]
            value.slice(*keys).select do |key, count|
              (count.is_a?(Integer) && count >= 0) ||
                (%i[passed clean].include?(key) && [true, false].include?(count))
            end
          end

          def review_files(value)
            return {} unless value.is_a?(Hash)

            value.filter_map do |path, result|
              name = path.to_s
              next unless name.start_with?('lib/') && name.end_with?('.rb') && !name.split('/').include?('..')

              stages = result.is_a?(Hash) && result[:stages]
              checks = stages.is_a?(Hash) ? stages.slice(:syntax, :security, :specs, :llm_review, :quality_gate) : {}
              safe = checks.to_h { |name, stage| [name, check_summary(stage)] }
              [name, safe]
            end.to_h
          end

          def review_phase(review)
            verification = review[:verification]
            return :project_specs if verification.is_a?(Hash) && verification.dig(:rspec, :success) == false
            return :project_lint if verification.is_a?(Hash) && verification.dig(:rubocop, :success) == false

            files = review_files(review[:reviews])
            files.each_value do |stages|
              failed = stages.find { |_, stage| stage[:passed] == false || stage[:pass] == false }
              return failed.first if failed
            end
            phases = { source_preflight_failed: :source_preflight, project_verification_failed: :project_verification,
                       review_not_approved: :review, invalid_project: :project_preflight, stale_project: :project_custody }
            phases.fetch(diagnostic_token(review[:reason])&.to_sym, :project_review)
          end

          def diagnostic_token(value)
            text = value.to_s if value.is_a?(String) || value.is_a?(Symbol)
            text if text&.match?(/\A[a-z][a-z0-9_]*\z/)
          end

          def expire!
            @errors << { stage: @stage, error: 'build timeout exceeded', at: Time.now.utc }
            @stage = :failed
          end
        end
      end
    end
  end
end
