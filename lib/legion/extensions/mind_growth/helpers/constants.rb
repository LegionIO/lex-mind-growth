# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module Constants
          # Proposal status lifecycle
          PROPOSAL_STATUSES = %i[
            proposed evaluating approved rejected building testing passing wired active degraded pruned build_failed
          ].freeze

          # Cognitive categories
          CATEGORIES = %i[cognition perception introspection safety communication memory motivation coordination].freeze

          REQUIREMENT_CATEGORIES = {
            attention:           :perception,
            global_workspace:    :cognition,
            broadcasting:        :communication,
            working_memory:      :memory,
            consciousness:       :introspection,
            prediction:          :cognition,
            free_energy:         :cognition,
            predictive_coding:   :cognition,
            belief_revision:     :cognition,
            active_inference:    :cognition,
            error_monitoring:    :safety,
            intuition:           :cognition,
            dual_process:        :cognition,
            inhibition:          :safety,
            executive_function:  :cognition,
            cognitive_control:   :cognition,
            emotion:             :introspection,
            somatic_marker:      :introspection,
            interoception:       :perception,
            appraisal:           :introspection,
            embodied_simulation: :perception,
            episodic_buffer:     :memory,
            cognitive_load:      :introspection
          }.freeze

          # Evaluation dimensions
          EVALUATION_DIMENSIONS = %i[novelty fit cognitive_value implementability composability].freeze

          # Governance
          GOVERNANCE_STATUSES = %i[pending approved rejected expired].freeze

          # Risk assessment
          RISK_TIERS = %i[low medium high critical].freeze
          RISK_RECOMMENDATIONS = {
            low:      :auto_approve,
            medium:   :governance,
            high:     :human_required,
            critical: :blocked
          }.freeze
        end
      end
    end
  end
end
