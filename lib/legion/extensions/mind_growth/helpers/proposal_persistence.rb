# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Cache-backed persistence for proposals and governance votes.
        # Best-effort: degrades to in-memory-only when cache is unavailable.
        class ProposalPersistence
          PROPOSAL_TTL     = 604_800 # 7 days
          VOTES_KEY_SUFFIX = ':votes'
          INDEX_KEY_SUFFIX = ':index'

          def initialize(namespace: 'legion_mind_growth')
            @namespace = namespace
          end

          def save_proposal(proposal_hash)
            return false unless cache_available?

            key = proposal_key(proposal_hash[:id])
            Legion::Cache.set_sync(key, serialize(proposal_hash), ttl: PROPOSAL_TTL)
            update_index(proposal_hash[:id], :add)
            true
          rescue StandardError => e
            log.error "[proposal_persistence] save_proposal failed for #{proposal_hash[:id]}: #{e.message}"
            false
          end

          def load_proposal(id)
            return nil unless cache_available?

            raw = Legion::Cache.get(proposal_key(id)) # rubocop:disable Legion/HelperMigration/DirectCache
            return nil unless raw

            deserialize(raw)
          rescue StandardError => e
            log.error "[proposal_persistence] load_proposal failed for #{id}: #{e.message}"
            nil
          end

          def delete_proposal(id)
            return false unless cache_available?

            Legion::Cache.delete_sync(proposal_key(id))
            update_index(id, :remove)
            true
          rescue StandardError => e
            log.error "[proposal_persistence] delete_proposal failed for #{id}: #{e.message}"
            false
          end

          def load_all_proposals
            return {} unless cache_available?

            ids = load_index
            return {} if ids.empty?

            ids.each_with_object({}) do |id, result|
              p = load_proposal(id)
              result[id] = p if p
            end
          rescue StandardError => e
            log.error "[proposal_persistence] load_all_proposals failed: #{e.message}"
            {}
          end

          def delete_all_proposals
            return false unless cache_available?

            ids = load_index
            ids.each { |id| Legion::Cache.delete_sync(proposal_key(id)) }
            Legion::Cache.delete_sync(index_key)
            true
          rescue StandardError => e
            log.error "[proposal_persistence] delete_all_proposals failed: #{e.message}"
            false
          end

          def save_votes(votes_hash)
            return false unless cache_available?

            Legion::Cache.set_sync(votes_key, serialize(votes_hash), ttl: PROPOSAL_TTL)
            true
          rescue StandardError => e
            log.error "[proposal_persistence] save_votes failed: #{e.message}"
            false
          end

          def load_votes
            return {} unless cache_available?

            raw = Legion::Cache.get(votes_key) # rubocop:disable Legion/HelperMigration/DirectCache
            return {} unless raw

            result = deserialize(raw)
            result.is_a?(Hash) ? result : {}
          rescue StandardError => e
            log.error "[proposal_persistence] load_votes failed: #{e.message}"
            {}
          end

          private

          def cache_available?
            defined?(Legion::Cache) && Legion::Cache.connected? # rubocop:disable Legion/HelperMigration/DirectCache
          end

          def proposal_key(id) = "#{@namespace}:proposal:#{id}"
          def votes_key        = "#{@namespace}#{VOTES_KEY_SUFFIX}"
          def index_key        = "#{@namespace}#{INDEX_KEY_SUFFIX}"

          def update_index(id, operation)
            ids = load_index
            case operation
            when :add    then ids << id unless ids.include?(id)
            when :remove then ids.delete(id)
            end
            Legion::Cache.set_sync(index_key, serialize(ids), ttl: PROPOSAL_TTL)
          end

          def load_index
            raw = Legion::Cache.get(index_key) # rubocop:disable Legion/HelperMigration/DirectCache
            return [] unless raw

            result = deserialize(raw)
            result.is_a?(Array) ? result : []
          rescue StandardError => e
            log.error "[proposal_persistence] load_index failed: #{e.message}"
            []
          end

          def serialize(obj)
            Legion::JSON.dump(obj) # rubocop:disable Legion/HelperMigration/DirectJson
          end

          def deserialize(raw)
            return raw if raw.is_a?(Hash) || raw.is_a?(Array)

            Legion::JSON.load(raw) # rubocop:disable Legion/HelperMigration/DirectJson
          rescue StandardError => e
            log.warn("[mind_growth] deserialize rescued: #{e.class}: #{e.message}")
            nil
          end

          def log
            Legion::Logging
          end
        end
      end
    end
  end
end
