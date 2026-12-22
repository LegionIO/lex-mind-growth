# frozen_string_literal: true

require 'time'
require 'securerandom'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        class ConceptProposal
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          FIELDS = %i[
            id name module_name category description metaphor helpers runner_methods
            rationale scores status origin created_at evaluated_at built_at
          ].freeze

          attr_reader(*FIELDS)
          attr_writer :origin, :rationale

          def initialize(name:, module_name:, category:, description:, metaphor: nil, helpers: [], # rubocop:disable Metrics/ParameterLists
                         runner_methods: [], rationale: nil, origin: :proposer, **)
            @id             = SecureRandom.uuid
            @name           = name
            @module_name    = module_name
            @category       = category.to_sym
            @description    = description
            @metaphor       = metaphor
            @helpers        = helpers         # array of { name:, methods: [] }
            @runner_methods = runner_methods  # array of { name:, params: [], returns: '' }
            @rationale      = rationale
            @scores         = {}              # { novelty: 0.0..1.0, fit: 0.0..1.0, ... }
            @status         = :proposed
            @origin         = origin
            @created_at     = Time.now.utc
            @evaluated_at   = nil
            @built_at       = nil
          end

          def evaluate!(scores)
            governance = settings[:governance]
            validate_governance!(governance: governance)
            approved = meets_threshold?(scores: scores, threshold: governance[:min_dimension_score])
            @scores       = scores
            @evaluated_at = Time.now.utc
            @status       = approved ? :approved : :rejected
          end

          def passing_evaluation?
            governance = settings[:governance]
            validate_governance!(governance: governance)
            meets_threshold?(scores: @scores, threshold: governance[:min_dimension_score])
          end

          def auto_approvable?
            governance = settings[:governance]
            validate_governance!(governance: governance)
            meets_threshold?(scores: @scores, threshold: governance[:auto_approve_threshold])
          end

          def transition!(new_status)
            new_status = new_status.to_sym
            unless Legion::Extensions::MindGrowth::Helpers::Constants::PROPOSAL_STATUSES.include?(new_status)
              raise ArgumentError, "invalid status: #{new_status} (valid: #{Legion::Extensions::MindGrowth::Helpers::Constants::PROPOSAL_STATUSES.join(', ')})"
            end

            @status   = new_status
            @built_at = Time.now.utc if new_status == :passing
          end

          def self.from_h(hash)
            h = hash.transform_keys(&:to_sym)
            proposal = allocate
            proposal.instance_variable_set(:@id,             h[:id])
            proposal.instance_variable_set(:@name,           h[:name])
            proposal.instance_variable_set(:@module_name,    h[:module_name])
            proposal.instance_variable_set(:@category,       h[:category]&.to_sym)
            proposal.instance_variable_set(:@description,    h[:description])
            proposal.instance_variable_set(:@metaphor,       h[:metaphor])
            proposal.instance_variable_set(:@helpers,        h[:helpers] || [])
            proposal.instance_variable_set(:@runner_methods, h[:runner_methods] || [])
            proposal.instance_variable_set(:@rationale,      h[:rationale])
            proposal.instance_variable_set(:@scores,         (h[:scores] || {}).transform_keys(&:to_sym))
            proposal.instance_variable_set(:@status,         h[:status]&.to_sym || :proposed)
            proposal.instance_variable_set(:@origin,         h[:origin]&.to_sym || :proposer)
            proposal.instance_variable_set(:@created_at,     h[:created_at] ? Time.parse(h[:created_at].to_s) : Time.now.utc)
            proposal.instance_variable_set(:@evaluated_at,   h[:evaluated_at] ? Time.parse(h[:evaluated_at].to_s) : nil)
            proposal.instance_variable_set(:@built_at,       h[:built_at] ? Time.parse(h[:built_at].to_s) : nil)
            proposal
          end

          def to_h
            FIELDS.to_h { |f| [f, send(f)] }
          end

          private

          def meets_threshold?(scores:, threshold:)
            Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS.all? do |dimension|
              value = scores[dimension]
              unit?(value: value) && value >= threshold
            end
          end
        end
      end
    end
  end
end
