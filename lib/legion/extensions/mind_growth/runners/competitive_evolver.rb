# frozen_string_literal: true

require 'legion/logging'
require 'concurrent/map'
require 'securerandom'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'
require 'legion/extensions/mind_growth/helpers/fitness_evaluator'
require 'legion/extensions/mind_growth/runners/evolver'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module CompetitiveEvolver
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          extend self

          COMPETITION_STATUSES  = %i[pending active evaluating decided cancelled].freeze
          ACTIVE_STATUSES       = %i[pending active evaluating].freeze
          # The published 0.3.5 value remains available to older callers.
          MIN_TRIAL_ITERATIONS = 10
          @competitions = Concurrent::Map.new

          def create_competition(gap:, proposal_ids:, **)
            ids = Array(proposal_ids).uniq(&:to_s)
            return { success: false, reason: :insufficient_competitors } if ids.size < 2
            return { success: false, reason: :invalid_competitors } if ids.any? { |id| id.to_s.strip.empty? }

            competition_id = SecureRandom.uuid
            competition = {
              id:           competition_id,
              gap:          gap.to_s,
              proposal_ids: ids.freeze,
              status:       :pending,
              trials:       {}.freeze,
              winner:       nil,
              created_at:   Time.now.utc,
              decided_at:   nil
            }

            @competitions[competition_id] = competition.freeze
            log.info "operation=create_competition competition_id=#{competition_id} competitors=#{ids.size}"
            { success: true, competition_id: competition_id, gap: gap.to_s, competitors: ids.size }
          end

          def run_trial(competition_id:, extension:, iterations: nil, **)
            competition = @competitions[competition_id]
            return { success: false, reason: :not_found } unless competition
            return { success: false, reason: :already_decided } if competition[:status] == :decided

            if iterations.nil?
              policy = settings[:competition]
              validate_counts!(section: :competition, values: policy, keys: [:trial_iterations])
              iterations = policy[:trial_iterations]
            end
            return { success: false, reason: :invalid_iterations } unless iterations.is_a?(Integer) && iterations.positive?

            name = (extension[:name] || extension[:extension_name]).to_s.strip
            return { success: false, reason: :missing_name } if name.empty?

            calls = extension[:invocation_count]
            return { success: false, reason: :unmeasured } unless calls.is_a?(Integer) && calls.positive?

            fitness = Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.fitness(extension: extension)

            trial = {
              extension_name: name.freeze,
              fitness:        fitness,
              error_rate:     extension[:error_rate] || 0.0,
              avg_latency_ms: extension[:avg_latency_ms] || 0,
              invocations:    calls,
              source:         :reported_metrics,
              iterations:     iterations,
              recorded_at:    Time.now.utc
            }

            updated = record_trial(competition_id: competition_id, trial: trial)
            return { success: false, reason: :not_found } unless updated
            return { success: false, reason: :already_decided } if updated[:status] == :decided
            return { success: false, reason: :trial_not_admitted } unless updated[:trials][name].equal?(trial)

            log.debug { "operation=run_trial competition_id=#{competition_id} extension=#{name} iterations=#{iterations} fitness=#{fitness}" }
            { success: true, competition_id: competition_id, trial: trial }
          end

          def compare_results(competition_id:, **)
            competition = @competitions[competition_id]
            unless competition
              log.debug { "operation=compare_results competition_id=#{competition_id} decision=skip reason=not_found" }
              return { success: false, reason: :not_found }
            end

            trials = competition[:trials]
            if trials.empty?
              log.debug { "operation=compare_results competition_id=#{competition_id} decision=abstain reason=no_trials" }
              return { success: true, comparison: [], leader: nil }
            end

            ranked = trials.values.sort_by { |t| [-t[:fitness], t[:avg_latency_ms]] }
            leader = ranked.first

            comparison = ranked.map.with_index(1) do |trial, rank|
              {
                extension_name: trial[:extension_name],
                fitness:        trial[:fitness],
                error_rate:     trial[:error_rate],
                avg_latency_ms: trial[:avg_latency_ms],
                rank:           rank
              }
            end

            log.debug do
              "operation=compare_results competition_id=#{competition_id} trials=#{trials.size} leader=#{leader[:extension_name]} " \
                "fitness=#{leader[:fitness]} avg_latency_ms=#{leader[:avg_latency_ms]}"
            end
            { success: true, comparison: comparison, leader: leader[:extension_name] }
          end

          def declare_winner(competition_id:, **)
            competition = @competitions[competition_id]
            return { success: false, reason: :not_found } unless competition
            return { success: false, reason: :already_decided } if competition[:status] == :decided
            return { success: false, reason: :no_trials } if competition[:trials].empty?
            return { success: false, reason: :incomplete_trials } if competition[:trials].size < competition[:proposal_ids].size
            return { success: false, reason: :decision_in_progress } if competition[:status] == :evaluating

            comparison = compare_results(competition_id: competition_id)
            first, second = comparison.fetch(:comparison)
            return { success: false, reason: :tied } if first.values_at(:fitness, :avg_latency_ms) == second.values_at(:fitness, :avg_latency_ms)

            winner_name = comparison[:leader]

            losers = competition[:trials].keys.reject { |name| name == winner_name }

            claimed = competition.merge(status: :evaluating).freeze
            return { success: false, reason: :stale_trials } unless @competitions.replace_pair(competition_id, competition, claimed)

            begin
              losers.each do |loser_name|
                result = Legion::Extensions::MindGrowth::Runners::Evolver.replace_extension(
                  old_name: loser_name, new_proposal_id: "winner:#{winner_name}"
                )
                return { success: false, reason: :replacement_failed } unless result[:success]
              end
              decided = competition.merge(status: :decided, winner: winner_name, decided_at: Time.now.utc).freeze
            ensure
              @competitions.replace_pair(competition_id, claimed, decided || competition)
            end
            log.info "operation=declare_winner competition_id=#{competition_id} winner=#{winner_name} replaced=#{losers.size}"

            { success: true, winner: winner_name, losers: losers, competition_id: competition_id }
          end

          def competition_status(competition_id:, **)
            competition = @competitions[competition_id]
            log.debug { "operation=competition_status competition_id=#{competition_id} status=#{competition&.dig(:status) || :not_found}" }
            return { success: false, reason: :not_found } unless competition

            { success: true, id: competition[:id], gap: competition[:gap],
              status: competition[:status], competitors: competition[:proposal_ids],
              trial_count: competition[:trials].size, winner: competition[:winner] }
          end

          def active_competitions(**)
            comps = @competitions.values.select { |c| ACTIVE_STATUSES.include?(c[:status]) }
            log.debug { "operation=active_competitions count=#{comps.size}" }
            { success: true, competitions: comps.map { |c| { id: c[:id], gap: c[:gap], status: c[:status] } },
              count: comps.size }
          end

          def competition_history(limit: nil, **)
            if limit.nil?
              policy = settings[:competition]
              validate_counts!(section: :competition, values: policy, keys: [:history_limit])
              limit = policy[:history_limit]
            end
            comps = @competitions.values.sort_by { |c| c[:created_at] }.reverse.first(limit)
            entries = comps.map do |c|
              { id: c[:id], gap: c[:gap], status: c[:status], winner: c[:winner],
                competitors: c[:proposal_ids].size, trial_count: c[:trials].size }
            end
            log.debug { "operation=competition_history limit=#{limit} count=#{entries.size}" }
            { success: true, competitions: entries, count: entries.size }
          end

          private

          def record_trial(competition_id:, trial:)
            name = trial.fetch(:extension_name)
            @competitions.compute_if_present(competition_id) do |current|
              next current unless %i[pending active].include?(current[:status])
              next current if current[:trials].size >= current[:proposal_ids].size && !current[:trials].key?(name)

              current.merge(status: :active, trials: current[:trials].merge(name => trial.freeze).freeze).freeze
            end
          end
        end
      end
    end
  end
end
