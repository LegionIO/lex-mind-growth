# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/constants'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Pure constraints. Callers own the native settings read for each operation.
        module Validation
          CHANGE_CHECK = %w[Legion::Extensions::Eval::Canary::Runners::Technical evaluate_change].freeze
          REVIEW_OPERATIONS = [
            %w[Legion::Extensions::MindGrowth::Runners::Monitor review_outcomes].freeze,
            %w[Legion::Extensions::MindGrowth::Runners::Monitor review_workflow].freeze,
            %w[Legion::Extensions::MindGrowth::Runners::Monitor review_changes].freeze,
            %w[Legion::Extensions::MindGrowth::Runners::Orchestrator run_growth_cycle].freeze,
            CHANGE_CHECK,
            %w[Legion::Extensions::Synapse::Runners::GaiaReport review_workflow].freeze
          ].freeze

          private

          # A review cannot become its own evidence.
          def reviewable_operation?(runner:, function:, repository: nil)
            return false unless runner.is_a?(String) && runner.ascii_only? && runner.match?(/\A(?:::)?[A-Za-z_]\w*(?:::[A-Za-z_]\w*)*\z/)
            return false unless function.is_a?(String) && function.ascii_only? && function.match?(/\A[A-Za-z_]\w*[?!]?\z/)

            operation = [runner.delete_prefix('::'), function]
            if operation == Legion::Extensions::MindGrowth::Helpers::Validation::CHANGE_CHECK
              # Only Synapse confirms a repository-specific delivery. A local
              # review job by itself has no repository evidence.
              return repository.is_a?(String) && repository.match?(%r{\A[\w.-]+/[\w.-]+\z})
            end

            repository.nil? && !Legion::Extensions::MindGrowth::Helpers::Validation::REVIEW_OPERATIONS.include?(operation)
          end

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
            unless unit?(value: proposals[:redundancy_threshold]) && proposals[:redundancy_threshold].positive?
              raise ArgumentError, 'proposals.redundancy_threshold must be a positive fraction no greater than 1'
            end
            raise ArgumentError, 'proposals.enrich must be boolean' unless [true, false].include?(proposals[:enrich])

            # A stricter live threshold must never allow fallback scores into the automatic range on a later boot.
            automatic_floor = Legion::Extensions::MindGrowth.default_settings[:governance][:auto_approve_threshold]
            unless unit?(value: proposals[:fallback_score]) && proposals[:fallback_score] < automatic_floor
              raise ArgumentError, 'proposals.fallback_score must be nonnegative and below the automatic approval floor'
            end

            targets = proposals[:target_distribution]
            categories = Legion::Extensions::MindGrowth::Helpers::Constants::CATEGORIES
            return if targets.is_a?(Hash) && targets.size == categories.size && categories.all? { |key| unit?(value: targets[key]) } &&
                      targets.values.any?(&:positive?)

            raise ArgumentError, 'proposals.target_distribution requires a weight in 0..1 per category and at least one positive weight'
          end

          def validate_governance!(governance:)
            validate_counts!(section: :governance, values: governance, keys: [:quorum])
            floors = Legion::Extensions::MindGrowth.default_settings[:governance]
            raise ArgumentError, 'governance.quorum must meet the minimum voting requirement' if governance[:quorum] < floors[:quorum]
            unless unit?(value: governance[:min_dimension_score], minimum: floors[:min_dimension_score])
              raise ArgumentError, 'governance.min_dimension_score must meet the approval floor and cannot exceed one'
            end
            return if unit?(value: governance[:auto_approve_threshold], minimum: floors[:auto_approve_threshold]) &&
                      governance[:auto_approve_threshold] >= governance[:min_dimension_score]

            raise ArgumentError, 'governance.auto_approve_threshold must meet both approval floors and cannot exceed one'
          end

          # A delivery retry must not contribute another reviewer, including
          # when rehydrating ballots persisted by an earlier extension version.
          def distinct_ballots(ballots:, identity:)
            allowed = %w[approve reject]
            ballots.each_with_object({}) do |ballot, accepted|
              next unless ballot.is_a?(Hash) && allowed.include?(ballot[:vote].to_s)

              voter = ballot[identity].to_s.strip
              next if voter.empty?

              accepted[voter] ||= ballot.merge(identity => voter, vote: ballot[:vote].to_sym)
            end.values
          end

          def validate_evolution!(evolution:)
            validate_counts!(section: :evolution, values: evolution,
                             keys: %i[candidate_count summary_count min_invocations high_latency_ms invocation_scale latency_scale_ms])
            raise ArgumentError, 'evolution.invocation_scale must be greater than one' unless evolution[:invocation_scale] > 1

            raise ArgumentError, 'evolution.unranked_percentile must be in 0..100' unless unit?(value: evolution[:unranked_percentile], maximum: 100)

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
