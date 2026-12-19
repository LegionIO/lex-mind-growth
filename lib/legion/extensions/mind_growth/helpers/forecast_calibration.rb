# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/analysis_settings'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Replay only grades computed from prospective, independently observed
        # human questions. Each call covers one task, one relationship and one focus.
        module ForecastCalibration
          LABEL = /\A[a-z][a-z0-9_]{0,63}\z/
          REFERENCE = /\A[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}\z/

          class << self
            def assess(focus:, grades:, **)
              policy = Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.forecast_calibration
              focus = focus.to_s.dup if focus.is_a?(Symbol) || focus.is_a?(String)
              unless focus.is_a?(String) && focus.ascii_only? && LABEL.match?(focus) && grades.is_a?(Array) && grades.size <= policy[:max_grades]
                return { success: false, mode: :shadow, reason: :invalid_input }
              end

              state = { mode: :eligible, reason: :monitoring, misses: 0, recovery: 0, evaluated: 0, withheld: 0 }
              replay(focus: focus, grades: grades, state: state, policy: policy)
              { success: true, focus: focus, mode: state[:mode], reason: state[:reason], evaluated: state[:evaluated], withheld: state[:withheld],
                miss_limit: policy[:miss_limit], recovery_hits: policy[:recovery_hits],
                hits_needed: state[:mode] == :shadow ? policy[:recovery_hits] - state[:recovery] : 0 }
            end

            private

            def replay(focus:, grades:, state:, policy:)
              seen = {}
              grades.each do |grade|
                next unless relevant?(grade: grade, focus: focus)

                ids = grade.values_at(:id, :forecast_id)
                next if ids.any? { |id| seen.key?(id) }

                ids.each { |id| seen[id] = true }
                if grade[:predicted]
                  score_prediction(state: state, hit: grade[:hit], limit: policy[:miss_limit])
                else
                  score_withheld(state: state, hit: grade[:candidate_hit], required: policy[:recovery_hits])
                end
              end
            end

            def relevant?(grade:, focus:)
              return false unless grade.is_a?(Hash) && grade[:candidate] == focus
              return false unless grade[:id] != grade[:forecast_id] && grade.values_at(:id, :forecast_id).all? do |id|
                id.is_a?(String) && id.ascii_only? && REFERENCE.match?(id)
              end
              return false unless [true, false].include?(grade[:candidate_hit])

              return grade[:hit].nil? if grade[:predicted].nil?

              grade[:predicted] == focus && grade[:hit] == grade[:candidate_hit]
            end

            def score_prediction(state:, hit:, limit:)
              state[:evaluated] += 1
              # A previously opened thread may finish late. It cannot count as
              # a prospective test of a pause that had not happened yet.
              return if state[:mode] == :shadow

              state[:misses] = hit ? 0 : state[:misses] + 1
              return if state[:misses] < limit

              state[:mode] = :shadow
              state[:reason] = :repeated_misses
            end

            def score_withheld(state:, hit:, required:)
              # Compaction can remove the misses that originally started the pause.
              if state[:evaluated].zero? && state[:withheld].zero?
                state[:mode] = :shadow
                state[:reason] = :revalidating
              end
              state[:withheld] += 1
              return unless state[:mode] == :shadow

              state[:recovery] = hit ? state[:recovery] + 1 : 0
              return if state[:recovery] < required

              state[:mode] = :eligible
              state[:reason] = :requalified
              state[:misses] = state[:recovery] = 0
            end
          end
        end
      end
    end
  end
end
