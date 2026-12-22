# frozen_string_literal: true

require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # A bounded projection of one relationship's verified, task-specific history.
        # Nothing here retains evidence between calls or grants authority to act.
        module Practice
          extend Legion::Settings::Helper
          extend Legion::Extensions::MindGrowth::Helpers::Validation

          LABEL = /\A[a-z][a-z0-9_.-]{0,63}\z/
          EVENT_ID = /\A[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}\z/

          class << self
            def recommend(task:, outcomes:, now:, consumed_ids: [], **)
              practice = settings[:practice]
              validate_counts!(section: :practice, values: practice,
                               keys: %i[history_limit window_seconds attempt_limit citation_limit min_failures])
              unless practice[:attempt_limit].between?(practice[:min_failures], practice[:history_limit])
                raise ArgumentError, 'practice requires min_failures <= attempt_limit <= history_limit'
              end

              task = token(task, LABEL)
              now = timestamp(now)
              unless task && now && outcomes.is_a?(Array) && consumed_ids.is_a?(Array) && consumed_ids.size <= practice[:history_limit]
                return { success: false, candidate: nil, error: :invalid_input }
              end

              consumed = consumed_ids.to_h { |id| [token(id, EVENT_ID), true] }
              return { success: false, candidate: nil, error: :invalid_input } if consumed.key?(nil)

              records = outcomes.last(practice[:history_limit]).filter_map { |row| observation(row, task) }
              return { success: false, candidate: nil, error: :mixed_scope } if records.map { |record| record[:scope] }.uniq.size > 1

              best = best_candidate(records, now, consumed, practice)
              return { success: true, candidate: nil, reason: :insufficient_evidence } unless best

              { success: true, candidate: best }
            end

            private

            def token(value, pattern)
              return unless value.is_a?(String) || value.is_a?(Symbol)

              text = value.to_s
              text.dup if text.bytesize <= 128 && text.ascii_only? && pattern.match?(text)
            end

            def timestamp(value)
              value = value.to_f if value.is_a?(Time)
              return unless value.is_a?(Integer) || value.is_a?(Float)

              value if value.finite? && value >= 0
            end

            def observation(row, task)
              return unless row.is_a?(Hash) && token(row[:task], LABEL) == task
              return unless eligible?(row)

              id = token(row[:id], EVENT_ID)
              method = token(row[:method], LABEL)
              focus = token(row.fetch(:focus, method), LABEL)
              at = timestamp(row[:at])
              return unless id && method && focus && at

              { id: id, task: task, method: method, focus: focus, at: at, success: row[:success],
                scope: row.values_at(:agent_id, :identity, :generation) }
            end

            # The caller supplies independently verified trials. Never turn an
            # echoed recommendation or an internal run into evidence of a deficit.
            def eligible?(row)
              return false if row[:internal] || row[:replayed] || [:self, 'self'].include?(row[:origin])
              return false unless row.fetch(:verified, true) == true && [:verified, 'verified'].include?(row.fetch(:source, :verified))

              [true, false].include?(row[:success])
            end

            # Replays cannot freshen an old failure. An ID with conflicting outcomes
            # cannot serve as evidence for either result.
            def distinct_trials(records)
              records.group_by { |row| row[:id] }.values.filter_map do |copies|
                next unless copies.uniq { |copy| copy.values_at(:method, :focus, :success) }.one?

                copies.min_by { |copy| copy[:at] }
              end
            end

            def best_candidate(records, now, consumed, practice)
              current = distinct_trials(records).select { |record| record[:at].between?(now - practice[:window_seconds], now) }
              options = current.group_by { |record| record.values_at(:method, :focus) }.values.filter_map do |trials|
                candidate_for(trials, consumed, practice)
              end
              options.min_by { |candidate| [-candidate[:priority], -candidate[:latest_at], candidate[:target], candidate[:focus]] }
            end

            def candidate_for(trials, consumed, practice)
              recent = trials.sort_by { |row| [row[:at], row[:id]] }.last(practice[:attempt_limit])
              # The last verified recovery or cited event closes the earlier episode.
              # Equal timestamps cannot establish a new failure after that boundary.
              boundary = trials.select { |row| row[:success] || consumed.key?(row[:id]) }.max_by { |row| row[:at] }
              failures = boundary ? recent.select { |row| row[:at] > boundary[:at] } : recent
              return if failures.length < practice[:min_failures]

              last = failures.last
              successes = recent.count { |row| row[:success] }
              {
                task:         last[:task],
                target:       last[:method],
                focus:        last[:focus],
                action:       'practice_method',
                evidence_ids: failures.last(practice[:citation_limit]).map { |row| row[:id] },
                latest_at:    last[:at],
                attempts:     recent.length,
                failures:     recent.length - successes,
                accuracy:     successes.fdiv(recent.length).round(4),
                priority:     failures.length.fdiv(recent.length + 1).round(4)
              }
            end
          end
        end
      end
    end
  end
end
