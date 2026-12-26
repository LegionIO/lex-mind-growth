# frozen_string_literal: true

require 'legion/logging'

require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'
require 'legion/extensions/mind_growth/helpers/fitness_evaluator'
require 'legion/extensions/mind_growth/runners/analyzer'
require 'legion/extensions/mind_growth/runners/proposer'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Retrospective
          include Legion::Logging::Helper

          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          extend self

          BUILT_STATUSES       = %i[passing wired active].freeze
          IN_PROGRESS_STATUSES = %i[proposed evaluating approved building testing].freeze
          SUCCEEDED_STATUSES   = BUILT_STATUSES

          # Generates a summary of growth activity: proposals by status, recent builds, failures
          def session_report(**)
            proposals = Legion::Extensions::MindGrowth::Runners::Proposer.proposal_stats
            retrospective = settings[:retrospective]
            validate_retrospective!(retrospective: retrospective)
            limit = retrospective[:session_limit]
            recent = Legion::Extensions::MindGrowth::Runners::Proposer.list_proposals(limit: limit)

            built = recent[:proposals].select { |p| BUILT_STATUSES.include?(p[:status]) }
            unavailable, failed = build_failures(proposals: recent[:proposals])
            rejected    = recent[:proposals].select { |p| p[:status] == :rejected }
            pruned      = recent[:proposals].select { |p| p[:status] == :pruned }
            in_progress = recent[:proposals].select { |p| IN_PROGRESS_STATUSES.include?(p[:status]) }
            log.debug { "operation=session_report recent=#{recent[:proposals].size} built=#{built.size} failed=#{failed.size} in_progress=#{in_progress.size}" }

            {
              success:      true,
              summary:      {
                total_proposals:    proposals[:stats][:total],
                by_status:          proposals[:stats][:by_status],
                recent_built:       built.map { |p| { id: p[:id], name: p[:name], status: p[:status] } },
                recent_failed:      failed.map { |p| { id: p[:id], name: p[:name], status: p[:status] } },
                recent_unavailable: unavailable.map { |p| p.slice(:id, :name, :status, :unavailable_stage) },
                recent_rejected:    rejected.map { |p| p.slice(:id, :name, :status) },
                recent_pruned:      pruned.map { |p| p.slice(:id, :name, :status) },
                in_progress:        in_progress.map { |p| { id: p[:id], name: p[:name], status: p[:status] } }
              },
              generated_at: Time.now.utc
            }
          end

          # Tracks extension count, quality, coverage over time
          # Returns snapshot metrics suitable for time-series storage
          def trend_analysis(extensions: [], **)
            profile = Legion::Extensions::MindGrowth::Runners::Analyzer.cognitive_profile(existing_extensions: extensions.empty? ? nil : extensions)
            evolution = settings[:evolution]
            ranked = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.rank(extensions: extensions, evolution: evolution)

            avg_fitness = ranked.empty? ? 0.0 : (ranked.sum { |e| e[:fitness] } / ranked.size).round(3)
            prune_count = ranked.count { |e| e[:fitness] < evolution[:prune_threshold] }
            healthy_count = ranked.count { |e| e[:fitness] >= evolution[:improvement_threshold] }
            log.debug { "operation=trend_analysis extensions=#{ranked.size} healthy=#{healthy_count} prune_candidates=#{prune_count}" }

            {
              success:      true,
              snapshot:     {
                extension_count:        ranked.size,
                overall_coverage:       profile[:overall_coverage],
                model_coverage:         profile[:model_coverage]&.map { |m| { model: m[:model], coverage: m[:coverage] } },
                avg_fitness:            avg_fitness,
                healthy_extensions:     healthy_count,
                prune_candidates:       prune_count,
                improvement_candidates: ranked.size - healthy_count - prune_count
              },
              generated_at: Time.now.utc
            }
          end

          # Identifies patterns from build failures to improve future LLM prompts
          def learning_extraction(**)
            retrospective = settings[:retrospective]
            validate_retrospective!(retrospective: retrospective)
            all_proposals = Legion::Extensions::MindGrowth::Runners::Proposer.list_proposals(limit: retrospective[:analysis_limit])
            proposals = all_proposals[:proposals].uniq { |proposal| proposal[:id] || proposal[:name] }

            unavailable, failed = build_failures(proposals: proposals)
            rejected = proposals.select { |p| p[:status] == :rejected }
            succeeded = proposals.select { |p| SUCCEEDED_STATUSES.include?(p[:status]) }

            # Unbuilt concepts and review decisions cannot grade a build.
            attempts = succeeded + failed
            category_stats = compute_category_stats(attempts)

            # Extract patterns from failures
            failure_patterns = extract_failure_patterns(failed)
            log.debug do
              "operation=learning_extraction proposals=#{proposals.size} failed=#{failed.size} rejected=#{rejected.size} succeeded=#{succeeded.size}"
            end

            {
              success:      true,
              learnings:    {
                total_analyzed:     proposals.size,
                builds_attempted:   attempts.size,
                unavailable_builds: unavailable.size,
                success_rate:       attempts.empty? ? 0.0 : succeeded.size.fdiv(attempts.size).round(3),
                rejection_rate:     proposals.empty? ? 0.0 : (rejected.size.to_f / proposals.size).round(3),
                build_failure_rate: attempts.empty? ? 0.0 : failed.size.fdiv(attempts.size).round(3),
                category_stats:     category_stats,
                failure_patterns:   failure_patterns,
                recommendations:    generate_recommendations(category_stats, failure_patterns, retrospective: retrospective)
              },
              generated_at: Time.now.utc
            }
          end

          private

          def build_failures(proposals:)
            proposals.select { |proposal| proposal[:status] == :build_failed }.partition { |proposal| proposal[:unavailable_stage] }
          end

          def validate_retrospective!(retrospective:)
            validate_counts!(section: :retrospective, values: retrospective,
                             keys: %i[session_limit analysis_limit min_samples recurring_failures])
            low = retrospective[:low_success_rate]
            high = retrospective[:high_success_rate]
            return if unit?(value: low) && unit?(value: high) && low < high

            raise ArgumentError, 'retrospective.low_success_rate and high_success_rate must satisfy 0 <= low < high <= 1'
          end

          def compute_category_stats(proposals)
            by_category = proposals.group_by { |p| p[:category] }
            by_category.transform_values do |cat_proposals|
              succeeded = cat_proposals.count { |p| SUCCEEDED_STATUSES.include?(p[:status]) }
              {
                total:        cat_proposals.size,
                succeeded:    succeeded,
                success_rate: cat_proposals.empty? ? 0.0 : (succeeded.to_f / cat_proposals.size).round(3)
              }
            end
          end

          def extract_failure_patterns(failed_proposals)
            return [] if failed_proposals.empty?

            # Group failures by category to identify problematic areas
            by_category = failed_proposals.group_by { |p| p[:category] }
            patterns = by_category.map do |category, proposals|
              { category: category, failure_count: proposals.size,
                names: proposals.map { |p| p[:name] } }
            end
            patterns.sort_by { |p| -p[:failure_count] }
          end

          def generate_recommendations(category_stats, failure_patterns, retrospective:)
            recs = []

            # Recommend avoiding categories with high failure rates
            category_stats.each do |category, stats|
              if stats[:total] >= retrospective[:min_samples] && stats[:success_rate] < retrospective[:low_success_rate]
                recs << { type: :avoid_category, category: category,
                          reason: "low success rate (#{(stats[:success_rate] * 100).round}%)" }
              end

              # Recommend focus on categories with high success rates
              if stats[:total] >= retrospective[:min_samples] && stats[:success_rate] > retrospective[:high_success_rate]
                recs << { type: :focus_category, category: category,
                          reason: "high success rate (#{(stats[:success_rate] * 100).round}%)" }
              end
            end

            # Flag recurring failure patterns
            failure_patterns.each do |pattern|
              if pattern[:failure_count] >= retrospective[:recurring_failures]
                recs << { type: :investigate_failures, category: pattern[:category],
                          reason: "#{pattern[:failure_count]} build failures" }
              end
            end

            recs
          end
        end
      end
    end
  end
end
