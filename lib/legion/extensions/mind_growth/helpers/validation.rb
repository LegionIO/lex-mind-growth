# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Pure constraints. Callers own the native settings read for each operation.
        module Validation
          private

          def validate_counts!(section:, values:, keys:)
            raise ArgumentError, "#{section} must be a hash" unless values.is_a?(Hash)

            keys.each do |key|
              next if values[key].is_a?(Integer) && values[key].positive?

              raise ArgumentError, "#{section}.#{key} must be a positive integer"
            end
          end

          def validate_proposals!(proposals:)
            validate_counts!(section: :proposals, values: proposals,
                             keys: %i[recommendation_limit max_proposals list_limit redundancy_candidate_limit capacity])
            return if unit?(value: proposals[:redundancy_threshold]) && proposals[:redundancy_threshold].positive?

            raise ArgumentError, 'proposals.redundancy_threshold must be a positive fraction no greater than 1'
          end

          def validate_evolution!(evolution:)
            validate_counts!(section: :evolution, values: evolution,
                             keys: %i[candidate_count summary_count min_invocations high_latency_ms invocation_scale latency_scale_ms])
            raise ArgumentError, 'evolution.invocation_scale must be greater than one' unless evolution[:invocation_scale] > 1

            %i[prune_threshold default_impact_score default_health_score].each do |key|
              raise ArgumentError, "evolution.#{key} must be a fraction between 0 and 1" unless unit?(value: evolution[key])
            end
            %i[improvement_threshold speciation_drift_threshold high_error_rate low_impact].each do |key|
              next if unit?(value: evolution[key]) && evolution[key].positive?

              raise ArgumentError, "evolution.#{key} must be a positive fraction no greater than 1"
            end
            unless evolution[:prune_threshold] < evolution[:improvement_threshold]
              raise ArgumentError, 'evolution.prune_threshold must be below evolution.improvement_threshold'
            end

            validate_weights!(weights: evolution[:fitness_weights])
            validate_levels!(levels: evolution[:health_levels])
          end

          def validate_weights!(weights:)
            raise ArgumentError, 'evolution.fitness_weights must be a hash' unless weights.is_a?(Hash)

            rewards = weights.values_at(:invocation_rate, :impact_score, :health)
            penalties = weights.values_at(:error_penalty, :latency_penalty)
            return if rewards.all? { |value| unit?(value: value) } && rewards.any?(&:positive?) &&
                      penalties.all? { |value| unit?(value: value, minimum: -1, maximum: 0) }

            raise ArgumentError, 'evolution.fitness_weights requires a positive reward, rewards in 0..1 and penalties in -1..0'
          end

          def validate_levels!(levels:)
            raise ArgumentError, 'evolution.health_levels must be a hash' unless levels.is_a?(Hash)

            thresholds = levels.values_at(:excellent, :good, :fair, :degraded)
            return if thresholds.all? { |value| unit?(value: value) && value.positive? } && thresholds.each_cons(2).all? { |a, b| a > b }

            raise ArgumentError, 'evolution.health_levels requires 1 >= excellent > good > fair > degraded > 0'
          end

          def unit?(value:, minimum: 0, maximum: 1)
            value.is_a?(Numeric) && value.real? && value.finite? && value.between?(minimum, maximum)
          end
        end
      end
    end
  end
end
