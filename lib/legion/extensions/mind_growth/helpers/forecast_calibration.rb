# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Replay only grades computed from prospective, independently observed
        # human questions. Each call covers one task, one relationship and one focus.
        class ForecastCalibration
          MISS_LIMIT = 2
          RECOVERY_HITS = 2
          MAX_GRADES = 256
          LABEL = /\A[a-z][a-z0-9_]{0,63}\z/
          REFERENCE = /\A[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}\z/

          def initialize(focus:, **)
            @focus = focus.to_s.dup if focus.is_a?(String) || focus.is_a?(Symbol)
            @mode = :eligible
            @reason = :monitoring
            @misses = 0
            @recovery = 0
            @live = 0
            @withheld = 0
          end

          def assess(grades:, **)
            unless @focus&.ascii_only? && LABEL.match?(@focus) && grades.is_a?(Array) && grades.size <= MAX_GRADES
              return { success: false, mode: :shadow, reason: :invalid_input }
            end

            seen = {}
            grades.each do |grade|
              next unless relevant?(grade)

              ids = grade.values_at(:id, :forecast_id)
              next if ids.any? { |id| seen.key?(id) }

              ids.each { |id| seen[id] = true }
              grade[:predicted] ? score_prediction(grade[:hit]) : score_withheld(grade[:candidate_hit])
            end

            { success: true, focus: @focus, mode: @mode, reason: @reason, evaluated: @live, withheld: @withheld,
              miss_limit: MISS_LIMIT, recovery_hits: RECOVERY_HITS, hits_needed: @mode == :shadow ? RECOVERY_HITS - @recovery : 0 }
          end

          private

          def relevant?(grade)
            return false unless grade.is_a?(Hash) && grade[:candidate] == @focus
            return false unless grade[:id] != grade[:forecast_id] && grade.values_at(:id, :forecast_id).all? do |id|
              id.is_a?(String) && id.ascii_only? && REFERENCE.match?(id)
            end
            return false unless [true, false].include?(grade[:candidate_hit])

            return grade[:hit].nil? if grade[:predicted].nil?

            grade[:predicted] == @focus && grade[:hit] == grade[:candidate_hit]
          end

          def score_prediction(hit)
            @live += 1
            # A previously opened thread may finish late. It cannot count as
            # a prospective test of a pause that had not happened yet.
            return if @mode == :shadow

            @misses = hit ? 0 : @misses + 1
            return if @misses < MISS_LIMIT

            @mode = :shadow
            @reason = :repeated_misses
          end

          def score_withheld(hit)
            # Compaction can remove the misses that originally started the pause.
            if @live.zero? && @withheld.zero?
              @mode = :shadow
              @reason = :revalidating
            end
            @withheld += 1
            return unless @mode == :shadow

            @recovery = hit ? @recovery + 1 : 0
            return if @recovery < RECOVERY_HITS

            @mode = :eligible
            @reason = :requalified
            @misses = @recovery = 0
          end
        end
      end
    end
  end
end
