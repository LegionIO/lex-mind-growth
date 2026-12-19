# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/analysis_settings'
require 'legion/extensions/mind_growth/helpers/cognitive_models'
require 'legion/extensions/mind_growth/helpers/fitness_evaluator'
require 'legion/extensions/mind_growth/helpers/forecast_calibration'
require 'legion/extensions/mind_growth/helpers/practice'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Analyzer
          extend self

          # GAIA owns the scoped event journal and goal lifecycle. Replaying observations
          # here must never submit a proposal, build an extension or claim a goal.
          def recommend_practice(task:, outcomes:, now:, consumed_ids: [], **)
            Legion::Extensions::MindGrowth::Helpers::Practice.recommend(
              task: task, outcomes: outcomes, now: now, consumed_ids: consumed_ids
            )
          end

          def calibrate_forecast(focus:, grades:, **)
            Legion::Extensions::MindGrowth::Helpers::ForecastCalibration.assess(focus: focus, grades: grades)
          end

          def cognitive_profile(existing_extensions: nil, **)
            extensions = existing_extensions || current_extensions
            gap_data   = Helpers::CognitiveModels.gap_analysis(extensions)
            {
              success:          true,
              total_extensions: extensions.size,
              model_coverage:   gap_data,
              overall_coverage: (gap_data.sum { |g| g[:coverage] } / gap_data.size.to_f).round(2)
            }
          end

          def identify_weak_links(extensions: [], **)
            policy = Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.evolution
            ranked = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.rank(extensions, policy: policy)
            weak = ranked.select { |extension| extension[:fitness] < policy[:improvement_threshold] }
            { success: true, weak_links: weak, count: weak.size }
          end

          def recommend_priorities(existing_extensions: nil, **)
            extensions = existing_extensions || current_extensions
            gaps = Helpers::CognitiveModels.recommend_from_gaps(
              Helpers::CognitiveModels.gap_analysis(extensions)
            )
            limit = Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.proposals[:recommendation_limit]
            { success: true, priorities: gaps.first(limit), total_extensions: extensions.size,
              rationale: 'Based on cognitive model gap analysis' }
          end

          private

          def current_extensions
            if defined?(Legion::Extensions::Agentic::Self::Metacognition::Helpers::Constants::SUBSYSTEMS)
              Legion::Extensions::Agentic::Self::Metacognition::Helpers::Constants::SUBSYSTEMS
            else
              []
            end
          end
        end
      end
    end
  end
end
