# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/validation'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Technical receipts are evidence about an operation, never a person.
        # Replay the caller's local history without keeping a second journal.
        class TechnicalReview
          include Legion::Extensions::MindGrowth::Helpers::Validation

          def initialize(policy:, **)
            validate_counts!(section: :technical_review, values: policy, keys: %i[history_limit window_seconds min_failures max_checks citation_limit])
            raise ArgumentError, 'technical_review.min_failures exceeds history_limit' if policy[:min_failures] > policy[:history_limit]

            @policy = policy
          end

          def summarize(outcomes:, now:, **)
            records = distinct_receipts(outcomes: outcomes, now: now)
            episodes = records.group_by { |row| row.values_at(:runner_class, :function) }.values.filter_map do |attempts|
              latest_episode(attempts: attempts)
            end
            recovered, checks = episodes.partition { |episode| episode.key?(:recovery_id) }
            ordered = checks.sort_by { |check| [-check[:failures], -check[:latest_at], check[:runner_class], check[:function]] }
            closed = recovered.sort_by { |episode| [-episode[:latest_at], episode[:runner_class], episode[:function]] }
            measured = records.any?
            {
              success:          measured,
              measured:         measured,
              reason:           measured ? :observed : :insufficient_evidence,
              invocation_count: records.size,
              failure_count:    records.count { |row| !row[:success] },
              checks:           ordered.first(@policy[:max_checks]),
              recoveries:       closed.first(@policy[:max_checks]).map { |row| row.except(:latest_at) }
            }
          end

          private

          def distinct_receipts(outcomes:, now:)
            raise ArgumentError, 'technical outcomes must be an array' unless outcomes.is_a?(Array)

            oldest = now - @policy[:window_seconds]
            rows = outcomes.last(@policy[:history_limit]).select { |row| eligible?(row: row) }
            rows.group_by { |row| row[:id] }.values.filter_map do |copies|
              next unless copies.uniq { |row| row.values_at(:runner_class, :function, :success) }.one?

              first = copies.min_by { |row| row[:at] }
              first if first[:at].between?(oldest, now)
            end
          end

          def eligible?(row:)
            return false unless row.is_a?(Hash) && row[:at].is_a?(Integer) && [true, false].include?(row[:success])
            return false unless row[:id].is_a?(String) && row[:id].ascii_only? && row[:id].match?(/\A[0-9a-f]{64}\z/)

            runner, function = row.values_at(:runner_class, :function)
            return false unless runner.is_a?(String) && runner.ascii_only? && runner.match?(/\A(?:::)?[A-Za-z_]\w*(?:::[A-Za-z_]\w*)*\z/)
            return false unless function.is_a?(String) && function.ascii_only? && function.match?(/\A[A-Za-z_]\w*[?!]?\z/)

            # An abstention or failure while reading receipts cannot become a new reason to run this review.
            !(runner.delete_prefix('::') == Legion::Extensions::MindGrowth::Runners::Monitor.name && function == 'review_outcomes')
          end

          def latest_episode(attempts:)
            # Learning preserves Apollo insertion order within the same UTC second.
            last_failure = attempts.rindex { |row| !row[:success] }
            return unless last_failure

            episode = attempts.first(last_failure + 1)
            boundary = episode.rindex { |row| row[:success] }
            failures = boundary ? episode.drop(boundary + 1) : episode
            return if failures.size < @policy[:min_failures]

            recent = failures.last(@policy[:citation_limit])
            record = {
              runner_class: recent.last[:runner_class].dup,
              function:     recent.last[:function].dup,
              failures:     failures.size,
              evidence_ids: recent.map { |row| row[:id].dup }
            }
            success = attempts[last_failure + 1]
            return recovery(record: record, success: success) if success

            record.merge(attempts: attempts.size, latest_at: recent.last[:at],
                         coverage: attempts.count { |row| row[:success] }.fdiv(attempts.length).round(3))
          end

          def recovery(record:, success:)
            target = "#{record[:runner_class]}##{record[:function]}"
            failures = record[:failures]
            record.merge(recovery_id: success[:id].dup, latest_at: success[:at],
                         description: "A tracked call to #{target} succeeded after #{failures} consecutive #{failures == 1 ? 'failure' : 'failures'}.")
          end
        end
      end
    end
  end
end
