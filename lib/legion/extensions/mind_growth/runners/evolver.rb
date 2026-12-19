# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/analysis_settings'
require 'legion/extensions/mind_growth/helpers/fitness_evaluator'
require 'legion/extensions/mind_growth/helpers/model_response'
require 'legion/extensions/mind_growth/runners/proposer'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Evolver
          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)

          include Legion::Extensions::MindGrowth::Helpers::ModelResponse

          extend self

          BOTTOM_PERCENTILE          = 0.05
          INELIGIBLE_STATUSES        = %i[building testing].freeze

          def select_for_improvement(extensions:, count: nil, **)
            policy = Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.evolution
            count = policy[:candidate_count] if count.nil?
            eligible = eligible_extensions(Array(extensions))
            ranked = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.rank(eligible, policy: policy)
            bottom_n = ranked.last(count)
            { success: true, candidates: bottom_n, count: bottom_n.size, total_evaluated: eligible.size }
          end

          def propose_improvement(extension:, **)
            name = extension[:name] || extension[:extension_name]
            policy = Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.evolution
            fitness = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.fitness(extension, policy: policy)

            weaknesses = identify_weaknesses(extension, policy: policy)
            suggestions = generate_suggestions(weaknesses)

            suggestions = llm_suggestions(name, fitness, weaknesses) || suggestions if llm_available?

            { success: true, extension_name: name, fitness: fitness,
              weaknesses: weaknesses, suggestions: suggestions }
          end

          def replace_extension(old_name:, new_proposal_id:, **)
            status_store[old_name] = :pruned
            replacement_map[old_name] = new_proposal_id

            { success: true, replaced: old_name, replacement_proposal_id: new_proposal_id }
          end

          def merge_extensions(extension_a:, extension_b:, merged_name: nil, **)
            name_a = extension_a[:name] || extension_a[:extension_name]
            name_b = extension_b[:name] || extension_b[:extension_name]
            cat_a  = (extension_a[:category] || :cognition).to_sym
            merged = merged_name || "lex-merged-#{name_a.to_s.delete_prefix('lex-')}-#{name_b.to_s.delete_prefix('lex-')}"
            desc   = "Merged extension combining capabilities of #{name_a} and #{name_b}"

            proposal = Runners::Proposer.propose_concept(
              name:        merged,
              category:    cat_a,
              description: desc,
              enrich:      false
            )

            { success: true, merged_proposal: proposal, sources: [name_a, name_b] }
          end

          def evolution_summary(extensions:, **options)
            exts = Array(extensions)

            policy = Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.evolution
            ranked = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.rank(exts, policy: policy)
            improvement_candidates = eligible_extensions(ranked).last(options.fetch(:count, policy[:summary_count]))

            prune_candidates = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.prune_candidates(exts, policy: policy).map do |e|
              e[:name] || e[:extension_name]
            end

            speciation_candidates = exts.filter_map do |e|
              e[:name] || e[:extension_name] if (e[:drift_score] || 0.0) >= policy[:speciation_drift_threshold]
            end

            fitnesses = ranked.map { |entry| entry[:fitness] }

            distribution = if fitnesses.empty?
                             { min: 0.0, max: 0.0, mean: 0.0, median: 0.0 }
                           else
                             sorted = fitnesses.sort
                             mid    = sorted.size / 2
                             median = sorted.size.odd? ? sorted[mid] : ((sorted[mid - 1] + sorted[mid]) / 2.0).round(3)
                             { min:    sorted.first.round(3),
                               max:    sorted.last.round(3),
                               mean:   (fitnesses.sum / fitnesses.size.to_f).round(3),
                               median: median }
                           end

            { success:                true,
              improvement_candidates: improvement_candidates,
              prune_candidates:       prune_candidates,
              speciation_candidates:  speciation_candidates,
              fitness_distribution:   distribution }
          end

          SUGGESTION_MAP = {
            low_invocations: 'improve wiring or broaden phase coverage',
            high_error_rate: 'add error handling and input validation',
            high_latency:    'optimize hot paths or add caching',
            low_impact:      'enrich output or add downstream connections'
          }.freeze

          private

          def eligible_extensions(extensions)
            extensions.reject { |entry| INELIGIBLE_STATUSES.include?((entry[:status] || :active).to_sym) }
          end

          def identify_weaknesses(extension, policy:)
            weaknesses = []
            count = extension[:invocation_count] || 0
            error = extension[:error_rate]       || 0.0
            lat   = extension[:avg_latency_ms]   || 0
            imp   = extension[:impact_score]     || policy[:default_impact_score]

            weaknesses << :low_invocations if count < policy[:min_invocations]
            weaknesses << :high_error_rate if error > policy[:high_error_rate]
            weaknesses << :high_latency    if lat > policy[:high_latency_ms]
            weaknesses << :low_impact      if imp < policy[:low_impact]
            weaknesses
          end

          def generate_suggestions(weaknesses)
            suggestions = weaknesses.filter_map { |w| SUGGESTION_MAP[w] }
            suggestions.empty? ? ['review overall design for incremental improvements'] : suggestions
          end

          def llm_suggestions(name, fitness, weaknesses)
            suggestions = model_json(
              prompt: improvement_prompt(name, fitness, weaknesses),
              caller: { extension: 'lex-mind-growth', operation: 'evolver', phase: 'suggest',
                        class: Legion::Extensions::MindGrowth::Runners::Evolver.name },
              operation: :llm_suggestions, extension_name: name
            )
            return unless suggestions.is_a?(Array) && suggestions.all?(String)

            usable = suggestions.reject { |text| text.strip.empty? }
            usable unless usable.empty?
          end

          def improvement_prompt(name, fitness, weaknesses)
            <<~PROMPT
              The LegionIO cognitive extension "#{name}" has a fitness score of #{fitness.round(3)}.
              Identified weaknesses: #{weaknesses.join(', ')}.

              Provide 2-4 concrete improvement suggestions as a JSON array of strings.
              Example: ["suggestion one", "suggestion two"]
              Return ONLY the JSON array, no markdown fencing.
            PROMPT
          end

          def status_store
            @status_store ||= {}
          end

          def replacement_map
            @replacement_map ||= {}
          end
        end
      end
    end
  end
end
