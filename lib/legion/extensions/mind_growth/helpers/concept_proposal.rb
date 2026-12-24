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
            rationale scores score_source manual_decision status unavailable_stage origin created_at evaluated_at built_at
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
            @score_source   = nil
            @manual_decision = nil
            @unavailable_stage = nil
            @status         = :proposed
            @origin         = origin
            @created_at     = Time.now.utc
            @evaluated_at   = nil
            @built_at       = nil
          end

          def evaluate!(values = nil, scores: values, score_source: :supplied, **dimensions)
            raise ArgumentError, 'invalid proposal score source' unless %i[supplied model fallback].include?(score_source)

            # Older callers pass a positional hash or the five dimensions as keywords.
            scores = dimensions if scores.nil?
            governance = settings[:governance]
            validate_governance!(governance: governance)
            approved = meets_threshold?(scores: scores, threshold: governance[:min_dimension_score])
            @scores       = scores
            @score_source = score_source
            @evaluated_at = Time.now.utc
            @unavailable_stage = nil
            @status = approved && @manual_decision != :rejected ? :approved : :rejected
          end

          # An operator decision is distinct from a model score and a quorum.
          # Only another explicit decision can release a manual rejection.
          def review!(decision:, **)
            raise ArgumentError, 'invalid proposal decision' unless %i[approved rejected].include?(decision)

            @manual_decision = decision
            transition!(decision)
          end

          def passing_evaluation?
            governance = settings[:governance]
            validate_governance!(governance: governance)
            return false unless %i[supplied model].include?(@score_source)

            meets_threshold?(scores: @scores, threshold: governance[:min_dimension_score])
          end

          def auto_approvable?
            governance = settings[:governance]
            validate_governance!(governance: governance)
            return false unless @status == :approved
            # Legacy fallback scores were strictly below the original automatic floor.
            return false unless %i[supplied model legacy_unknown].include?(@score_source)

            meets_threshold?(scores: @scores, threshold: governance[:auto_approve_threshold])
          end

          def transition!(new_status, unavailable_stage: nil, **)
            new_status = new_status.to_sym
            unless Legion::Extensions::MindGrowth::Helpers::Constants::PROPOSAL_STATUSES.include?(new_status)
              raise ArgumentError, "invalid status: #{new_status} (valid: #{Legion::Extensions::MindGrowth::Helpers::Constants::PROPOSAL_STATUSES.join(', ')})"
            end

            return if @manual_decision == :rejected && new_status != :rejected

            @status = new_status
            @unavailable_stage = new_status == :build_failed ? unavailable_stage : nil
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
            proposal.instance_variable_set(:@score_source,   restored_score_source(record: h))
            restore_status(proposal: proposal, record: h)
            proposal.instance_variable_set(:@origin,         h[:origin]&.to_sym || :proposer)
            proposal.instance_variable_set(:@created_at,     h[:created_at] ? Time.parse(h[:created_at].to_s) : Time.now.utc)
            proposal.instance_variable_set(:@evaluated_at,   h[:evaluated_at] ? Time.parse(h[:evaluated_at].to_s) : nil)
            proposal.instance_variable_set(:@built_at,       h[:built_at] ? Time.parse(h[:built_at].to_s) : nil)
            proposal
          end

          def self.restore_status(proposal:, record:)
            decision = %i[approved rejected].find { |key| key.to_s == record[:manual_decision].to_s }
            proposal.instance_variable_set(:@manual_decision, decision)
            proposal.instance_variable_set(:@status, decision == :rejected ? :rejected : record[:status]&.to_sym || :proposed)
            return unless proposal.status == :build_failed && record[:unavailable_stage].is_a?(Hash)

            stage = record[:unavailable_stage].transform_keys(&:to_sym).slice(:stage, :reason)
            proposal.instance_variable_set(:@unavailable_stage, stage.transform_values { |value| value.to_s.to_sym })
          end
          private_class_method :restore_status

          def self.restored_score_source(record:)
            # Older records cannot distinguish a uniform evaluation from a fallback.
            return :legacy_unknown if !record.key?(:score_source) && record[:scores]&.any?

            %i[supplied model fallback legacy_unknown].find { |key| key.to_s == record[:score_source].to_s }
          end
          private_class_method :restored_score_source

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
