# frozen_string_literal: true

require 'legion/settings'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'

module Legion
  module Extensions
    module MindGrowth
      # The original build and governance defaults also bound operator overrides.
      def self.default_settings(**)
        {
          enabled:              true,
          autonomous_build:     true,
          base_path:            nil,
          canary:               nil,
          approved_build:       { enabled: true, request: nil },
          contract_preparation: { route: nil },
          assessment_limits:    assessment_limit_defaults,
          local_verification:   { enabled: true, request: nil, input_action: 'dispatch',
                                  repair: { enabled: true, scope: nil, provider: nil, instance: nil, model: nil, seed: nil,
                                            temperature: 0.0, top_p: 1.0 } },
          local_adoption:       local_adoption_defaults,
          canary_limits:        { max_files: 6, max_edits: 16, input_bytes: 131_072, output_bytes: 65_536,
                                  output_tokens: Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::MAX_OUTPUT_TOKENS,
                                  max_revisions: 1, max_recovery_attempts: 1 },
          growth_cycle_seconds: 3600,
          tick_budget_ms:       5000,
          benchmark_iterations: 5,
          build:                { max_fix_attempts: 3, timeout_ms: 600_000 },
          governance:           { quorum: 3, min_dimension_score: 0.6, auto_approve_threshold: 0.9 },
          consensus:            { threshold: 0.67, escalation_threshold: 0.5 },
          competition:          { trial_iterations: 10, history_limit: 20 },
          dream_ideation:       { max_proposals: 2, novelty_bonus: 0.15, min_agenda_weight: 0.1, max_agenda_weight: 1.0 },
          forecast_calibration: { miss_limit: 2, recovery_hits: 2, max_grades: 256 },
          practice:             { history_limit: 256, window_seconds: 2_592_000, attempt_limit: 12, citation_limit: 4, min_failures: 2 },
          technical_review:     { history_limit: 256, window_seconds: 604_800, min_failures: 2, max_checks: 5, citation_limit: 4 },
          workflow_review:      { enabled: true, tenant_id: nil },
          approach_revision:    { min_unhelpful: 2, max_options: 16, max_scores: 512, max_receipts: 128 },
          proposal_persistence: { ttl_seconds: 604_800, rehydrate_proposals: true },
          proposals:            proposal_defaults,
          evolution:            {
            candidate_count: 3, summary_count: 5,
            prune_threshold: 0.2, improvement_threshold: 0.4, speciation_drift_threshold: 0.5,
            min_invocations: 5, high_error_rate: 0.2, high_latency_ms: 1000, low_impact: 0.3,
            invocation_scale: 1000, latency_scale_ms: 5000, default_impact_score: 0.5, default_health_score: 1.0,
            unranked_percentile: 50.0,
            fitness_weights: { invocation_rate: 0.25, impact_score: 0.30, health: 0.25, error_penalty: -0.15, latency_penalty: -0.05 },
            health_levels: { excellent: 0.8, good: 0.6, fair: 0.4, degraded: 0.2 }
          },
          retrospective:        {
            session_limit: 10, analysis_limit: 100, min_samples: 3,
            low_success_rate: 0.3, high_success_rate: 0.8, recurring_failures: 3
          }
        }
      end

      def self.assessment_limit_defaults(**)
        { request_bytes: 65_536, inventory_operations: 256, inventory_workflows: 64, evidence_rows: 128,
          proof_refs: 256, composition_members: 8, composition_links: 16, clauses: 32,
          reconsideration_events: 8, json_depth: 12, result_bytes: 131_072, model_requests: 0, model_output_bytes: 0 }
      end

      def self.proposal_defaults(**)
        { recommendation_limit: 10, max_proposals: 3, list_limit: 20, capacity: 500,
          redundancy_candidate_limit: 20, redundancy_threshold: 0.8, enrich: true, fallback_score: 0.7,
          target_distribution: { cognition: 0.30, perception: 0.15, introspection: 0.12, safety: 0.12,
                                 communication: 0.10, memory: 0.10, motivation: 0.06, coordination: 0.05 } }
      end

      def self.local_adoption_defaults(**)
        { enabled: true, worker_id: nil, mode: 'explicit', verification_id: nil, scope_sha256: nil,
          feature_set: nil, source_scopes: nil, retained_parent: nil,
          rollback: { enabled: false, expected_generation_id: nil } }
      end
    end
  end
end

defaults = Legion::Extensions::MindGrowth.default_settings
Legion::Settings.get.load_module_settings(extensions: { mind_growth: defaults })
