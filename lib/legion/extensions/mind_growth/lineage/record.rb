# frozen_string_literal: true

require 'time'

module Legion
  module Extensions
    module MindGrowth
      module Lineage
        # Builds and validates a single canonical lineage record.
        #
        # A record is a frozen Hash with symbol keys. The canonical byte form is
        # the record's fields (excluding :record_hash) with keys sorted, generated
        # with Legion::JSON.generate, preserving the original Ruby JSON bytes,
        # and its SHA256 hex digest is :record_hash.
        class Record
          extend Legion::JSON::Helper

          FIELDS = %i[
            schema_version
            generation_id
            parent_generation_id
            base_snapshot_digest
            selection_ref
            approval_ref
            restart_proof_ref
            rollback_target
            actor
            appended_at
            prev_record_hash
          ].freeze

          DIGEST = /\A[0-9a-f]{64}\z/
          EVENTS = %w[rollback reselection].freeze

          class RecordError < StandardError; end

          class << self
            # Builds a record from the given arguments plus prev_record_hash
            # (nil for the first record in a chain).
            # Raises RecordError on any invalid field.
            def build(generation_id:, parent_generation_id:, base_snapshot_digest:, selection_ref:, # rubocop:disable Metrics/ParameterLists
                      approval_ref:, restart_proof_ref:, rollback_target:, actor:, now:, prev_record_hash: nil, event: nil)
              process_fields(
                generation_id:        generation_id,
                parent_generation_id: parent_generation_id,
                base_snapshot_digest: base_snapshot_digest,
                selection_ref:        selection_ref,
                approval_ref:         approval_ref,
                restart_proof_ref:    restart_proof_ref,
                rollback_target:      rollback_target,
                actor:                actor,
                appended_at:          format_timestamp(now),
                prev_record_hash:     prev_record_hash,
                event:                event
              )

              record = {
                schema_version:       event ? 2 : 1,
                generation_id:        generation_id,
                parent_generation_id: parent_generation_id,
                base_snapshot_digest: base_snapshot_digest,
                selection_ref:        selection_ref,
                approval_ref:         approval_ref,
                restart_proof_ref:    restart_proof_ref,
                rollback_target:      rollback_target,
                actor:                actor,
                appended_at:          format_timestamp(now),
                prev_record_hash:     prev_record_hash
              }
              record[:event] = event if event
              record[:record_hash] = digest_for(record)
              record.freeze
              record
            end

            # Re-hashes a record and raises RecordError if the stored digest
            # does not match the canonical recomputation.
            def process_record_hash(record)
              normalized = symbolize_keys(record)
              raise RecordError, 'missing record_hash' unless normalized.key?(:record_hash)

              expected = digest_for(normalized.except(:record_hash))
              raise RecordError, "record_hash mismatch: expected #{expected}, got #{normalized[:record_hash]}" unless normalized[:record_hash] == expected

              true
            end

            # Recomputes the record_hash for any record-shaped Hash without
            # asserting. Exposed for validators and specs.
            def compute_hash(record)
              normalized = symbolize_keys(record)
              digest_for(normalized.except(:record_hash))
            end

            def canonical_bytes(record)
              sorted = record.transform_keys(&:to_s).sort.to_h
              json_generate(sorted)
            end

            def validate_record(record)
              normalized = symbolize_keys(record)
              process_fields(**normalized)
              true
            end

            private

            def symbolize_keys(value)
              return value unless value.is_a?(Hash)

              value.each_with_object({}) do |(key, child), result|
                result[key.to_sym] = symbolize_keys(child)
              end
            end

            def digest_for(fields)
              keys = FIELDS.dup
              keys << :event if fields[:event]
              canonical_fields = {}
              keys.each { |key| canonical_fields[key] = fields.fetch(key) }
              canonical_fields[:schema_version] = fields.fetch(:schema_version)
              sorted = canonical_fields.transform_keys(&:to_s).sort.to_h
              Digest::SHA256.hexdigest(json_generate(sorted))
            end

            def process_fields(**fields) # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
              raise RecordError, 'event must be nil or a recovery event kind' unless fields[:event].nil? || EVENTS.include?(fields[:event])

              expected_schema = fields[:event] ? 2 : 1
              raise RecordError, "schema_version must be #{expected_schema}" unless fields[:schema_version].nil? || fields[:schema_version] == expected_schema

              raise RecordError, 'generation_id must be a nonempty string' unless fields[:generation_id].is_a?(String) && !fields[:generation_id].empty?

              unless fields[:parent_generation_id].nil? ||
                     (fields[:parent_generation_id].is_a?(String) && !fields[:parent_generation_id].empty?)
                raise RecordError, 'parent_generation_id must be nil or a nonempty string'
              end

              raise RecordError, 'base_snapshot_digest must be a 64-char lowercase hex SHA256' unless valid_digest?(fields[:base_snapshot_digest])

              %i[selection_ref approval_ref restart_proof_ref rollback_target actor].each do |key|
                raise RecordError, "#{key} must be a nonempty string" unless fields[key].is_a?(String) && !fields[key].empty?
              end

              raise RecordError, 'appended_at must be an RFC 3339 UTC timestamp' unless valid_timestamp?(fields[:appended_at])

              unless fields[:prev_record_hash].nil? || valid_digest?(fields[:prev_record_hash])
                raise RecordError, 'prev_record_hash must be nil or a 64-char lowercase hex SHA256'
              end

              true
            end

            def valid_digest?(value)
              value.is_a?(String) && value.match?(DIGEST)
            end

            def valid_timestamp?(value)
              return false unless value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z\z/)

              ::Time.iso8601(value)
              true
            rescue ArgumentError => e
              raise RecordError, "invalid timestamp: #{e.message}", cause: e
            end

            def format_timestamp(now)
              now.utc.strftime('%Y-%m-%dT%H:%M:%SZ')
            end
          end
        end
      end
    end
  end
end
