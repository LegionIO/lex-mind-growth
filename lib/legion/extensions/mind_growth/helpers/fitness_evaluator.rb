# frozen_string_literal: true

require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'
require 'legion/logging'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module FitnessEvaluator
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          extend self

          # Retain the original positional argument for callers of the published helper.
          def fitness(item = nil, extension: item, evolution: settings[:evolution], **attributes)
            validate_evolution!(evolution: evolution)
            entry = extension || attributes
            result = score(extension: entry, evolution: evolution)
            log.debug { "operation=fitness extension=#{entry[:name] || entry[:extension_name]} score=#{result}" }
            result
          end

          def rank(rows = nil, extensions: rows, evolution: settings[:evolution], **)
            validate_evolution!(evolution: evolution)
            ranked = extensions.map { |entry| entry.merge(fitness: score(extension: entry, evolution: evolution)) }.sort_by { |entry| -entry[:fitness] }
            log.debug { "operation=rank count=#{ranked.size} highest=#{ranked.first&.dig(:fitness)} lowest=#{ranked.last&.dig(:fitness)}" }
            ranked
          end

          def prune_candidates(rows = nil, extensions: rows, evolution: settings[:evolution], **)
            validate_evolution!(evolution: evolution)
            selected = extensions.select { |entry| score(extension: entry, evolution: evolution) < evolution[:prune_threshold] }
            log.debug { "operation=prune_candidates selected=#{selected.size} threshold=#{evolution[:prune_threshold]}" }
            selected
          end

          def improvement_candidates(rows = nil, extensions: rows, evolution: settings[:evolution], **)
            validate_evolution!(evolution: evolution)
            selected = extensions.select do |entry|
              fitness = score(extension: entry, evolution: evolution)
              fitness >= evolution[:prune_threshold] && fitness < evolution[:improvement_threshold]
            end
            log.debug do
              "operation=improvement_candidates selected=#{selected.size} minimum=#{evolution[:prune_threshold]} threshold=#{evolution[:improvement_threshold]}"
            end
            selected
          end

          private

          def score(extension:, evolution:)
            weights = evolution[:fitness_weights]
            invocation = normalize_invocations(extension[:invocation_count] || 0, scale: evolution[:invocation_scale])
            impact = extension[:impact_score] || evolution[:default_impact_score]
            health = extension[:health_score] || evolution[:default_health_score]
            error_rate = extension[:error_rate] || 0.0
            latency = (extension[:avg_latency_ms] || 0).fdiv(evolution[:latency_scale_ms]).clamp(0.0, 1.0)

            total = (weights[:invocation_rate] * invocation) +
                    (weights[:impact_score] * impact) +
                    (weights[:health] * health) +
                    (weights[:error_penalty] * error_rate) +
                    (weights[:latency_penalty] * latency)
            total.clamp(0.0, 1.0).round(3)
          end

          def normalize_invocations(count, scale:)
            return 0.0 if count.zero?

            (Math.log10(count + 1) / Math.log10(scale)).clamp(0.0, 1.0)
          end
        end
      end
    end
  end
end
