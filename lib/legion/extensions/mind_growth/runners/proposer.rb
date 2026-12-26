# frozen_string_literal: true

require 'securerandom'
require 'ripper'
require 'concurrent/atomic/atomic_reference'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'
require 'legion/extensions/mind_growth/helpers/cognitive_models'
require 'legion/extensions/mind_growth/helpers/concept_proposal'
require 'legion/extensions/mind_growth/helpers/constants'
require 'legion/extensions/mind_growth/helpers/model_response'
require 'legion/extensions/mind_growth/helpers/proposal_store'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Proposer
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          include Legion::Extensions::MindGrowth::Helpers::ModelResponse

          extend self

          @proposal_store = Concurrent::AtomicReference.new

          def analyze_gaps(existing_extensions: nil, **)
            profile = Legion::Extensions::MindGrowth::Helpers::CognitiveModels.profile(existing_extensions: existing_extensions)
            recommendations = Legion::Extensions::MindGrowth::Helpers::CognitiveModels.recommend_from_gaps(gap_results: profile[:models])
            proposals = settings[:proposals]
            validate_proposals!(proposals: proposals)
            limit = proposals[:recommendation_limit]
            log.debug do
              "operation=analyze_gaps extensions=#{profile[:total_extensions]} models=#{profile[:models].size} " \
                "recommendations=#{recommendations.size} source=#{profile[:inventory_source]} limit=#{limit}"
            end
            profile.merge(success: true, recommendations: recommendations.first(limit))
          end

          def propose_concept(category: nil, description: nil, name: nil, enrich: nil, helpers: nil, runner_methods: nil, **)
            proposals = settings[:proposals]
            validate_proposals!(proposals: proposals)
            declaration = declared_interface(helpers: helpers, runner_methods: runner_methods, enrich: enrich)
            return { success: false, error: :invalid_declaration } if declaration == false

            enrich = proposals[:enrich] if enrich.nil?
            cat          = category&.to_sym || suggest_category(targets: proposals[:target_distribution])
            gem_name     = name || "lex-#{SecureRandom.hex(4)}"
            mod_name     = derive_module_name(gem_name)
            desc         = description || "Proposed #{cat} extension"

            redundancy = check_redundancy(gem_name, desc, semantic: declaration.nil?)
            if redundancy[:redundant]
              log.info "[mind_growth:proposer] rejected redundant: #{gem_name} (#{redundancy[:score]})"
              return { success: false, error: :redundant, similar_to: redundancy[:similar_to],
                       score: redundancy[:score] }
            end

            enrichment = declaration || (enrich ? enrich_proposal(gem_name, cat, desc) : {})

            proposal = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
              name:           gem_name,
              module_name:    mod_name,
              category:       cat,
              description:    desc,
              helpers:        enrichment[:helpers] || [],
              runner_methods: enrichment[:runner_methods] || [],
              metaphor:       enrichment[:metaphor],
              rationale:      enrichment[:rationale],
              origin:         :manual
            )
            proposal_store.store(proposal)
            log.info "operation=propose_concept proposal_id=#{proposal.id} extension=#{proposal.name} category=#{cat} status=#{proposal.status}"
            { success: true, proposal: proposal.to_h }
          end

          def evaluate_proposal(proposal_id:, scores: nil, **)
            proposal = proposal_store.get(proposal_id)
            return { success: false, error: :not_found } unless proposal

            score_source = scores ? :supplied : :model
            eval_scores = scores || score_with_llm(proposal)
            unless eval_scores
              proposals = settings[:proposals]
              validate_proposals!(proposals: proposals)
              score_source = :fallback
              eval_scores = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h { |key| [key, proposals[:fallback_score]] }
              log.debug { "operation=evaluate_proposal proposal_id=#{proposal_id} reason=no_model_scores fallback_score=#{proposals[:fallback_score]}" }
            end
            proposal.evaluate!(scores: eval_scores, score_source: score_source)
            proposal_store.update(proposal)
            log.info "operation=evaluate_proposal proposal_id=#{proposal_id} extension=#{proposal.name} status=#{proposal.status} score_source=#{score_source}"
            { success: true, proposal: proposal.to_h, approved: proposal.status == :approved,
              auto_approved: proposal.auto_approvable? }
          end

          def list_proposals(status: nil, limit: nil, **)
            if limit.nil?
              limits = settings[:proposals]
              validate_proposals!(proposals: limits)
              limit = limits[:list_limit]
            end
            proposals = status ? proposal_store.by_status(status).first(limit) : proposal_store.recent(limit: limit)
            log.debug { "operation=list_proposals status=#{status || :all} limit=#{limit} returned=#{proposals.size}" }
            { success: true, proposals: proposals.map(&:to_h), count: proposals.size }
          end

          def proposal_stats(**)
            stats = proposal_store.stats
            log.debug { "operation=proposal_stats total=#{stats[:total]} statuses=#{stats[:by_status]}" }
            { success: true, stats: stats }
          end

          def get_proposal_object(id)
            proposal = proposal_store.get(id)
            log.debug { "operation=get_proposal_object proposal_id=#{id} found=#{!proposal.nil?}" }
            proposal
          end

          def persist_proposal(proposal)
            log.debug { "operation=persist_proposal proposal_id=#{proposal.id} status=#{proposal.status}" }
            proposal_store.update(proposal)
          end

          private

          def declared_interface(helpers:, runner_methods:, enrich:)
            return if helpers.nil? && runner_methods.nil?
            return false unless enrich == false

            helper_rows = declared_helpers(values: helpers.nil? ? [] : helpers)
            runner_rows = declared_methods(values: runner_methods.nil? ? [] : runner_methods)
            return false unless helper_rows && runner_rows && (helper_rows.any? || runner_rows.any?)

            { helpers: helper_rows, runner_methods: runner_rows }
          end

          def declared_helpers(values:)
            return unless values.is_a?(Array)

            rows = values.map do |value|
              item = declaration_fields(value: value, allowed: %i[name methods])
              next unless item && declaration_name?(value: item[:name])

              methods = declared_methods(values: item.fetch(:methods, []))
              { name: item[:name].dup, methods: methods } if methods
            end
            rows if unique_declaration?(rows: rows)
          end

          def declared_methods(values:)
            return unless values.is_a?(Array)

            rows = values.map do |value|
              item = declaration_fields(value: value, allowed: %i[name params])
              next unless item && declaration_name?(value: item[:name])

              params = item.fetch(:params, [])
              next unless params.is_a?(Array) && params.uniq == params && params.all? { |name| declaration_parameter?(value: name) }

              { name: item[:name].dup, params: params.map(&:dup) }
            end
            rows if unique_declaration?(rows: rows)
          end

          def declaration_fields(value:, allowed:)
            return unless value.is_a?(Hash) && value.keys.all? { |key| key.is_a?(String) || key.is_a?(Symbol) }

            keys = value.keys.map(&:to_sym)
            return unless keys.uniq.size == keys.size && keys.include?(:name) && (keys - allowed).empty?

            value.transform_keys(&:to_sym)
          end

          def unique_declaration?(rows:)
            rows.none?(nil) && rows.map { |row| row[:name] }.uniq.size == rows.size
          end

          def declaration_name?(value:)
            value.is_a?(String) && value.ascii_only? && value.match?(/\A[a-z][a-z0-9]*(?:_[a-z0-9]+)*\z/) &&
              Ripper.lex(value).dig(0, 1) == :on_ident
          end

          def declaration_parameter?(value:)
            value.is_a?(String) && value.ascii_only? && value.match?(/\A[a-z_][a-z0-9_]*\z/) && Ripper.lex(value).dig(0, 1) == :on_ident
          end

          def proposal_store
            current = @proposal_store.get
            return current if current

            # A slow initial rehydration must never replace a live store.
            created = Legion::Extensions::MindGrowth::Helpers::ProposalStore.new
            @proposal_store.compare_and_set(nil, created)
            @proposal_store.get
          end

          def derive_module_name(gem_name)
            gem_name.to_s.delete_prefix('lex-').split('-').map(&:capitalize).join
          end

          def suggest_category(targets:)
            actual = category_distribution
            total = targets.values.sum
            eligible = Legion::Extensions::MindGrowth::Helpers::Constants::CATEGORIES.select { |category| targets[category].positive? }
            eligible.max_by do |category|
              targets[category].fdiv(total) - actual.fetch(category, 0.0)
            end
          end

          def category_distribution
            proposals = proposal_store.all
            return {} if proposals.empty?

            total = proposals.size.to_f
            proposals.group_by(&:category).transform_values { |v| v.size / total }
          end

          def enrich_proposal(name, category, description)
            return {} unless llm_connected?

            data = model_json(
              prompt: enrichment_prompt(name, category, description),
              caller: { extension: 'lex-mind-growth', operation: 'propose', phase: 'capability',
                        class: Legion::Extensions::MindGrowth::Runners::Proposer.name },
              operation: :enrich_proposal, proposal_name: name
            )
            return {} unless data.is_a?(Hash)
            return {} unless %i[helpers runner_methods].all? { |key| data[key].nil? || (data[key].is_a?(Array) && data[key].all?(Hash)) }

            {
              metaphor:       data[:metaphor],
              rationale:      data[:rationale],
              helpers:        Array(data[:helpers]).map { |h| { name: h[:name].to_s, methods: Array(h[:methods]) } },
              runner_methods: Array(data[:runner_methods]).map do |r|
                { name: r[:name].to_s, params: Array(r[:params]).map(&:to_s), returns: r[:returns].to_s }
              end
            }
          end

          def enrichment_prompt(name, category, description)
            <<~PROMPT
              Design a LegionIO cognitive extension called "#{name}" in the #{category} category.
              Description: #{description}

              Return a JSON object (no markdown fencing) with these keys:
              - "metaphor": a one-sentence metaphor for how this extension works
              - "rationale": why this extension is needed (one sentence)
              - "helpers": array of objects with "name" (snake_case) and "methods" (array of objects with "name" and "params" array)
              - "runner_methods": array of objects with "name" (snake_case), "params" (array of strings), and "returns" (description string)

              Keep it focused: 1-2 helpers, 2-4 runner methods. Use in-memory state patterns.
            PROMPT
          end

          def score_with_llm(proposal)
            return nil unless llm_connected?

            data = model_json(
              prompt: scoring_prompt(proposal),
              caller: { extension: 'lex-mind-growth', operation: 'propose', phase: 'score',
                        class: Legion::Extensions::MindGrowth::Runners::Proposer.name },
              operation: :score_with_llm, proposal_id: proposal.id
            )
            return unless data.is_a?(Hash)

            Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.to_h do |dim|
              val = data[dim]
              return nil unless val.is_a?(Numeric) && val.finite?

              [dim, val.to_f.clamp(0.0, 1.0)]
            end
          end

          def scoring_prompt(proposal)
            <<~PROMPT
              Score this proposed LegionIO cognitive extension on five dimensions.
              Each score must be a float between 0.0 and 1.0.

              Extension: #{proposal.name}
              Category: #{proposal.category}
              Description: #{proposal.description}
              #{"Metaphor: #{proposal.metaphor}" if proposal.metaphor}
              #{"Rationale: #{proposal.rationale}" if proposal.rationale}
              Helpers: #{proposal.helpers.map { |h| h[:name] }.join(', ').then { |s| s.empty? ? 'none' : s }}
              Runner methods: #{proposal.runner_methods.map { |r| r[:name] }.join(', ').then { |s| s.empty? ? 'none' : s }}

              Scoring dimensions:
              - novelty: How unique is this extension relative to existing cognitive capabilities?
              - fit: How well does it fill a gap in the current extension ecosystem?
              - cognitive_value: How much does it add to the cognitive architecture?
              - implementability: How feasible is it to implement with current infrastructure?
              - composability: How well does it compose with other extensions?

              Return ONLY a JSON object (no markdown fencing) with these five keys and float values:
              {"novelty": 0.0, "fit": 0.0, "cognitive_value": 0.0, "implementability": 0.0, "composability": 0.0}
            PROMPT
          end

          def check_redundancy(name, description, semantic: true)
            existing = proposal_store.all
            return { redundant: false } if existing.empty?

            exact = existing.find { |p| p.name == name }
            return { redundant: true, similar_to: exact.name, score: 1.0 } if exact
            return { redundant: false } unless semantic

            check_redundancy_with_llm(name, description, existing) || { redundant: false }
          end

          def check_redundancy_with_llm(name, description, existing)
            return nil unless llm_connected?

            proposals = settings[:proposals]
            validate_proposals!(proposals: proposals)
            threshold = proposals[:redundancy_threshold]
            candidates = existing.last(proposals[:redundancy_candidate_limit]).map { |p| { name: p.name, description: p.description } }
            data = model_json(
              prompt: redundancy_prompt(name, description, candidates, threshold: threshold),
              caller: { extension: 'lex-mind-growth', operation: 'propose', phase: 'validate',
                        class: Legion::Extensions::MindGrowth::Runners::Proposer.name },
              operation: :check_redundancy_with_llm, proposal_name: name
            )
            return unless data.is_a?(Hash) && data[:score].is_a?(Numeric) && data[:score].finite?

            score = data[:score].to_f.clamp(0.0, 1.0)
            {
              redundant:  score >= threshold,
              similar_to: data[:similar_to],
              score:      score
            }
          end

          def redundancy_prompt(name, description, candidates, threshold:)
            list = candidates.map { |c| "- #{c[:name]}: #{c[:description]}" }.join("\n")
            <<~PROMPT
              Determine if a proposed extension is redundant with any existing proposal.

              Proposed extension:
              - Name: #{name}
              - Description: #{description}

              Existing proposals:
              #{list}

              Return ONLY a JSON object (no markdown fencing) with:
              - "redundant": true/false (true if the proposed extension substantially overlaps an existing one)
              - "similar_to": name of the most similar existing proposal (or null if not redundant)
              - "score": float 0.0-1.0 measuring semantic similarity (>= #{threshold} means redundant)
            PROMPT
          end
        end
      end
    end
  end
end
