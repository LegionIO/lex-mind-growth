# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/analysis_settings'
require 'legion/extensions/mind_growth/helpers/fitness_evaluator'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Monitor
          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)

          extend self

          def health_check(extension:, **)
            name = extension[:name] || extension[:extension_name]
            policy = Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.evolution
            fitness = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.fitness(extension, policy: policy)
            level   = classify_health(fitness, levels: policy[:health_levels])
            alert   = %i[degraded critical].include?(level)

            { success: true, extension_name: name, fitness: fitness,
              health_level: level, alert: alert }
          end

          def usage_stats(extensions:, **)
            stats = Array(extensions).map do |ext|
              { extension_name:   ext[:name] || ext[:extension_name],
                invocation_count: ext[:invocation_count] || 0,
                error_rate:       ext[:error_rate] || 0.0,
                avg_latency_ms:   ext[:avg_latency_ms] || 0 }
            end

            { success: true, stats: stats, count: stats.size }
          end

          def impact_score(extension:, extensions: nil, **)
            name = extension[:name] || extension[:extension_name]
            default_impact = Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.evolution[:default_impact_score]
            impact = extension[:impact_score] || default_impact

            percentile = if extensions && !Array(extensions).empty?
                           all_impacts = Array(extensions).map { |e| e[:impact_score] || default_impact }.sort
                           rank = all_impacts.count { |i| i <= impact }
                           (rank.to_f / all_impacts.size * 100).round(1)
                         else
                           50.0
                         end

            { success: true, extension_name: name, impact: impact, rank_percentile: percentile }
          end

          def decay_check(extensions:, **)
            policy = Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.evolution
            decayed = Array(extensions).select do |ext|
              count   = ext[:invocation_count] || 0
              fitness = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.fitness(ext, policy: policy)
              count < policy[:min_invocations] || fitness < policy[:prune_threshold]
            end

            { success: true, decayed: decayed, count: decayed.size }
          end

          def auto_prune(extensions:, **)
            pruned = Helpers::FitnessEvaluator.prune_candidates(Array(extensions))
            { success: true, pruned: pruned, count: pruned.size }
          end

          def health_summary(extensions:, **)
            exts = Array(extensions)

            policy = Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.evolution
            by_health_level = policy[:health_levels].keys.to_h { |level| [level, 0] }.merge(critical: 0)
            alerts          = []
            prune_candidates = []

            exts.each do |ext|
              fitness = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.fitness(ext, policy: policy)
              prune_candidates << ext if fitness < policy[:prune_threshold]
              level = classify_health(fitness, levels: policy[:health_levels])
              by_health_level[level] += 1
              alerts << ext if %i[degraded critical].include?(level)
            end

            { success: true, total: exts.size, by_health_level: by_health_level,
              alerts: alerts, prune_candidates: prune_candidates }
          end

          private

          def classify_health(fitness, levels:)
            levels.each do |level, threshold|
              return level if fitness >= threshold
            end
            :critical
          end
        end
      end
    end
  end
end
