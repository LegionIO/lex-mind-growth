# frozen_string_literal: true

require 'legion/logging'

require 'legion/extensions/mind_growth/helpers/composition_map'
require 'legion/settings/helper'
require 'legion/extensions/mind_growth/helpers/typed_composition'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Composer
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          extend self

          # Category adjacency used for heuristic suggestions
          CATEGORY_FLOW = [
            %i[perception cognition],
            %i[cognition memory],
            %i[cognition introspection],
            %i[memory cognition],
            %i[introspection safety],
            %i[motivation cognition],
            %i[cognition communication],
            %i[communication coordination]
          ].freeze

          def add_composition(source_extension:, output_key:, target_extension:, target_method:,
                              transform: nil, **)
            result = Legion::Extensions::MindGrowth::Helpers::CompositionMap.add_rule(
              source_extension: source_extension,
              output_key:       output_key,
              target_extension: target_extension,
              target_method:    target_method,
              transform:        transform
            )
            log.info "operation=add_composition rule_id=#{result[:rule_id]} source=#{source_extension} key=#{output_key} " \
                     "target=#{target_extension} method=#{target_method}"
            result
          end

          def remove_composition(rule_id:, **)
            result = Legion::Extensions::MindGrowth::Helpers::CompositionMap.remove_rule(rule_id: rule_id)
            if result[:success]
              log.info "operation=remove_composition rule_id=#{rule_id} status=removed"
            else
              log.debug { "operation=remove_composition rule_id=#{rule_id} decision=skip reason=not_found" }
            end
            { success: result[:success] }
          end

          def evaluate_output(source_extension:, output:, **)
            matches = Legion::Extensions::MindGrowth::Helpers::CompositionMap.match_output(
              source_extension: source_extension,
              output:           output
            )

            dispatches = matches.map do |match|
              rule  = match[:rule]
              value = match[:matched_value]
              input = rule[:transform] ? rule[:transform].call(value) : value

              { target_extension: rule[:target_extension],
                target_method:    rule[:target_method],
                input:            input }
            end

            log.debug { "operation=evaluate_output source=#{source_extension} dispatches=#{dispatches.size}" }
            { success: true, dispatches: dispatches, count: dispatches.size }
          end

          def composition_stats(**)
            stats = Legion::Extensions::MindGrowth::Helpers::CompositionMap.stats
            log.debug { "operation=composition_stats rules=#{stats[:total_rules]} sources=#{stats[:by_source].size} targets=#{stats[:by_target].size}" }
            { success: true, **stats }
          end

          def suggest_compositions(extensions:, inventory: nil, evidence: nil, **)
            if inventory || evidence
              return Legion::Extensions::MindGrowth::Helpers::TypedComposition.new(limits: settings[:assessment_limits])
                                                                              .suggest(inventory: inventory, evidence: evidence)
            end
            suggestions = heuristic_suggestions(Array(extensions))
            log.debug { "operation=suggest_compositions suggestions=#{suggestions.size}" }
            { success: true, suggestions: suggestions, count: suggestions.size }
          end

          def list_compositions(**)
            rules = Legion::Extensions::MindGrowth::Helpers::CompositionMap.all_rules
            log.debug { "operation=list_compositions count=#{rules.size}" }
            { success: true, rules: rules, count: rules.size }
          end

          private

          def heuristic_suggestions(extensions)
            ext_by_category = {}
            extensions.each do |ext|
              cat = (ext[:category] || :cognition).to_sym
              (ext_by_category[cat] ||= []) << ext
            end

            suggestions = []
            CATEGORY_FLOW.each do |src_cat, tgt_cat|
              src_exts = ext_by_category[src_cat] || []
              tgt_exts = ext_by_category[tgt_cat] || []

              src_exts.each do |src|
                tgt_exts.each do |tgt|
                  suggestions << {
                    source_extension: src[:name] || src[:extension_name],
                    output_key:       :result,
                    target_extension: tgt[:name] || tgt[:extension_name],
                    target_method:    :process,
                    rationale:        "#{src_cat} -> #{tgt_cat} flow"
                  }
                end
              end
            end

            suggestions
          end
        end
      end
    end
  end
end
