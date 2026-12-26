# frozen_string_literal: true

require 'legion/logging'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'
require 'legion/extensions/mind_growth/helpers/cognitive_models'
require 'legion/extensions/mind_growth/helpers/fitness_evaluator'
require 'legion/extensions/mind_growth/helpers/forecast_calibration'
require 'legion/extensions/mind_growth/helpers/practice'
require 'legion/extensions/mind_growth/helpers/approach_revision'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Analyzer
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          extend self

          # Standalone callers load this runner without the host DSL.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :recommend_practice,
                       desc: 'Recommend one method to practice from verified outcomes for one relationship.',
                       remote_invocable: false, mcp_exposed: false, idempotent: true,
                       inputs: {
                         task: { type: :string, required: true }, outcomes: { type: :array, required: true },
                         now: { type: :number, required: true, desc: 'UTC seconds or a Ruby Time.' },
                         consumed_ids: { type: :array, required: false }
                       },
                       outputs: {
                         success: { type: :boolean }, candidate: { type: :hash }, reason: { type: :symbol }, error: { type: :symbol }
                       }

            definition :recommend_revision,
                       desc: 'Suggest an untried approach for one selected need after repeated unhelpful results.',
                       remote_invocable: false, mcp_exposed: false, idempotent: true,
                       inputs: { need: { type: :hash, required: true }, decision: { type: :hash, required: true } },
                       outputs: { success: { type: :boolean }, candidate: { type: :hash }, reason: { type: :symbol } }

            definition :calibrate_forecast,
                       desc: 'Determine eligibility for one forecast from chronological grades.',
                       remote_invocable: false, mcp_exposed: false, idempotent: true,
                       inputs: { focus: { type: :string, required: true }, grades: { type: :array, required: true } },
                       outputs: {
                         success: { type: :boolean }, focus: { type: :string }, mode: { type: :symbol }, reason: { type: :symbol },
                         evaluated: { type: :integer }, withheld: { type: :integer }, miss_limit: { type: :integer },
                         recovery_hits: { type: :integer }, hits_needed: { type: :integer }
                       }
          end

          # GAIA owns the scoped event journal and goal lifecycle. Replaying observations
          # here must never submit a proposal, build an extension or claim a goal.
          def recommend_practice(task:, outcomes:, now:, consumed_ids: [], **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            result = Legion::Extensions::MindGrowth::Helpers::Practice.recommend(
              task: task, outcomes: outcomes, now: now, consumed_ids: consumed_ids
            )
            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
            if result[:success]
              candidate = result[:candidate]
              log.debug do
                "operation=recommend_practice task=#{task} outcomes=#{outcomes.size} consumed=#{consumed_ids.size} " \
                  "decision=#{candidate ? :recommend : :abstain} reason=#{result[:reason] || :repeated_failures} " \
                  "target=#{candidate&.dig(:target)} focus=#{candidate&.dig(:focus)} failures=#{candidate&.dig(:failures)} " \
                  "duration_ms=#{elapsed.round(2)}"
              end
            else
              log.warn "operation=recommend_practice decision=reject reason=#{result[:error]} duration_ms=#{elapsed.round(2)}"
            end
            result
          end

          def recommend_revision(need:, decision:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            growth = settings
            unless growth[:enabled] == true
              log.debug { 'operation=recommend_revision decision=skip reason=disabled' }
              return { success: true, candidate: nil, reason: :disabled }
            end

            result = Legion::Extensions::MindGrowth::Helpers::ApproachRevision.new(
              need: need, decision: decision, policy: growth[:approach_revision]
            ).recommend
            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
            if result[:candidate]
              log.info "operation=recommend_revision need_id=#{need[:id]} from=#{decision[:approach]} to=#{result[:candidate][:approach]} " \
                       "reason=revised_after_feedback duration_ms=#{elapsed.round(2)}"
            elsif result[:success]
              log.debug { "operation=recommend_revision decision=keep reason=#{result[:reason]} duration_ms=#{elapsed.round(2)}" }
            else
              log.warn "operation=recommend_revision decision=reject reason=#{result[:reason]} duration_ms=#{elapsed.round(2)}"
            end
            result
          end

          def calibrate_forecast(focus:, grades:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            result = Legion::Extensions::MindGrowth::Helpers::ForecastCalibration.assess(focus: focus, grades: grades)
            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
            if result[:success]
              log.debug do
                "operation=calibrate_forecast focus=#{result[:focus]} mode=#{result[:mode]} reason=#{result[:reason]} " \
                  "evaluated=#{result[:evaluated]} withheld=#{result[:withheld]} hits_needed=#{result[:hits_needed]} duration_ms=#{elapsed.round(2)}"
              end
            else
              log.warn "operation=calibrate_forecast mode=#{result[:mode]} reason=#{result[:reason]} duration_ms=#{elapsed.round(2)}"
            end
            result
          end

          def cognitive_profile(existing_extensions: nil, **)
            profile = Legion::Extensions::MindGrowth::Helpers::CognitiveModels.profile(existing_extensions: existing_extensions)
            models = profile.fetch(:models)
            log.debug { "operation=cognitive_profile extensions=#{profile[:total_extensions]} models=#{models.size} source=#{profile[:inventory_source]}" }
            profile.except(:models).merge(success: true, model_coverage: models, overall_coverage: overall_coverage(models: models))
          end

          def identify_weak_links(extensions: [], **)
            evolution = settings[:evolution]
            ranked = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.rank(extensions: extensions, evolution: evolution)
            weak = ranked.select { |extension| extension[:fitness] < evolution[:improvement_threshold] }
            log.debug { "operation=identify_weak_links ranked=#{ranked.size} weak=#{weak.size} threshold=#{evolution[:improvement_threshold]}" }
            { success: true, weak_links: weak, count: weak.size }
          end

          def recommend_priorities(existing_extensions: nil, **)
            profile = cognitive_profile(existing_extensions: existing_extensions)
            gaps = Legion::Extensions::MindGrowth::Helpers::CognitiveModels.recommend_from_gaps(gap_results: profile[:model_coverage])
            proposals = settings[:proposals]
            validate_proposals!(proposals: proposals)
            limit = proposals[:recommendation_limit]
            log.debug { "operation=recommend_priorities extensions=#{profile[:total_extensions]} gaps=#{gaps.size} limit=#{limit}" }
            { success: true, priorities: gaps.first(limit), total_extensions: profile[:total_extensions],
              inventory_source: profile[:inventory_source], registered: profile[:registered],
              rationale: profile[:inventory_source] == :unavailable ? 'No capability inventory available' : 'Based on cognitive model gap analysis' }
          end

          private

          def overall_coverage(models:)
            # Keep the existing numeric field for older clients. The source
            # field distinguishes an unavailable inventory from a measured zero.
            return 0.0 if models.empty?

            models.sum { |row| row[:coverage] }.fdiv(models.size).round(2)
          end
        end
      end
    end
  end
end
