# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/analysis_settings'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module FitnessEvaluator
          extend self

          def fitness(extension = nil, policy: Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.evolution, **attributes)
            extension = attributes if extension.nil? && !attributes.empty?
            w             = policy[:fitness_weights]
            invocation    = normalize_invocations(extension[:invocation_count] || 0, scale: policy[:invocation_scale])
            impact        = extension[:impact_score] || policy[:default_impact_score]
            health        = extension[:health_score] || policy[:default_health_score]
            error_rate    = extension[:error_rate] || 0.0
            latency       = (extension[:avg_latency_ms] || 0).fdiv(policy[:latency_scale_ms]).clamp(0.0, 1.0)

            score = (w[:invocation_rate] * invocation) +
                    (w[:impact_score] * impact) +
                    (w[:health] * health) +
                    (w[:error_penalty] * error_rate) +
                    (w[:latency_penalty] * latency)
            score.clamp(0.0, 1.0).round(3)
          end

          def rank(extensions, policy: Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.evolution, **)
            extensions.map { |e| e.merge(fitness: fitness(e, policy: policy)) }.sort_by { |e| -e[:fitness] }
          end

          def prune_candidates(extensions, policy: Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.evolution, **)
            extensions.select { |e| fitness(e, policy: policy) < policy[:prune_threshold] }
          end

          def improvement_candidates(extensions, policy: Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.evolution, **)
            extensions.select do |e|
              f = fitness(e, policy: policy)
              f >= policy[:prune_threshold] && f < policy[:improvement_threshold]
            end
          end

          private

          def normalize_invocations(count, scale:)
            return 0.0 if count.zero?

            (Math.log10(count + 1) / Math.log10(scale)).clamp(0.0, 1.0)
          end
        end
      end
    end
  end
end
