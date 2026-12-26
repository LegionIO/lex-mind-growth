# frozen_string_literal: true

require 'legion/logging'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'
require 'legion/extensions/mind_growth/runners/governance'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module ConsensusBuilder
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          extend self

          # Published constants identify the 0.3.5 defaults for older callers.
          # Current decisions use the settings snapshot for the operation.
          CONSENSUS_THRESHOLD               = 0.67
          DISAGREEMENT_ESCALATION_THRESHOLD = 0.5
          DECIDED_CONSENSUSES               = %i[approved rejected].freeze

          def propose_to_swarm(charter_id:, proposal_id:, proposer_agent_id:, **)
            if swarm_available?
              pending = fetch_pending_proposals(charter_id: charter_id).dup
              return { success: true, proposal_id: proposal_id, duplicate: true } if pending.any? { |entry| entry[:proposal_id] == proposal_id }

              pending << { proposal_id: proposal_id, proposer_agent_id: proposer_agent_id,
                           proposed_at: Time.now.utc.iso8601 }

              result = Legion::Extensions::Swarm::Runners::Workspace.workspace_put(
                charter_id: charter_id,
                key:        'pending_proposals',
                value:      pending,
                author:     'mind-growth'
              )
              if result.is_a?(Hash) && result[:success]
                log.debug { "operation=propose_to_swarm charter_id=#{charter_id} proposal_id=#{proposal_id} status=pending" }
              else
                log.warn "operation=propose_to_swarm charter_id=#{charter_id} proposal_id=#{proposal_id} reason=workspace_write_unconfirmed"
                return { success: false, proposal_id: proposal_id, reason: :workspace_write_unconfirmed }
              end
            else
              log.debug { "operation=propose_to_swarm proposal_id=#{proposal_id} decision=use_governance reason=swarm_unavailable" }
              return Legion::Extensions::MindGrowth::Runners::Governance.submit_proposal(proposal_id: proposal_id)
            end

            { success: true, proposal_id: proposal_id }
          end

          def vote_in_swarm(charter_id:, proposal_id:, voter_agent_id:, vote:, rationale: nil, **)
            vote_sym = Legion::Extensions::MindGrowth::Runners::Governance::VOTE_VALUES.find { |value| value.to_s == vote.to_s }
            unless vote_sym
              log.warn "operation=vote_in_swarm charter_id=#{charter_id} proposal_id=#{proposal_id} reason=invalid_vote"
              return { success: false, reason: :invalid_vote }
            end

            voter = voter_agent_id.to_s.strip
            return { success: false, reason: :invalid_voter } if voter.empty?

            if swarm_available?
              votes = fetch_votes(charter_id: charter_id, proposal_id: proposal_id)
              duplicate = votes.find { |ballot| ballot[:voter_agent_id] == voter }
              if duplicate
                return { success: false, reason: :already_voted } unless duplicate[:vote] == vote_sym

                return { success: true, vote: vote_sym, duplicate: true }
              end

              votes << { voter_agent_id: voter, vote: vote_sym, rationale: rationale,
                         cast_at: Time.now.utc.iso8601 }

              result = Legion::Extensions::Swarm::Runners::Workspace.workspace_put(
                charter_id: charter_id,
                key:        "votes:#{proposal_id}",
                value:      votes,
                author:     'mind-growth'
              )
              if result.is_a?(Hash) && result[:success]
                log.debug { "operation=vote_in_swarm charter_id=#{charter_id} proposal_id=#{proposal_id} vote=#{vote_sym} status=recorded" }
              else
                log.warn "operation=vote_in_swarm charter_id=#{charter_id} proposal_id=#{proposal_id} reason=workspace_write_unconfirmed"
                return { success: false, reason: :workspace_write_unconfirmed, vote: vote_sym }
              end
            else
              log.warn "operation=vote_in_swarm charter_id=#{charter_id} proposal_id=#{proposal_id} decision=skip_write reason=swarm_unavailable"
              return { success: false, reason: :swarm_unavailable, vote: vote_sym }
            end

            { success: true, vote: vote_sym }
          end

          def tally_swarm_votes(charter_id:, proposal_id:, **)
            policy = settings[:consensus]
            validate_consensus!(policy: policy)
            votes = fetch_votes(charter_id: charter_id, proposal_id: proposal_id)

            approve_count = votes.count { |v| v[:vote].to_s == 'approve' }
            reject_count  = votes.count { |v| v[:vote].to_s == 'reject' }
            total         = votes.size

            consensus = if !total.zero? && (approve_count.to_f / total) >= policy[:threshold]
                          :approved
                        elsif !total.zero? && (reject_count.to_f / total) >= policy[:threshold]
                          :rejected
                        else
                          :no_consensus
                        end

            log.debug do
              "operation=tally_swarm_votes charter_id=#{charter_id} proposal_id=#{proposal_id} approved=#{approve_count} " \
                "rejected=#{reject_count} consensus=#{consensus}"
            end
            { success: true, approve_count: approve_count, reject_count: reject_count,
              total: total, consensus: consensus, threshold: policy[:threshold], escalation_threshold: policy[:escalation_threshold] }
          end

          def resolve_disagreement(charter_id:, proposal_id:, **)
            tally = tally_swarm_votes(charter_id: charter_id, proposal_id: proposal_id)

            resolution = if tally[:total].positive? &&
                            (tally[:approve_count].to_f / tally[:total]) >= tally[:escalation_threshold] &&
                            (tally[:approve_count].to_f / tally[:total]) < tally[:threshold]
                           :escalated_to_human
                         else
                           :rejected_by_default
                         end

            log.info "operation=resolve_disagreement charter_id=#{charter_id} proposal_id=#{proposal_id} votes=#{tally[:total]} resolution=#{resolution}"
            { success: true, resolution: resolution }
          end

          def consensus_summary(charter_id:, **)
            proposals = fetch_pending_proposals(charter_id: charter_id)

            decided = []
            pending = []

            proposals.each do |entry|
              pid = entry[:proposal_id]
              tally = tally_swarm_votes(charter_id: charter_id, proposal_id: pid)

              record = { proposal_id: pid, consensus: tally[:consensus],
                         approve_count: tally[:approve_count], reject_count: tally[:reject_count] }

              if DECIDED_CONSENSUSES.include?(tally[:consensus])
                decided << record
              else
                pending << record
              end
            end

            log.debug { "operation=consensus_summary charter_id=#{charter_id} proposals=#{proposals.size} decided=#{decided.size} pending=#{pending.size}" }
            { success: true, proposals: proposals, decided: decided, pending: pending }
          end

          private

          def validate_consensus!(policy:)
            return if policy.is_a?(Hash) && unit?(value: policy[:threshold]) && unit?(value: policy[:escalation_threshold]) &&
                      policy[:threshold] > 0.5 && policy[:escalation_threshold] < policy[:threshold]

            raise ArgumentError, 'consensus needs a majority threshold and a lower escalation_threshold'
          end

          # Swarm is an optional collaboration plugin.
          def swarm_available?
            defined?(Legion::Extensions::Swarm::Runners::Workspace)
          end

          def fetch_pending_proposals(charter_id:)
            return [] unless swarm_available?

            result = Legion::Extensions::Swarm::Runners::Workspace.workspace_get(
              charter_id: charter_id,
              key:        'pending_proposals'
            )

            result[:success] ? Array(result.dig(:entry, :value)) : []
          end

          def fetch_votes(charter_id:, proposal_id:)
            return [] unless swarm_available?

            result = Legion::Extensions::Swarm::Runners::Workspace.workspace_get(
              charter_id: charter_id,
              key:        "votes:#{proposal_id}"
            )

            return [] unless result[:success]

            distinct_ballots(ballots: Array(result.dig(:entry, :value)), identity: :voter_agent_id)
          end
        end
      end
    end
  end
end
