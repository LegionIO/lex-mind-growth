# frozen_string_literal: true

require 'legion/extensions/mind_growth/runners/proposer'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module DreamIdeation
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          extend self

          def generate_dream_proposals(existing_extensions: nil, max_proposals: nil, **)
            dream = settings[:dream_ideation]
            validate_dream!(dream: dream)
            max_proposals = dream[:max_proposals] if max_proposals.nil?
            gap_result = Legion::Extensions::MindGrowth::Runners::Proposer.analyze_gaps(existing_extensions: existing_extensions)
            unless gap_result[:success]
              log.warn "operation=generate_dream_proposals status=failed reason=#{gap_result[:error] || :gap_analysis_failed}"
              return { success: false, error: :gap_analysis_failed }
            end

            recommendations = gap_result[:recommendations] || []
            proposals       = []

            recommendations.first(max_proposals).each do |rec|
              name   = rec.is_a?(Hash) ? rec[:name] : rec.to_s
              result = Legion::Extensions::MindGrowth::Runners::Proposer.propose_concept(
                name:        "lex-dream-#{name.to_s.downcase.gsub(/[^a-z0-9]/, '-')}",
                description: "Dream-originated proposal for #{name} cognitive capability",
                enrich:      false
              )
              next unless result[:success]

              proposal_id = result[:proposal][:id]
              proposal    = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
              proposal.origin = :dream

              # Apply novelty bonus to the proposal's scores for dream-originated concepts
              apply_novelty_bonus(proposal: proposal, bonus: dream[:novelty_bonus])

              Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
              proposals << proposal.to_h
            end

            log.debug { "operation=generate_dream_proposals gaps=#{recommendations.size} limit=#{max_proposals} proposed=#{proposals.size}" }
            { success: true, proposals: proposals, count: proposals.size,
              gaps_analyzed: recommendations.size }
          end

          def dream_agenda_items(existing_extensions: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            gap_result = Legion::Extensions::MindGrowth::Runners::Proposer.analyze_gaps(existing_extensions: existing_extensions)
            unless gap_result[:success]
              log.warn "operation=dream_agenda_items status=failed reason=#{gap_result[:error] || :gap_analysis_failed}"
              return { success: false, error: :gap_analysis_failed }
            end

            growth = settings
            dream = growth[:dream_ideation]
            validate_dream!(dream: dream)
            validate_proposals!(proposals: growth[:proposals])
            targets = growth[:proposals][:target_distribution]
            total = targets.values.sum
            models = gap_result[:models] || []

            coverage_by_cat = build_coverage_by_category(models)

            items = Legion::Extensions::MindGrowth::Helpers::Constants::CATEGORIES.filter_map do |category|
              target_pct = targets[category].fdiv(total)
              actual_pct = coverage_by_cat[category] || 0.0
              gap        = (target_pct - actual_pct).clamp(0.0, 1.0)
              next if gap <= 0.0

              weight = (gap.fdiv(target_pct) * dream[:max_agenda_weight]).clamp(dream[:min_agenda_weight], dream[:max_agenda_weight]).round(3)

              { type:    :architectural_gap,
                content: { gap_name: category, model: :target_distribution, coverage: actual_pct },
                weight:  weight }
            end

            log.debug do
              elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
              gaps = items.map { |item| item[:content][:gap_name] }
              "operation=dream_agenda_items models=#{models.size} items=#{items.size} reason=#{items.empty? ? :coverage_met : :architectural_gap} " \
                "categories=#{gaps.join(',')} duration_ms=#{elapsed.round(2)}"
            end
            { success: true, items: items, count: items.size }
          end

          def enrich_from_dream_context(proposal_id:, dream_context: {}, **)
            proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
            unless proposal
              log.debug { "operation=enrich_from_dream_context proposal_id=#{proposal_id} decision=skip reason=not_found" }
              return { success: false, error: :not_found }
            end

            if dream_context && !dream_context.empty?
              existing  = proposal.rationale.to_s
              additions = dream_context.map { |k, v| "#{k}: #{v}" }.join('; ')
              new_rationale = existing.empty? ? additions : "#{existing}. Dream context: #{additions}"
              proposal.rationale = new_rationale
              Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
              log.debug { "operation=enrich_from_dream_context proposal_id=#{proposal_id} fields=#{dream_context.size}" }
              { success: true, proposal_id: proposal_id, enriched: true }
            else
              log.debug { "operation=enrich_from_dream_context proposal_id=#{proposal_id} decision=skip reason=no_context" }
              { success: true, proposal_id: proposal_id, enriched: false }
            end
          end

          private

          def validate_dream!(dream:)
            unless dream.is_a?(Hash) && dream[:max_proposals].is_a?(Integer) && dream[:max_proposals] >= 0
              raise ArgumentError, 'dream_ideation.max_proposals must be a nonnegative integer'
            end
            raise ArgumentError, 'dream_ideation.novelty_bonus must be in 0..1' unless unit?(value: dream[:novelty_bonus])
            return if unit?(value: dream[:min_agenda_weight]) && unit?(value: dream[:max_agenda_weight]) &&
                      dream[:min_agenda_weight] <= dream[:max_agenda_weight]

            raise ArgumentError, 'dream_ideation requires 0 <= min_agenda_weight <= max_agenda_weight <= 1'
          end

          def apply_novelty_bonus(proposal:, bonus:)
            current_novelty = proposal.scores[:novelty] || 0.0
            boosted = (current_novelty + bonus).clamp(0.0, 1.0).round(3)
            proposal.scores[:novelty] = boosted
          end

          def build_coverage_by_category(models)
            coverage = {}
            models.each do |model|
              cat = infer_category_from_model(model[:model])
              next unless cat

              existing = coverage[cat] || 1.0
              coverage[cat] = [existing, model_coverage_fraction(model)].min
            end
            coverage
          end

          def model_coverage_fraction(model)
            total   = model[:total_required] || 1
            missing = (model[:missing] || []).size
            covered = total - missing
            total.positive? ? (covered.to_f / total).round(3) : 0.0
          end

          def infer_category_from_model(model_name)
            mapping = {
              global_workspace: :cognition,
              free_energy:      :introspection,
              dual_process:     :cognition,
              somatic_marker:   :motivation,
              working_memory:   :memory
            }
            mapping[model_name&.to_sym]
          end
        end
      end
    end
  end
end
