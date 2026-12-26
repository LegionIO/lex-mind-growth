# frozen_string_literal: true

require 'legion/logging'

require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'
require 'legion/extensions/mind_growth/helpers/fitness_evaluator'
require 'legion/extensions/mind_growth/helpers/constants'
require 'legion/extensions/mind_growth/runners/proposer'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Validator
          include Legion::Logging::Helper

          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          extend self

          def validate_proposal(proposal_id:, **)
            proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
            return { success: false, error: :not_found } unless proposal

            issues = []
            issues << 'missing name'        if proposal.name.nil? || proposal.name.empty?
            issues << 'missing module_name' if proposal.module_name.nil? || proposal.module_name.empty?
            issues << 'missing category'    unless Legion::Extensions::MindGrowth::Helpers::Constants::CATEGORIES.include?(proposal.category&.to_sym)
            issues << 'missing description' if proposal.description.nil? || proposal.description.empty?

            log.debug { "operation=validate_proposal proposal_id=#{proposal_id} valid=#{issues.empty?} issues=#{issues.join(',')}" }
            { success: issues.empty?, valid: issues.empty?, issues: issues, proposal_id: proposal_id }
          end

          def validate_scores(scores:, **)
            issues = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.filter_map do |dimension|
              score_issue(dimension: dimension, value: scores[dimension])
            end
            log.debug { "operation=validate_scores valid=#{issues.empty?} issues=#{issues.size}" }
            { success: issues.empty?, valid: issues.empty?, issues: issues }
          end

          def validate_fitness(extensions:, **)
            evolution = settings[:evolution]
            ranked = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.rank(extensions: extensions, evolution: evolution)
            prune = ranked.count { |row| row[:fitness] < evolution[:prune_threshold] }
            weak = ranked.count { |row| row[:fitness] < evolution[:improvement_threshold] }
            log.debug { "operation=validate_fitness extensions=#{ranked.size} prune_candidates=#{prune} improvement_candidates=#{weak - prune}" }
            { success: true, ranked: ranked, prune_candidates: prune, improvement_candidates: weak - prune }
          end

          private

          def score_issue(dimension:, value:)
            return "missing #{dimension}" if value.nil?
            return if unit?(value: value)

            "#{dimension} out of range (#{value})"
          end
        end
      end
    end
  end
end
