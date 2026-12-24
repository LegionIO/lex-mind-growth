# frozen_string_literal: true

require 'timeout'
require 'concurrent'
require 'legion/logging'
require 'legion/extensions/mind_growth/runners/proposer'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Governance
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          extend self

          VOTE_VALUES = %i[approve reject].freeze
          @votes_store = Concurrent::AtomicReference.new
          @vote_writes = Concurrent::SerializedExecution.new

          def submit_proposal(proposal_id:, **)
            proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
            return { success: false, error: :not_found } unless proposal

            return { success: false, error: :invalid_status, current_status: proposal.status } unless %i[proposed evaluating].include?(proposal.status)

            proposal.transition!(:evaluating)
            Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
            log.debug { "operation=submit_proposal proposal_id=#{proposal_id} status=evaluating" }
            { success: true, proposal_id: proposal_id, status: :evaluating }
          end

          def vote_on_proposal(proposal_id:, vote:, agent_id: 'default', rationale: nil, **)
            vote_sym = VOTE_VALUES.find { |option| option.to_s == vote.to_s }
            unless vote_sym
              log.warn "operation=vote_on_proposal proposal_id=#{proposal_id} reason=invalid_vote"
              return { success: false, error: :invalid_vote }
            end

            voter = agent_id.to_s.strip
            return { success: false, error: :invalid_agent_id } if voter.empty?

            governance = settings[:governance]
            validate_governance!(governance: governance)
            votes_store
            changed = tally = nil
            entry = { vote: vote_sym, agent_id: voter.freeze, rationale: rationale, cast_at: Time.now.utc }.freeze
            @votes_store.update do |store|
              previous = store.fetch(proposal_id, [])
              duplicate = previous.find { |ballot| ballot[:agent_id] == voter }
              if duplicate
                return { success: false, error: :already_voted, agent_id: voter } unless duplicate[:vote] == vote_sym

                return { success: true, proposal_id: proposal_id, vote: vote_sym, agent_id: voter, duplicate: true }
              end
              votes = previous + [entry]
              tally = count_ballots(ballots: votes, quorum: governance[:quorum])
              prior = count_ballots(ballots: previous, quorum: governance[:quorum])
              changed = prior[:verdict] != tally[:verdict]
              store.merge(proposal_id => votes.freeze).freeze
            end

            @vote_writes.post(Concurrent.global_immediate_executor) do
              # Snapshot at write time. A late first writer cannot overwrite a
              # newer quorum with an earlier, incomplete set of ballots.
              saved = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence.new.save_votes(votes_store)
              log.debug { "operation=persist_votes proposal_id=#{proposal_id} cache_saved=#{saved}" }
            end

            log.debug do
              "operation=vote_on_proposal proposal_id=#{proposal_id} vote=#{vote_sym} verdict=#{tally[:verdict]} total=#{tally[:total]}"
            end
            report = { success: true, proposal_id: proposal_id, vote: vote_sym, agent_id: voter }
            return report if tally[:verdict] == :pending

            # The optional host event bus owns delivery to the governance listener.
            if changed && defined?(Legion::Events)
              log.info "[governance] quorum reached for #{proposal_id}: #{tally[:verdict]}"
              Legion::Events.emit('governance.quorum_reached', proposal_id: proposal_id, verdict: tally[:verdict])
            end

            report.merge(verdict: tally[:verdict], quorum_reached: true)
          end

          def governance_resolved(proposal_id:, base_path: nil, **)
            tally = tally_votes(proposal_id: proposal_id)
            return { action: :tally_failed } unless tally[:success]

            case tally[:verdict]
            when :approved
              proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
              return { action: :not_found, tally: tally } unless proposal
              return { action: :build_held, reason: :manually_rejected, tally: tally } if proposal.manual_decision == :rejected

              if %i[proposed evaluating rejected].include?(proposal.status)
                proposal.transition!(:approved)
                Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
              end
              result = Legion::Extensions::MindGrowth::Runners::Orchestrator.build_autonomous_proposals(
                proposal_ids: [proposal_id], base_path: base_path, force: true
              )
              if result[:builds].empty?
                log.info "[governance] build held for #{proposal_id}: #{result[:error] || result[:held]}"
                { action: :build_held, result: result, tally: tally }
              else
                log.info "[governance] build triggered for #{proposal_id}"
                { action: :build_triggered, build: result[:builds].first, tally: tally }
              end
            when :rejected
              log.info "[governance] proposal rejected: #{proposal_id}"
              proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
              if proposal
                proposal.transition!(:rejected)
                Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
              end
              { action: :rejected, tally: tally }
            else
              { action: :pending, tally: tally }
            end
          rescue IOError, SystemCallError, Timeout::Error => e
            handle_exception(e, level: :error, operation: :governance_resolved, proposal_id: proposal_id)
            { action: :error, error: e.message }
          end

          def tally_votes(proposal_id:, **)
            governance = settings[:governance]
            validate_governance!(governance: governance)
            ballots = votes_store.fetch(proposal_id, [])
            tally = count_ballots(ballots: ballots, quorum: governance[:quorum])

            log.debug do
              "operation=tally_votes proposal_id=#{proposal_id} approved=#{tally[:approve_count]} rejected=#{tally[:reject_count]} " \
                "quorum=#{governance[:quorum]} verdict=#{tally[:verdict]}"
            end
            tally.merge(success: true, proposal_id: proposal_id)
          end

          def approve_proposal(proposal_id:, **)
            proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
            return { success: false, error: :not_found } unless proposal

            record_decision(proposal: proposal, decision: :approved, operation: :approve_proposal)
          end

          def reject_proposal(proposal_id:, reason: nil, **)
            proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
            return { success: false, error: :not_found } unless proposal

            record_decision(proposal: proposal, decision: :rejected, operation: :reject_proposal).merge(reason: reason)
          end

          def governance_stats(**)
            all_votes = votes_store

            total_votes = all_votes.values.sum(&:size)
            proposals_with_votes = all_votes.size

            vote_summary = all_votes.transform_values do |ballots|
              {
                approve: ballots.count { |b| b[:vote] == :approve },
                reject:  ballots.count { |b| b[:vote] == :reject },
                total:   ballots.size
              }
            end

            proposal_stats = Legion::Extensions::MindGrowth::Runners::Proposer.proposal_stats
            by_status = proposal_stats[:stats][:by_status]

            governance_breakdown = Legion::Extensions::MindGrowth::Helpers::Constants::GOVERNANCE_STATUSES.to_h do |s|
              [s, by_status[s] || 0]
            end

            log.debug { "operation=governance_stats votes=#{total_votes} proposals_with_votes=#{proposals_with_votes} statuses=#{governance_breakdown}" }
            {
              success:              true,
              total_votes:          total_votes,
              proposals_with_votes: proposals_with_votes,
              vote_summary:         vote_summary,
              governance_breakdown: governance_breakdown
            }
          end

          private

          def record_decision(proposal:, decision:, operation:)
            passing = proposal.passing_evaluation?
            proposal.review!(decision: decision)
            saved = Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
            confirmed = saved == true && proposal.status == decision && proposal.manual_decision == decision
            log.info "operation=#{operation} proposal_id=#{proposal.id} status=#{decision} cache_saved=#{confirmed}"
            { success: true, proposal_id: proposal.id, status: decision, manual_decision: decision, cache_saved: confirmed,
              score_source: proposal.score_source, passing_evaluation: passing }
          end

          def count_ballots(ballots:, quorum:)
            approve_count = ballots.count { |entry| entry[:vote] == :approve }
            reject_count = ballots.size - approve_count
            verdict = if ballots.size < quorum
                        :pending
                      elsif approve_count > reject_count
                        :approved
                      else
                        :rejected
                      end
            { approve_count: approve_count, reject_count: reject_count, total: ballots.size, verdict: verdict }
          end

          def votes_store
            current = @votes_store.get
            return current if current

            cached = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence.new.load_votes
            restored = cached.transform_keys(&:to_s).transform_values do |ballots|
              distinct_ballots(ballots: ballots, identity: :agent_id).freeze
            end
            @votes_store.compare_and_set(nil, restored.freeze)
            @votes_store.get
          end
        end
      end
    end
  end
end
