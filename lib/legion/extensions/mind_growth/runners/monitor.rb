# frozen_string_literal: true

require 'legion/logging'

require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'
require 'legion/extensions/mind_growth/helpers/fitness_evaluator'
require 'legion/extensions/mind_growth/helpers/technical_review'
require 'legion/extensions/mind_growth/helpers/workflow_review'
require 'legion/extensions/mind_growth/helpers/repository_review'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Monitor
          include Legion::Logging::Helper

          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          extend self

          # Standalone analysis can load this file before the host DSL.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :review_outcomes,
                       desc: 'Review repeated local task failures and identify checks that can confirm recovery.',
                       remote_invocable: false, mcp_exposed: false,
                       inputs: { now: { type: :integer, required: false, desc: 'Current UTC epoch seconds.' } },
                       outputs: {
                         success: { type: :boolean }, measured: { type: :boolean }, reason: { type: :symbol },
                         invocation_count: { type: :integer }, failure_count: { type: :integer }, checks: { type: :array },
                         recoveries: { type: :array }
                       }
          end

          def review_outcomes(now: Time.now.to_i, **)
            growth = settings
            return unmeasured(reason: :disabled) unless growth[:enabled] == true

            # Learning is an optional extension. Version 0.1.17 added the local receipt reader.
            return unmeasured(reason: :learning_unavailable) unless defined?(Legion::Extensions::Agentic::Learning::OutcomeListener::Client)

            client = Legion::Extensions::Agentic::Learning::OutcomeListener::Client.new
            return unmeasured(reason: :learning_unavailable) unless client.respond_to?(:technical_outcomes)

            review = Legion::Extensions::MindGrowth::Helpers::TechnicalReview.new(policy: growth[:technical_review])
            history = client.technical_outcomes(exclude_operations: Legion::Extensions::MindGrowth::Helpers::Validation::REVIEW_OPERATIONS)
            return unmeasured(reason: history.fetch(:reason)) unless history[:success]

            result = review.summarize(outcomes: history.fetch(:outcomes), now: now)
            log.debug do
              "operation=review_outcomes reason=#{result[:reason]} observed=#{result[:invocation_count]} " \
                "failed=#{result[:failure_count]} checks=#{result[:checks].size} recovered=#{result[:recoveries].size}"
            end
            result
          end

          if Legion::Extensions.const_defined?(:Definitions, false)
            definition :review_workflow,
                       desc: 'Inspect confirmed Synapse workflow failures and recoveries for the configured tenant.',
                       remote_invocable: false, mcp_exposed: false,
                       inputs: {
                         now:              { type: :integer, required: false, desc: 'Current UTC epoch seconds.' },
                         independent_only: { type: :boolean, required: false, desc: 'Require screened origins on GitHub episodes.' }
                       },
                       outputs: {
                         success: { type: :boolean }, measured: { type: :boolean }, reason: { type: :symbol },
                         checks: { type: :array }, recoveries: { type: :array }
                       }
          end

          def review_workflow(now: Time.now.to_i, independent_only: false, **)
            growth = settings
            workflow = growth[:workflow_review]
            return unmeasured(reason: :disabled, operation: :review_workflow) unless growth[:enabled] == true && workflow[:enabled] == true

            # Synapse is optional. Its 0.4.43 client reads completed reports,
            # including corroborating Tasker and Synapse records.
            return unmeasured(reason: :synapse_unavailable, operation: :review_workflow) unless defined?(Legion::Extensions::Synapse::Client)

            client = Legion::Extensions::Synapse::Client.new
            return unmeasured(reason: :synapse_unavailable, operation: :review_workflow) unless client.respond_to?(:workflow_reviews)

            reader = Legion::Extensions::MindGrowth::Helpers::WorkflowReview.new(policy: growth[:technical_review], now: now)
            # The host owns the optional tenant. A narrower local policy can
            # decline this read, never switch it to a different tenant.
            result = reader.summarize(client: client, tenant_id: Legion::Settings.dig(:data, :tenant_id),
                                      required_tenant: workflow.fetch(:tenant_id), independent_only: independent_only)
            log.debug do
              "operation=review_workflow reason=#{result[:reason]} measured=#{result[:measured]} " \
                "checks=#{result[:checks].size} recovered=#{result[:recoveries].size}"
            end
            result
          end

          if Legion::Extensions.const_defined?(:Definitions, false)
            definition :review_changes,
                       desc: 'Read independent checks for tracked repository changes on this installation.',
                       remote_invocable: false, mcp_exposed: false,
                       inputs: {
                         limit:            { type: :integer, required: false },
                         independent_only: { type: :boolean, required: false, desc: 'Require screened origins on repository findings.' }
                       },
                       outputs: {
                         success: { type: :boolean }, measured: { type: :boolean }, reason: { type: :symbol },
                         checks: { type: :array }, recoveries: { type: :array }, references: { type: :array },
                         eligibility: { type: :array }, reference_status: { type: :symbol }, historical_checks: { type: :array },
                         research: { type: :hash }
                       }
          end

          def review_changes(limit: nil, independent_only: false, **)
            growth = settings
            policy = growth[:workflow_review]
            return unmeasured(reason: :disabled, operation: :review_changes) unless growth[:enabled] == true && policy[:enabled] == true

            tenant = Legion::Settings.dig(:data, :tenant_id)
            return unmeasured(reason: :tenant_mismatch, operation: :review_changes) if !policy[:tenant_id].nil? && policy[:tenant_id] != tenant

            # Optional Eval 0.3.16 owns the Tasker lineage and receipt checks.
            return unmeasured(reason: :eval_unavailable, operation: :review_changes) unless defined?(Legion::Extensions::Eval::Client)

            client = Legion::Extensions::Eval::Client.new
            return unmeasured(reason: :eval_unavailable, operation: :review_changes) unless client.respond_to?(:technical_findings)

            limits = growth[:technical_review]
            validate_counts!(section: :technical_review, values: limits, keys: %i[max_checks history_limit window_seconds min_failures citation_limit])
            reader = Legion::Extensions::MindGrowth::Helpers::RepositoryReview.new(policy: limits, limit: limit)
            since = Time.now.utc - limits[:window_seconds]
            # Retain closed-issue evidence for the veto even if its origin
            # expired. Independent selection filters this same bounded read.
            report = client.technical_findings(tenant_id: tenant, limit: limits[:history_limit], since: since)
            return unmeasured(reason: report[:reason], operation: :review_changes) unless report[:success] == true

            reader.summarize(findings: report.fetch(:findings), tenant_id: tenant, since: since, independent_only: independent_only)
          end

          def health_check(extension:, **)
            name = extension[:name] || extension[:extension_name]
            evolution = settings[:evolution]
            fitness = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.fitness(extension: extension, evolution: evolution)
            level   = classify_health(fitness, levels: evolution[:health_levels])
            alert   = %i[degraded critical].include?(level)
            if alert
              log.warn "operation=health_check extension=#{name} fitness=#{fitness} reason=#{level}"
            else
              log.debug { "operation=health_check extension=#{name} fitness=#{fitness} status=#{level}" }
            end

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

            log.debug { "operation=usage_stats extensions=#{stats.size}" }
            { success: true, stats: stats, count: stats.size }
          end

          def impact_score(extension:, extensions: nil, **)
            name = extension[:name] || extension[:extension_name]
            evolution = settings[:evolution]
            validate_evolution!(evolution: evolution)
            default_impact = evolution[:default_impact_score]
            impact = extension[:impact_score] || default_impact

            percentile = if extensions && !Array(extensions).empty?
                           all_impacts = Array(extensions).map { |e| e[:impact_score] || default_impact }.sort
                           rank = all_impacts.count { |i| i <= impact }
                           (rank.to_f / all_impacts.size * 100).round(1)
                         else
                           evolution[:unranked_percentile]
                         end

            log.debug do
              "operation=impact_score extension=#{name} impact=#{impact} percentile=#{percentile} " \
                "source=#{all_impacts ? :peer_distribution : :unranked_default}"
            end
            { success: true, extension_name: name, impact: impact, rank_percentile: percentile }
          end

          def decay_check(extensions:, **)
            evolution = settings[:evolution]
            validate_evolution!(evolution: evolution)
            decayed = Array(extensions).select do |ext|
              count   = ext[:invocation_count] || 0
              fitness = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.fitness(extension: ext, evolution: evolution)
              count < evolution[:min_invocations] || fitness < evolution[:prune_threshold]
            end

            log.debug do
              "operation=decay_check selected=#{decayed.size} min_invocations=#{evolution[:min_invocations]} prune_threshold=#{evolution[:prune_threshold]}"
            end
            { success: true, decayed: decayed, count: decayed.size }
          end

          def auto_prune(extensions:, **)
            pruned = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.prune_candidates(extensions: Array(extensions))
            log.debug { "operation=auto_prune selected=#{pruned.size}" }
            { success: true, pruned: pruned, count: pruned.size }
          end

          def health_summary(extensions:, **)
            exts = Array(extensions)

            evolution = settings[:evolution]
            validate_evolution!(evolution: evolution)
            by_health_level = { excellent: 0, good: 0, fair: 0, degraded: 0, critical: 0 }
            alerts          = []
            prune_candidates = []

            exts.each do |ext|
              fitness = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.fitness(extension: ext, evolution: evolution)
              prune_candidates << ext if fitness < evolution[:prune_threshold]
              level = classify_health(fitness, levels: evolution[:health_levels])
              by_health_level[level] += 1
              alerts << ext if %i[degraded critical].include?(level)
            end

            log.debug { "operation=health_summary extensions=#{exts.size} alerts=#{alerts.size} prune_candidates=#{prune_candidates.size}" }
            { success: true, total: exts.size, by_health_level: by_health_level,
              alerts: alerts, prune_candidates: prune_candidates }
          end

          private

          def unmeasured(reason:, operation: :review_outcomes)
            log.debug { "operation=#{operation} measured=false reason=#{reason}" }
            result = { success: false, measured: false, reason: reason, checks: [], recoveries: [] }
            return result.merge(references: [], eligibility: [], reference_status: reason, historical_checks: []) if operation == :review_changes

            operation == :review_outcomes ? result.merge(invocation_count: 0, failure_count: 0) : result
          end

          def classify_health(fitness, levels:)
            %i[excellent good fair degraded].each do |level|
              return level if fitness >= levels[level]
            end
            :critical
          end
        end
      end
    end
  end
end
