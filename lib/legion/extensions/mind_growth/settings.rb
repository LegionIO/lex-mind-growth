# frozen_string_literal: true

require 'legion/settings'

module Legion
  module Extensions
    module MindGrowth
      def self.default_settings(**)
        {
          autonomous_build:     false,
          base_path:            nil,
          growth_cycle_seconds: 3600,
          tick_budget_ms:       5000,
          forecast_calibration: { miss_limit: 2, recovery_hits: 2, max_grades: 256 },
          practice:             { history_limit: 256, window_seconds: 2_592_000, attempt_limit: 12, citation_limit: 4, min_failures: 2 },
          proposal_persistence: { ttl_seconds: 604_800 },
          proposals:            {
            recommendation_limit: 10, max_proposals: 3, list_limit: 20, capacity: 500,
            redundancy_candidate_limit: 20, redundancy_threshold: 0.8
          },
          evolution:            {
            candidate_count: 3, summary_count: 5,
            prune_threshold: 0.2, improvement_threshold: 0.4, speciation_drift_threshold: 0.5,
            min_invocations: 5, high_error_rate: 0.2, high_latency_ms: 1000, low_impact: 0.3,
            invocation_scale: 1000, latency_scale_ms: 5000, default_impact_score: 0.5, default_health_score: 1.0,
            fitness_weights: { invocation_rate: 0.25, impact_score: 0.30, health: 0.25, error_penalty: -0.15, latency_penalty: -0.05 },
            health_levels: { excellent: 0.8, good: 0.6, fair: 0.4, degraded: 0.2 }
          },
          retrospective:        {
            session_limit: 10, analysis_limit: 100, min_samples: 3,
            low_success_rate: 0.3, high_success_rate: 0.8, recurring_failures: 3
          }
        }
      end
    end
  end
end

# GAIA and the CLI can require individual runners before host discovery.
Legion::Settings.get.load_module_settings(extensions: { mind_growth: Legion::Extensions::MindGrowth.default_settings })
