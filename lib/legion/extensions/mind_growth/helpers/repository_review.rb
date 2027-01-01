# frozen_string_literal: true

require 'time'
require 'legion/logging'
require 'legion/extensions/mind_growth/helpers/repository_research'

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

          def summarize(findings:, tenant_id:, since:, independent_only: false, **)
            rows = index_findings(findings: findings, independent_only: independent_only)
            source = challenges(tenant_id: tenant_id, since: since)
            # A newer decision can withdraw a reference to a particular issue.
            # Unlinked forecasts have distinct challenge IDs.
            decisions = source.fetch(:reviews).first(@history_limit).uniq do |row|
              field = row[:issue_number] ? :issue_number : :challenge_id
              [row[:repository], field, row[field]]
            end
            eligibility = decisions.map { |row| assess(review: row) }
            references = eligibility.select { |row| row[:eligible_reference] }
            closed = eligibility.filter_map { |row| row.values_at(:repository, :issue_number) if row[:revision] }
            candidates = rows.select { |row| actionable?(row: row, closed: closed) }
            failures, questions = candidates.partition { |row| row[:verified] }
            checks = annotate_failures(rows: (failures + questions).first(@limit))
            measured = rows.any? { |row| row[:verified] == true }
            history = histories(independent_only: independent_only)
            research = compare_histories(histories: history, references: references)

            log.debug do
              "operation=review_changes received=#{rows.size} actionable=#{checks.size} measured=#{measured} " \
                "references=#{references.size} research=#{!research.nil?}"
            end
            {
              success: true, measured: measured, checks: checks, recoveries: [],
              reason: rows.empty? ? :insufficient_evidence : :observed,
              reference_status: reference_status(source: source, eligibility: eligibility),
              eligibility: eligibility.first(@limit), references: references.first(@limit),
              historical_checks: history.first(@limit), research: research
            }.compact
          end

          private

          def index_findings(findings:, independent_only:)
            # Eval supplies the newest revisions first, including backfills.
            # Keep all factual rows for closure checks. Only screened rows can
            # supply independent candidates, reference pairs and comparisons.
            rows = findings.first(@history_limit).uniq { |row| row.fetch(:source_id) }
            @sources = rows.group_by { |row| row[:task_id] }
            @issues = rows.select { |row| row[:kind] == 'open_issue' }.to_h { |row| [row.values_at(:repository, :number), row] }
            @changes = rows.select { |row| row[:kind] == 'merged_pull_request' }.to_h { |row| [row[:evidence_id], row] }
            independent_only ? rows.select { |row| row[:origin_status] == 'screened' } : rows
          end

          def compare_histories(histories:, references:)
            return if @citation_limit < 2 || references.empty?

            eligible = histories.select { |row| row[:origin_status] == 'screened' }
            Legion::Extensions::MindGrowth::Helpers::RepositoryResearch.new.compare(histories: eligible, references: references, changes: @changes)
          end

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
            summary = review.slice(:repository, :issue_number, :change_number, :basis, :status, :issue_evidence_id, :change_evidence_id,
                                   :relationship_id, :synapse_id, :source_parent_id, :source_task_id, :source_signal_id, :parent_id, :task_id,
                                   :signal_id, :proposal_id, :challenge_id, :prediction, :challenge_outcome, :backfill, :issued_at, :merged_at,
                                   :origin_status, :source_origin_status, :target_origin_status)
                            .merge(eligible_reference: false)
            return summary unless confirmed_closure?(review: review)

            change = @changes[review[:change_evidence_id]]
            return summary.merge(status: 'unconfirmed') unless verified_change?(change: change, review: review) && closed?(change: change, review: review)

            summary.merge(eligible_reference: review[:eligible_reference] == true && independent_reference?(review: review, change: change),
                          revision: change[:revision], head_sha: change[:head_sha])
          end

          def confirmed_closure?(review:)
            return false unless review[:status] == 'verified_closure'
            return true if review[:eligible_reference] == true

            review[:origin_status] == 'unverified' && %w[correct incorrect].include?(review[:challenge_outcome])
          end

          # A confirmed closure stays factual when its source has since left
          # the current consent window. Only a complete pair permits new use.
          def independent_reference?(review:, change:)
            return false unless review in { origin_status: 'screened', source_origin_status: 'screened', target_origin_status: 'screened' }
            return false unless change[:origin_status] == 'screened'
            return false unless @sources[review[:task_id]]&.one?

            ids = review.values_at(:source_task_id, :source_parent_id, :task_id, :parent_id)
            return false unless ids.uniq == ids && ids.all? { |id| id.is_a?(Integer) && id.positive? }

            sources = @sources[review[:source_task_id]]
            return false unless sources&.one?

            source_matches?(source: sources.first, review: review)
          end

          def source_matches?(source:, review:)
            return false unless source[:origin_status] == 'screened' && source[:parent_id] == review[:source_parent_id]
            return false unless source.values_at(:repository, :relationship_id) == review.values_at(:repository, :relationship_id)

            if review[:basis] == 'observed_issue'
              source[:kind] == 'open_issue' && source[:evidence_id] == review[:issue_evidence_id] && source[:number] == review[:issue_number]
            else
              review[:basis] == 'next_measurement' && source[:kind] == 'merged_pull_request' && source[:verified] == true
            end
          end

          def verified_change?(change:, review:)
            return false unless change && change[:number] == review[:change_number]
            return false unless change[:parent_id] == review[:parent_id]
            return false unless passed?(change: change)

            fields = %i[repository task_id relationship_id revision head_sha checks]
            fields.all? { |key| change[key] && change[key] == review[key] }
          end

          def passed?(change:)
            return false unless change[:verified] == true && change[:score] == 1
            return false unless change[:checks] in { passed: Integer => passed, failed: 0, pending: 0, skipped: 0 }

            passed.positive?
          end

          # Eval returns source order, including backfill. Only the newest
          # change can carry a recommendation. A later pass ends the streak.
          def annotate_failures(rows:)
            required = [2, @min_failures].max
            return rows if rows.empty? || required > @history_limit

            groups = @changes.values.group_by { |change| change.values_at(:repository, :relationship_id) }
            rows.map do |row|
              changes = groups[row.values_at(:repository, :relationship_id)]
              next row unless changes && changes.size >= required && changes.first[:evidence_id] == row[:evidence_id]

              advice = recurring_checks(changes: changes.first(required))
              advice ? row.merge(recurring_checks: advice) : row
            end
          end

          def recurring_checks(changes:)
            return unless changes.all? { |row| row[:origin_status] == 'screened' }
            return unless %i[number case_id evidence_id head_sha parent_id task_id].all? { |key| changes.uniq { |row| row[key] }.size == changes.size }

            shared = changes.map { |change| failed_head_checks(change: change) }.reduce(:&)
            return if shared.empty?

            cited = changes.first(@citation_limit)
            { checks: shared.first(@citation_limit), case_ids: cited.map { |row| row[:case_id] },
              evidence_ids: cited.map { |row| row[:evidence_id] }, task_ids: cited.map { |row| row[:task_id] },
              head_shas: cited.map { |row| row[:head_sha] } }
          end

          # A complete list of checks that failed on this exact head is
          # different from earlier failures that recovered within the change.
          def failed_head_checks(change:)
            return [] unless change in { verified: true, status: 'task.failed', success: false, score: 0.0, head_sha: String => head,
                                         case_id: String, evidence_id: String, relationship_id: Integer, parent_id: Integer, task_id: Integer,
                                         checks: { pending: 0, failed: Integer => count },
                                         check_history: { truncated: false, incomplete: false, episodes: Array => episodes } }
            return [] unless change[:case_id] == change[:source_id]

            checks = episodes.filter_map do |episode|
              next unless episode in { workflow_id: String, check_name: String, recovery: nil, failures: Array => failures }
              next unless failures.last in { sha: ^head, conclusion: 'FAILURE' | 'TIMED_OUT' }

              episode.slice(:workflow_id, :check_name).merge(conclusion: failures.last[:conclusion])
            end
            return [] unless checks.size == count && checks.uniq { |check| check[:check_name] }.size == count

            checks
          end

          # One change is a single comparison even when several jobs failed
          # across many commits. Eval has checked workflow, order and commit IDs.
          def histories(independent_only:)
            @changes.each_value.filter_map do |change|
              next if independent_only && change[:origin_status] != 'screened'
              next unless passed?(change: change)
              next unless change[:check_history] in { truncated: false, incomplete: false, examined: Integer => count, episodes: Array => episodes }
              next unless count.positive?

              samples = episodes.filter_map { |episode| history_sample(episode: episode) }.first(@citation_limit)
              next if samples.empty?

              change.slice(:repository, :number, :evidence_id, :head_sha, :origin_status).merge(episodes: samples, examined: count)
            end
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
