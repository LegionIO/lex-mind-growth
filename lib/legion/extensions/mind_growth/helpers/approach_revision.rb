# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/validation'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Self supplies a scoped selection. Learning has linked independent
        # receipts and Synapse owns the benefit estimates. No history is kept.
        class ApproachRevision
          include Legion::Extensions::MindGrowth::Helpers::Validation

          DIGEST = /\A[0-9a-f]{64}\z/
          LABEL = /\A[a-z][a-z0-9_.-]{0,63}\z/

          def initialize(need:, decision:, policy:, **)
            validate_counts!(section: :approach_revision, values: policy, keys: %i[min_unhelpful max_options max_scores max_receipts])
            @policy = policy
            @need = need
            @decision = decision
          end

          def recommend(**)
            return { success: false, candidate: nil, reason: :invalid_selection } unless matching_need?
            return { success: true, candidate: nil, reason: :preferred_approach } if @need[:preferred_approach]
            return { success: true, candidate: nil, reason: :no_benefit_decision } unless @decision[:reason] == :human_benefit

            rows = @decision[:scores].select { |row| row[:need_id] == @need[:id] }
            return { success: true, candidate: nil, reason: :direct_feedback } if rows.any? { |row| direct_feedback?(row: row) }
            return { success: false, candidate: nil, reason: :invalid_scores } unless valid_scores?(rows: rows)

            current = rows.find { |row| row[:approach] == @decision[:approach] }
            return { success: true, candidate: nil, reason: :insufficient_evidence } unless repeated_misses?(row: current)

            alternative = rows.select { |row| untried?(row: row, current: current) }.max_by { |row| row[:score] }
            return { success: true, candidate: nil, reason: :no_alternative } unless alternative

            { success: true, candidate: { need_id: @need[:id].dup, previous_approach: current[:approach].dup,
                                          approach: alternative[:approach].dup, reason: :revised_after_feedback,
                                          outcome_ids: current[:outcome_ids].map(&:dup) } }
          end

          private

          def matching_need?
            return false unless @need.is_a?(Hash) && @decision.is_a?(Hash) && @decision[:status] == :chosen && current_need?
            return false unless digest?(value: @need[:scope]) && digest?(value: @need[:id]) && @decision[:need_id] == @need[:id]
            return false unless ids?(values: @need[:evidence_ids]) && @need[:evidence_ids].any?
            return false unless @need.values_at(:scope, :domain, :focus, :evidence_ids) == @decision.values_at(:scope, :domain, :focus, :evidence_ids)

            valid_options?
          end

          def current_need?
            return false unless @need[:status] == 'proposed' && %w[explicit inferred].include?(@need[:source])
            return false unless %w[need opportunity].include?(@need[:kind])
            return false if @need.key?(:explicit) && @need[:explicit] != (@need[:source] == 'explicit')
            return false if @need.values_at(:revoked, :withdrawn, :resolved, :temporary, :replayed, :internal, :generated, :quoted, :forwarded).any?

            label?(value: @need[:domain]) && label?(value: @need[:focus])
          end

          def valid_options?
            options = @need[:options]
            scores = @decision[:scores]
            options.is_a?(Array) && options.size <= @policy[:max_options] && options.all? { |item| label?(value: item) } &&
              options.uniq == options && options.include?(@decision[:approach]) && ids?(values: @decision[:outcome_ids]) &&
              scores.is_a?(Array) && scores.size <= @policy[:max_scores] && scores.all?(Hash)
          end

          def direct_feedback?(row:)
            count = row[:benefit][:same_topic] if row[:benefit].is_a?(Hash)
            row[:declined] || (count.is_a?(Integer) && count.positive?)
          end

          def valid_scores?(rows:)
            return false unless rows.map { |row| row[:approach] } == @need[:options]
            return false unless rows.all? { |row| valid_score?(row: row) }

            rows.flat_map { |row| row[:outcome_ids] } == @decision[:outcome_ids]
          end

          def valid_score?(row:)
            return false unless ids?(values: row[:outcome_ids])
            return false if %i[scope domain focus].any? { |field| row.key?(field) && row[field] != @need[field] }
            return false unless unit?(value: row[:priority]) && row[:priority].positive? && row[:priority] == @need.fetch(:priority, @need[:confidence])

            score = row[:score]
            score.is_a?(Numeric) && score.real? && score.finite? && !score.negative? && valid_counts?(row: row)
          end

          def valid_counts?(row:)
            benefit, technical = row.values_at(:benefit, :technical)
            return false unless benefit.is_a?(Hash) && technical.is_a?(Hash)
            return false unless unit?(value: benefit[:estimate]) && unit?(value: technical[:competence])
            return false unless [true, false].include?(row[:awaiting_feedback]) && row[:declined] == false && benefit[:declined] == false

            counts = benefit.values_at(:reports, :same_topic, :helpful) + technical.values_at(:attempts, :successes)
            return false unless counts.all? { |count| count.is_a?(Integer) && count.between?(0, @policy[:max_receipts]) }

            reports, direct, helpful, attempts, successes = counts
            # A narrower Synapse window can hide a grade while Self still
            # cites its receipt. A revision requires all grades to be visible.
            direct <= reports && helpful <= reports && reports <= successes && successes <= attempts &&
              row[:outcome_ids].size.between?(reports + attempts, successes + attempts)
          end

          def repeated_misses?(row:)
            reports = row[:benefit][:reports]
            row[:score].positive? && !row[:awaiting_feedback] && row[:benefit][:helpful].zero? &&
              reports >= @policy[:min_unhelpful] && reports == row[:technical][:attempts]
          end

          def untried?(row:, current:)
            !row[:awaiting_feedback] && row[:technical][:attempts].zero? &&
              row[:score].positive? && row[:benefit][:estimate] > current[:benefit][:estimate]
          end

          def ids?(values:)
            values.is_a?(Array) && values.size <= @policy[:max_receipts] && values.all? { |id| digest?(value: id) } && values.uniq == values
          end

          def digest?(value:)
            value.is_a?(String) && value.bytesize == 64 && value.ascii_only? && DIGEST.match?(value)
          end

          def label?(value:)
            value.is_a?(String) && value.bytesize <= 64 && value.ascii_only? && (LABEL.match?(value) || DIGEST.match?(value))
          end
        end
      end
    end
  end
end
