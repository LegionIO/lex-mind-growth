# frozen_string_literal: true

require 'timeout'
require 'legion/logging'
require 'legion/cache'
require 'legion/json'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Cache-backed persistence for proposals and governance votes.
        # Best-effort: degrades to in-memory-only when cache is unavailable.
        class ProposalPersistence
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          include Legion::Cache::Helper
          include Legion::JSON::Helper

          VOTES_KEY = ':votes'
          INDEX_KEY = ':index'

          attr_reader :cache_namespace

          def initialize(namespace: 'legion_mind_growth', **)
            @cache_namespace = namespace
          end

          def save_proposal(proposal_hash)
            return false unless cache_connected?

            retention = settings[:proposal_persistence]
            validate_counts!(section: :proposal_persistence, values: retention, keys: [:ttl_seconds])
            ttl = retention[:ttl_seconds]
            key = proposal_key(proposal_hash[:id])
            cache_set(key, json_dump(proposal_hash), ttl: ttl)
            update_index(proposal_hash[:id], :add, ttl: ttl)
            true
          rescue IOError, SystemCallError, Timeout::Error, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :save_proposal, proposal_id: proposal_hash[:id])
            false
          end

          def load_proposal(id)
            return nil unless cache_connected?

            raw = cache_get(proposal_key(id))
            return nil unless raw

            result = deserialize(raw)
            result if result.is_a?(Hash)
          rescue IOError, SystemCallError, Timeout::Error, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :load_proposal, proposal_id: id)
            nil
          end

          def delete_proposal(id)
            return false unless cache_connected?

            retention = settings[:proposal_persistence]
            validate_counts!(section: :proposal_persistence, values: retention, keys: [:ttl_seconds])
            ttl = retention[:ttl_seconds]
            cache_delete(proposal_key(id))
            update_index(id, :remove, ttl: ttl)
            true
          rescue IOError, SystemCallError, Timeout::Error, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :delete_proposal, proposal_id: id)
            false
          end

          def load_all_proposals
            return {} unless cache_connected?

            ids = load_index
            return {} if ids.empty?

            ids.each_with_object({}) do |id, result|
              p = load_proposal(id)
              result[id] = p if p
            end
          rescue IOError, SystemCallError, Timeout::Error, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :load_all_proposals)
            {}
          end

          def delete_all_proposals
            return false unless cache_connected?

            ids = load_index
            ids.each { |id| cache_delete(proposal_key(id)) }
            cache_delete(INDEX_KEY)
            true
          rescue IOError, SystemCallError, Timeout::Error, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :delete_all_proposals)
            false
          end

          def save_votes(votes_hash)
            return false unless cache_connected?

            retention = settings[:proposal_persistence]
            validate_counts!(section: :proposal_persistence, values: retention, keys: [:ttl_seconds])
            ttl = retention[:ttl_seconds]
            cache_set(VOTES_KEY, json_dump(votes_hash), ttl: ttl)
            true
          rescue IOError, SystemCallError, Timeout::Error, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :save_votes)
            false
          end

          def load_votes
            return {} unless cache_connected?

            raw = cache_get(VOTES_KEY)
            return {} unless raw

            result = deserialize(raw)
            result.is_a?(Hash) ? result : {}
          rescue IOError, SystemCallError, Timeout::Error, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :load_votes)
            {}
          end

          private

          def proposal_key(id) = ":proposal:#{id}"

          def update_index(id, operation, ttl:)
            ids = load_index
            case operation
            when :add    then ids << id unless ids.include?(id)
            when :remove then ids.delete(id)
            end
            cache_set(INDEX_KEY, json_dump(ids), ttl: ttl)
          end

          def load_index
            raw = cache_get(INDEX_KEY)
            return [] unless raw

            result = deserialize(raw)
            result.is_a?(Array) ? result : []
          end

          def deserialize(raw)
            return raw if raw.is_a?(Hash) || raw.is_a?(Array)
            return unless raw.is_a?(String)

            json_load(raw)
          end
        end
      end
    end
  end
end
