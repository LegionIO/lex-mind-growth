# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/validation'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Synapse verifies the child task, delivery, active relationship and its
        # target. Retain only the latest cited episode for each relationship.
        class WorkflowReview
          include Legion::Extensions::MindGrowth::Helpers::Validation

          def initialize(policy:, now:, **)
            validate_counts!(section: :technical_review, values: policy, keys: %i[window_seconds min_failures max_checks citation_limit history_limit])
            raise ArgumentError, 'now must be UTC epoch seconds' unless now.is_a?(Integer)

            @policy = policy
            @window = (now - policy[:window_seconds])..now
          end

          def summarize(client:, tenant_id:, required_tenant:, independent_only: false, **)
            unless [tenant_id, required_tenant].compact.all? { |tenant| tenant.is_a?(String) && !tenant.strip.empty? }
              raise ArgumentError, 'workflow_review.tenant_id must be nil or a single tenant name'
            end
            return empty(reason: :tenant_mismatch) if required_tenant && tenant_id != required_tenant

            limit = @policy[:max_checks]
            report = client.workflow_reviews(tenant_id: tenant_id, limit: limit, since: Time.at(@window.begin).utc)
            return empty(reason: :invalid_report) unless report.is_a?(Hash)
            return empty(reason: report[:reason]) if report[:success] == false && report[:reason].is_a?(Symbol)
            return empty(reason: :invalid_report) unless report[:success] == true && report[:checks].is_a?(Array) && report[:recoveries].is_a?(Array)

            measurements(report: report, limit: limit, independent_only: independent_only)
          end

          private

          def measurements(report:, limit:, independent_only:)
            rows = report[:checks].first(limit).filter_map { |row| observation(row: row, recovered: false) }
            rows.concat(report[:recoveries].first(limit).filter_map { |row| observation(row: row, recovered: true) })
            groups = rows.group_by { |row| row.values_at(:relationship_id, :repository) }
            episodes = groups.values.filter_map { |events| latest_episode(events: events) }
            episodes.reject! { |row| row[:repository] && row[:origin_status] != 'screened' } if independent_only
            return empty(reason: :insufficient_evidence) if episodes.empty?

            ordered = episodes.sort_by { |row| [-row[:latest_at], -row[:failures], row[:relationship_id]] }
            recovered, checks = ordered.first(limit).partition { |row| row.key?(:recovery_id) }
            { success: true, measured: true, reason: :observed, checks: checks, recoveries: recovered }
          end

          def empty(reason:)
            { success: false, measured: false, reason: reason, checks: [], recoveries: [] }
          end

          def latest_episode(events:)
            recent = events.max_by { |row| [row[:latest_at], row[:review_task_id]] }
            recent if events.none? { |row| row[:review_task_id] == recent[:review_task_id] && row != recent }
          end

          def observation(row:, recovered:)
            return unless row.is_a?(Hash) && row[:latest_at].is_a?(Integer) && @window.cover?(row[:latest_at])
            return unless reviewable_operation?(runner: row[:runner_class], function: row[:function], repository: row[:repository])
            return unless row.values_at(:review_task_id, :synapse_id, :relationship_id).all? { |id| id.is_a?(Integer) && id.positive? }
            return unless row.values_at(:proposal_id, :challenge_id, :episode_signal_id).compact.all? { |id| id.is_a?(Integer) && id.positive? }
            return unless valid_tasks?(row: row, recovered: recovered)

            review_evidence(row: row).merge(runner_class: row[:runner_class].delete_prefix('::'), function: row[:function].dup,
                                            task_ids: row[:task_ids].last(@policy[:citation_limit]), jobs: row[:task_ids].size)
          end

          def review_evidence(row:)
            evidence = row.slice(:review_task_id, :relationship_id, :synapse_id, :episode_signal_id, :proposal_id, :challenge_id, :recovery_id,
                                 :failures, :latest_at, :repository).compact
            evidence[:origin_status] = row[:origin_status] if row[:repository] && row.key?(:origin_status)
            evidence.merge(challenge_evidence(row: row))
          end

          # Synapse can report a pending prediction or a legacy grade alone.
          # The recovery may be a different delivery from the graded one.
          def challenge_evidence(row:)
            return {} unless row[:proposal_id] && row[:challenge_id]

            predicted, observed, grade = row.values_at(:predicted_outcome, :observed_outcome, :challenge_outcome)
            return {} unless [predicted, observed].compact.all? { |value| %w[failed success].include?(value) }
            return {} unless grade.nil? || %w[correct incorrect].include?(grade)
            return {} if observed && (!predicted || grade != (predicted == observed ? 'correct' : 'incorrect'))

            row.slice(:predicted_outcome, :observed_outcome, :challenge_outcome).compact.transform_values(&:dup)
          end

          def valid_tasks?(row:, recovered:)
            failed = row[:task_ids]
            count = row[:failures]
            return false unless count.is_a?(Integer) && count >= @policy[:min_failures]

            minimum = [@policy[:min_failures], @policy[:citation_limit]].min
            return false unless failed.is_a?(Array) && failed.size.between?(minimum, [count, @policy[:history_limit]].min)
            return false unless failed.all? { |id| id.is_a?(Integer) && id.positive? } && failed.uniq == failed
            return false if failed.include?(row[:review_task_id])
            return row[:recovery_id].nil? unless recovered

            recovery = row[:recovery_id]
            recovery.is_a?(Integer) && recovery.positive? && !failed.include?(recovery) && recovery != row[:review_task_id]
          end
        end
      end
    end
  end
end
