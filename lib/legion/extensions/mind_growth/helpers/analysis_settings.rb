# frozen_string_literal: true

require 'legion/settings'
require 'legion/settings/helper'
require 'legion/settings/deep_merge'
require 'legion/extensions/mind_growth/settings'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module AnalysisSettings
          extend Legion::Settings::Helper

          class << self
            def practice(**)
              policy = section(name: :practice)
              unless policy[:attempt_limit].between?(policy[:min_failures], policy[:history_limit])
                raise ArgumentError, 'practice requires min_failures <= attempt_limit <= history_limit'
              end

              policy
            end

            def forecast_calibration(**)
              policy = section(name: :forecast_calibration)
              unless [policy[:miss_limit], policy[:recovery_hits]].max <= policy[:max_grades]
                raise ArgumentError, 'forecast_calibration miss_limit and recovery_hits must not exceed max_grades'
              end

              policy
            end

            def proposal_persistence(**)
              section(name: :proposal_persistence)
            end

            def proposals(**)
              section(name: :proposals, fractions: %i[redundancy_threshold])
            end

            def evolution(**)
              policy = section(name:        :evolution,
                               fractions:   %i[improvement_threshold speciation_drift_threshold high_error_rate low_impact],
                               unit_values: %i[prune_threshold default_impact_score default_health_score])
              unless policy[:prune_threshold] < policy[:improvement_threshold]
                raise ArgumentError, 'evolution.prune_threshold must be below evolution.improvement_threshold'
              end
              raise ArgumentError, 'evolution.invocation_scale must be greater than one' unless policy[:invocation_scale] > 1

              validate_weights!(weights: policy[:fitness_weights])
              validate_levels!(levels: policy[:health_levels])
              policy
            end

            def retrospective(**)
              policy = section(name: :retrospective, unit_values: %i[low_success_rate high_success_rate])
              unless policy[:low_success_rate] < policy[:high_success_rate]
                raise ArgumentError, 'retrospective.low_success_rate must be below high_success_rate'
              end

              policy
            end

            private

            def validate_weights!(weights:)
              rewards = weights.values_at(:invocation_rate, :impact_score, :health)
              penalties = weights.values_at(:error_penalty, :latency_penalty)
              return if rewards.all? { |value| unit?(value: value) } && rewards.any?(&:positive?) &&
                        penalties.all? { |value| unit?(value: value, minimum: -1, maximum: 0) }

              raise ArgumentError, 'evolution.fitness_weights requires a positive reward, rewards in 0..1 and penalties in -1..0'
            end

            def validate_levels!(levels:)
              thresholds = levels.values_at(:excellent, :good, :fair, :degraded)
              return if thresholds.all? { |value| unit?(value: value) && value.positive? } && thresholds.each_cons(2).all? { |a, b| a > b }

              raise ArgumentError, 'evolution.health_levels requires 1 >= excellent > good > fair > degraded > 0'
            end

            def unit?(value:, minimum: 0, maximum: 1)
              value.is_a?(Numeric) && value.real? && value.finite? && value.between?(minimum, maximum)
            end

            # The standalone Analyzer can run before extension defaults are installed.
            def section(name:, fractions: [], unit_values: [])
              defaults = Legion::Extensions::MindGrowth.default_settings
              policy = Legion::Settings::DeepMerge.merge_defaults(defaults: defaults, settings: settings)[name]
              raise ArgumentError, "#{name} must be a hash" unless policy.is_a?(Hash)

              defaults[name].each do |key, default|
                value = policy[key]
                if default.is_a?(Hash)
                  raise ArgumentError, "#{name}.#{key} must be a hash" unless value.is_a?(Hash)

                  # Config insertion order must not change health classification.
                  policy[key] = value.slice(*default.keys).freeze
                elsif fractions.include?(key)
                  raise ArgumentError, "#{name}.#{key} must be a positive fraction no greater than 1" unless unit?(value: value) && value.positive?
                elsif unit_values.include?(key)
                  raise ArgumentError, "#{name}.#{key} must be a fraction between 0 and 1" unless unit?(value: value)
                elsif !value.is_a?(Integer) || !value.positive?
                  raise ArgumentError, "#{name}.#{key} must be a positive integer"
                end
              end
              policy.freeze
            end
          end
        end
      end
    end
  end
end
