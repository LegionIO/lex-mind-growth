# frozen_string_literal: true

require 'legion/logging'
require 'concurrent'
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

          # Every store uses the same proposal cache namespace. Queue writes
          # together so another instance cannot publish halfway through a reset.
          WRITES = Concurrent::SerializedExecution.new
          private_constant :WRITES

          def initialize(rehydrate: nil, **)
            if rehydrate.nil?
              retention = settings[:proposal_persistence]
              raise ArgumentError, 'proposal_persistence must be a hash' unless retention.is_a?(Hash)

              rehydrate = retention[:rehydrate_proposals]
            end
            raise ArgumentError, 'proposal_persistence.rehydrate_proposals must be boolean' unless [true, false].include?(rehydrate)

            @persistence = Legion::Extensions::MindGrowth::Helpers::ProposalPersistence.new
            @proposals = Concurrent::AtomicReference.new((rehydrate ? rehydrate_from_cache : {}).freeze)
          end

          def store(proposal)
            proposals = settings[:proposals]
            validate_proposals!(proposals: proposals)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            removed = []
            @proposals.update do |previous|
              entries = previous.merge(proposal.id => proposal)
              evictions = [entries.size - proposals[:capacity], 0].max
              removed = entries.values.min_by(evictions, &:created_at).map(&:id)
              removed.each { |id| entries.delete(id) }
              entries.freeze
            end

            # Preserve the cache index's read-modify-write order on the calling
            # thread. Overlapping calls publish locally and leave confirmation
            # false until the active caller drains their cache work.
            saved = false
            WRITES.post(Concurrent.global_immediate_executor) do
              latest = @proposals.get
              removed.each { |id| @persistence.delete_proposal(id) unless latest.key?(id) }
              current = latest[proposal.id]
              saved = @persistence.save_proposal(current.to_h) if current
            end
            log.debug do
              elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
              "operation=store_proposal proposal_id=#{proposal.id} capacity=#{proposals[:capacity]} cache_result=#{saved.inspect} " \
                "duration_ms=#{elapsed.round(2)}"
            end
            saved
          end

          def get(id)
            @proposals.get[id]
          end

          def update(proposal)
            store(proposal)
          end

          def all
            @proposals.get.values
          end

          def by_status(status)
            all.select { |proposal| proposal.status == status.to_sym }
          end

          def by_category(category)
            all.select { |proposal| proposal.category == category.to_sym }
          end

          def approved
            by_status(:approved)
          end

          def build_queue
            ranked, unranked = approved.partition(&:passing_evaluation?)
            dimensions = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS
            ranked.sort_by { |proposal| -proposal.scores.values_at(*dimensions).sum } + unranked
          end

          def recent(limit: nil, **)
            if limit.nil?
              proposals = settings[:proposals]
              validate_proposals!(proposals: proposals)
              limit = proposals[:list_limit]
            end
            all.sort_by { |proposal| -proposal.created_at.to_f }.first(limit)
          end

          def stats
            entries = all
            { total: entries.size, by_status: entries.map(&:status).tally,
              unavailable_builds: entries.count { |entry| entry.status == :build_failed && entry.unavailable_stage } }
          end

          def clear
            @proposals.set({}.freeze)
          end

          def clear_persisted!
            # Admit the reset before exposing an empty catalog. Only the local
            # exchange runs once here, whether the cache write is queued or inline.
            previous = Concurrent::Delay.new { @proposals.get_and_set({}.freeze).keys }
            deleted = false
            WRITES.post(Concurrent.global_immediate_executor) do
              deleted = @persistence.delete_all_proposals(known_ids: previous.value!)
            end
            previous.value!
            deleted
          end

          private

          def rehydrate_from_cache
            cached = @persistence.load_all_proposals
            return {} if cached.empty?

            proposals = settings[:proposals]
            validate_proposals!(proposals: proposals)
            restored = cached.each_with_object({}) do |(id, hash), entries|
              proposal = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.from_h(hash)
              entries[id] = proposal
            rescue ArgumentError => e
              handle_exception(e, level: :warn, operation: :rehydrate_proposal, proposal_id: id)
            end
            loaded = restored.sort_by { |_, proposal| proposal.created_at }.last(proposals[:capacity]).to_h
            log.info "[proposal_store] rehydrated #{loaded.size} proposals from cache"
            loaded
          end
        end
      end
    end
  end
end
