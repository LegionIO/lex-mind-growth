# frozen_string_literal: true

require 'time'
require 'legion/logging'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Eval owns the persisted change. Synapse owns the independent
        # challenge. A proposed fix needs both observations to be a reference.
        class RepositoryReview
          include Legion::Logging::Helper

          def initialize(policy:, limit: nil, **)
            @history_limit = policy[:history_limit]
            raise ArgumentError, 'change review limit must be a positive integer' unless limit.nil? || (limit.is_a?(Integer) && limit.positive?)

            @limit = [limit.nil? ? policy[:max_checks] : limit, @history_limit].min
            @min_failures = policy[:min_failures]
            @citation_limit = policy[:citation_limit]
          end

          def summarize(findings:, tenant_id:, since:, **)
            # Eval supplies newer source revisions first, including backfills.
            rows = findings.first(@history_limit).uniq { |row| row.fetch(:source_id) }
            @issues = rows.select { |row| row[:kind] == 'open_issue' }.to_h { |row| [row.values_at(:repository, :number), row] }
            @changes = rows.select { |row| row[:kind] == 'merged_pull_request' }.to_h { |row| [row[:evidence_id], row] }
            source = challenges(tenant_id: tenant_id, since: since)
            decisions = source.fetch(:reviews).first(@history_limit).uniq { |row| row.values_at(:repository, :issue_number) }
            eligibility = decisions.map { |row| assess(review: row) }
            references = eligibility.select { |row| row[:eligible_reference] }
            closed = references.map { |row| row.values_at(:repository, :issue_number) }
            candidates = rows.select { |row| actionable?(row: row, closed: closed) }
            failures, questions = candidates.partition { |row| row[:verified] }
            checks = (failures + questions).first(@limit)
            measured = rows.any? { |row| row[:verified] == true }

            log.debug do
              "operation=review_changes received=#{rows.size} actionable=#{checks.size} measured=#{measured} references=#{references.size}"
            end
            {
              success: true, measured: measured, checks: checks, recoveries: [],
              reason: rows.empty? ? :insufficient_evidence : :observed,
              reference_status: reference_status(source: source, eligibility: eligibility),
              eligibility: eligibility.first(@limit), references: references.first(@limit),
              historical_checks: histories
            }
          end

          private

          def reference_status(source:, eligibility:)
            return source[:reason] unless source[:success]
            return :insufficient_evidence if eligibility.empty?

            :observed
          end

          def challenges(tenant_id:, since:)
            unavailable = { success: false, reason: :synapse_unavailable, reviews: [] }
            return { success: false, reason: :insufficient_evidence, reviews: [] } if @changes.empty? && @issues.empty?

            # Optional Synapse 0.4.45 checks issue relationships.
            return unavailable unless defined?(Legion::Extensions::Synapse::Client)

            client = Legion::Extensions::Synapse::Client.new
            return unavailable unless client.respond_to?(:issue_reviews)

            source = client.issue_reviews(tenant_id: tenant_id, limit: @history_limit, since: since)
            return unavailable.merge(reason: source[:reason]) unless source[:success] == true

            source
          end

          def actionable?(row:, closed:)
            return row[:verified] == true && row[:score] == 0.0 && row.dig(:checks, :failed).to_i.positive? if row[:kind] == 'merged_pull_request'
            return false unless row[:kind] == 'open_issue' && row[:verified] == false && row[:score].nil?

            !closed.include?(row.values_at(:repository, :number))
          end

          def assess(review:)
            summary = review.slice(:repository, :issue_number, :change_number, :basis, :status, :challenge_id, :issue_evidence_id,
                                   :backfill, :issued_at, :merged_at,
                                   :change_evidence_id).merge(eligible_reference: false)
            return summary unless review[:status] == 'verified_closure' && review[:eligible_reference] == true

            change = @changes[review[:change_evidence_id]]
            return summary.merge(status: 'unconfirmed') unless verified_change?(change: change, review: review) && closed?(change: change, review: review)

            summary.merge(eligible_reference: true, revision: change[:revision], head_sha: change[:head_sha])
          end

          def verified_change?(change:, review:)
            return false unless change && change[:number] == review[:change_number]
            return false unless passed?(change: change)

            fields = %i[repository task_id relationship_id revision head_sha checks]
            fields.all? { |key| change[key] && change[key] == review[key] }
          end

          def passed?(change:)
            return false unless change[:verified] == true && change[:score] == 1
            return false unless change[:checks] in { passed: Integer => passed, failed: 0, pending: 0, skipped: 0 }

            passed.positive?
          end

          # One change is a single comparison even when several jobs failed
          # across many commits. Eval has checked workflow, order and commit IDs.
          def histories
            @changes.each_value.filter_map do |change|
              next unless passed?(change: change)
              next unless change[:check_history] in { truncated: false, incomplete: false, examined: Integer => count, episodes: Array => episodes }
              next unless count.positive?

              samples = episodes.filter_map { |episode| history_sample(episode: episode) }.first(@citation_limit)
              next if samples.empty?

              change.slice(:repository, :number, :evidence_id, :head_sha).merge(episodes: samples, examined: count)
            end.first(@limit)
          end

          def history_sample(episode:)
            recovery = episode.dig(:recovery, :sha)
            failures = episode.fetch(:failures).map { |row| row.fetch(:sha) }.uniq
            return unless recovery && failures.size >= @min_failures && !failures.include?(recovery)

            episode.slice(:check_name, :workflow_id).merge(failures: failures.size, failed_revisions: failures.last(@citation_limit),
                                                           recovered_revision: recovery)
          end

          def closed?(change:, review:)
            links = change[:issue_links]
            number = review[:issue_number]
            return false unless links in { truncated: false, issues: Array }
            return false unless change[:closes].include?(number)

            matching = links[:issues].select { |row| row[:number] == number }
            return false unless matching.one?

            issue = matching.first
            return false unless issue in { state: 'CLOSED', state_reason: 'COMPLETED', closed_at: String, closer: Hash }
            return false if issue[:reopened_at] && Time.iso8601(issue[:reopened_at]) >= Time.iso8601(issue[:closed_at])

            closer = issue[:closer]
            return false unless closer[:repository] == change[:repository] && closer[:sha] == change[:revision]
            return false if closer[:number] && closer[:number] != change[:number]

            observed_before_close?(review: review, issue: issue)
          end

          def observed_before_close?(review:, issue:)
            event = @issues[review.values_at(:repository, :issue_number)]
            return false if event && Time.iso8601(event[:occurred_at]) >= Time.iso8601(issue[:closed_at])
            return true if review[:basis] == 'next_measurement'

            review[:basis] == 'observed_issue' && event && event[:revision] == review[:issue_revision] &&
              event[:evidence_id] == review[:issue_evidence_id]
          end
        end
      end
    end
  end
end
