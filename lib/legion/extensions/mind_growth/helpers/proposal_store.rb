# frozen_string_literal: true

require 'legion/logging'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'
require 'legion/extensions/mind_growth/helpers/proposal_persistence'
require 'legion/extensions/mind_growth/helpers/concept_proposal'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        class ProposalStore
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation
          include Legion::Logging::Helper

          def initialize(rehydrate: nil, **)
            if rehydrate.nil?
              retention = settings[:proposal_persistence]
              raise ArgumentError, 'proposal_persistence must be a hash' unless retention.is_a?(Hash)

              rehydrate = retention[:rehydrate_proposals]
            end
            raise ArgumentError, 'proposal_persistence.rehydrate_proposals must be boolean' unless [true, false].include?(rehydrate)

            @proposals   = {}
            @mutex       = Mutex.new
            @persistence = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence.new
            rehydrate_from_cache if rehydrate
          end

          def store(proposal)
            proposals = settings[:proposals]
            validate_proposals!(proposals: proposals)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            saved = @mutex.synchronize do
              @proposals[proposal.id] = proposal
              (@proposals.size - proposals[:capacity]).times { evict_oldest }
              @persistence.save_proposal(proposal.to_h) if @proposals.key?(proposal.id)
            end
            log.debug do
              elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
              "operation=store_proposal proposal_id=#{proposal.id} capacity=#{proposals[:capacity]} cache_result=#{saved.inspect} " \
                "duration_ms=#{elapsed.round(2)}"
            end
            saved
          end

          def get(id)
            @mutex.synchronize { @proposals[id] }
          end

          def update(proposal)
            store(proposal)
          end

          def all
            @mutex.synchronize { @proposals.values.dup }
          end

          def by_status(status)
            @mutex.synchronize { @proposals.values.select { |p| p.status == status.to_sym } }
          end

          def by_category(category)
            @mutex.synchronize { @proposals.values.select { |p| p.category == category.to_sym } }
          end

          def approved
            by_status(:approved)
          end

          def build_queue
            by_status(:approved).sort_by { |p| -(p.scores.values.sum / p.scores.size.to_f) }
          end

          def recent(limit: nil, **)
            if limit.nil?
              proposals = settings[:proposals]
              validate_proposals!(proposals: proposals)
              limit = proposals[:list_limit]
            end
            @mutex.synchronize { @proposals.values.sort_by { |p| -p.created_at.to_f }.first(limit) }
          end

          def stats
            @mutex.synchronize do
              statuses = @proposals.values.group_by(&:status).transform_values(&:count)
              { total: @proposals.size, by_status: statuses }
            end
          end

          def clear
            @mutex.synchronize { @proposals.clear }
          end

          def clear_persisted!
            @mutex.synchronize do
              @proposals.clear
              @persistence.delete_all_proposals
            end
          end

          private

          def evict_oldest
            oldest = @proposals.values.min_by { |p| p.created_at.to_f }
            return unless oldest

            @proposals.delete(oldest.id)
            @persistence.delete_proposal(oldest.id)
          end

          def rehydrate_from_cache
            cached = @persistence.load_all_proposals
            return if cached.empty?

            proposals = settings[:proposals]
            validate_proposals!(proposals: proposals)
            cached.each do |id, hash|
              proposal = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.from_h(hash)
              @proposals[id] = proposal
            rescue ArgumentError => e
              handle_exception(e, level: :warn, operation: :rehydrate_proposal, proposal_id: id)
            end
            @proposals = @proposals.sort_by { |_, proposal| proposal.created_at }.last(proposals[:capacity]).to_h
            log.info "[proposal_store] rehydrated #{@proposals.size} proposals from cache"
          end
        end
      end
    end
  end
end
