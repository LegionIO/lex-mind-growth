# frozen_string_literal: true

require 'timeout'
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
          @votes_mutex = Mutex.new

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
            vote_sym = vote.to_sym
            unless VOTE_VALUES.include?(vote_sym)
              log.warn "operation=vote_on_proposal proposal_id=#{proposal_id} reason=invalid_vote"
              return { success: false, error: :invalid_vote }
            end

            validate_governance!(governance: settings[:governance])
            snapshot = @votes_mutex.synchronize do
              votes_store[proposal_id] ||= []
              votes_store[proposal_id] << { vote: vote_sym, agent_id: agent_id.to_s, rationale: rationale,
                                            cast_at: Time.now.utc }
              votes_store.transform_values(&:dup)
            end

            saved = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence.new.save_votes(snapshot)

            tally = tally_votes(proposal_id: proposal_id)
            log.debug do
              "operation=vote_on_proposal proposal_id=#{proposal_id} vote=#{vote_sym} verdict=#{tally[:verdict]} total=#{tally[:total]} cache_saved=#{saved}"
            end
            if tally[:verdict] != :pending
              log.info "[governance] quorum reached for #{proposal_id}: #{tally[:verdict]}"
              if defined?(Legion::Events)
                Legion::Events.emit('governance.quorum_reached',
                                    proposal_id: proposal_id, verdict: tally[:verdict])
              end
              return { success: true, proposal_id: proposal_id, vote: vote_sym,
                       agent_id: agent_id.to_s, verdict: tally[:verdict], quorum_reached: true }
            end

            { success: true, proposal_id: proposal_id, vote: vote_sym, agent_id: agent_id.to_s }
          end

          def governance_resolved(proposal_id:, base_path: nil, **)
            tally = tally_votes(proposal_id: proposal_id)
            return { action: :tally_failed } unless tally[:success]

            case tally[:verdict]
            when :approved
              proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
              return { action: :not_found, tally: tally } unless proposal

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
            ballots = @votes_mutex.synchronize { (votes_store[proposal_id] || []).dup }

            approve_count = ballots.count { |b| b[:vote] == :approve }
            reject_count  = ballots.count { |b| b[:vote] == :reject }
            total         = ballots.size

            verdict = if total < governance[:quorum]
                        :pending
                      elsif approve_count > reject_count
                        :approved
                      else
                        :rejected
                      end

            log.debug do
              "operation=tally_votes proposal_id=#{proposal_id} approved=#{approve_count} rejected=#{reject_count} " \
                "quorum=#{governance[:quorum]} verdict=#{verdict}"
            end
            { success: true, proposal_id: proposal_id, approve_count: approve_count,
              reject_count: reject_count, total: total, verdict: verdict }
          end

          def approve_proposal(proposal_id:, **)
            proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
            return { success: false, error: :not_found } unless proposal

            proposal.transition!(:approved)
            Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
            log.info "operation=approve_proposal proposal_id=#{proposal_id} status=approved"
            { success: true, proposal_id: proposal_id, status: :approved }
          end

          def reject_proposal(proposal_id:, reason: nil, **)
            proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
            return { success: false, error: :not_found } unless proposal

            proposal.transition!(:rejected)
            Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
            log.info "operation=reject_proposal proposal_id=#{proposal_id} status=rejected"
            { success: true, proposal_id: proposal_id, status: :rejected, reason: reason }
          end

          def governance_stats(**)
            all_votes = @votes_mutex.synchronize { votes_store.dup }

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

          def votes_store
            @votes_store ||= begin
              persistence = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence.new
              cached      = persistence.load_votes
              cached.transform_keys(&:to_s).transform_values do |ballots|
                ballots.map { |ballot| ballot.merge(vote: ballot[:vote].to_sym) }
              end
            end
          end
        end
      end
    end
  end
end
