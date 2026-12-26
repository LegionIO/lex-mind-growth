# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Lineage
        # Durable append-only JSONL ledger for generation lineage records.
        class Ledger
          attr_reader :path

          def initialize(path:)
            @path = ::File.expand_path(path.to_s)
          end

          # rubocop:disable Metrics/ParameterLists
          def append_record(generation_id:, parent_generation_id:, base_snapshot_digest:, selection_ref:,
                            approval_ref:, restart_proof_ref:, rollback_target:, actor:, now: ::Time.now)
            records = read
            previous = records.last
            expected_parent = previous && previous[:generation_id]
            raise Record::RecordError, "parent_generation_id must be #{expected_parent.inspect}" if parent_generation_id != expected_parent
            raise Record::RecordError, "duplicate generation_id: #{generation_id}" if records.any? { |record| record[:generation_id] == generation_id }

            record = Record.build(
              generation_id:        generation_id,
              parent_generation_id: parent_generation_id,
              base_snapshot_digest: base_snapshot_digest,
              selection_ref:        selection_ref,
              approval_ref:         approval_ref,
              restart_proof_ref:    restart_proof_ref,
              rollback_target:      rollback_target,
              actor:                actor,
              now:                  now,
              prev_record_hash:     previous && previous[:record_hash]
            )
            append_line(record)
            record[:record_hash]
          end
          # rubocop:enable Metrics/ParameterLists

          def read
            return [] unless ::File.exist?(path)

            ::File.foreach(path).with_index.filter_map do |line, index|
              next if line.strip.empty?

              begin
                parsed = ::JSON.parse(line, symbolize_names: true)
                raise ::JSON::ParserError, 'record must be an object' unless parsed.is_a?(Hash)

                parsed
              rescue ::JSON::ParserError => e
                raise ChainIntegrityError.new(:malformed_record, "line #{index + 1}: #{e.message}")
              end
            end
          end

          def validate!
            records = read
            seen = {}
            records.each_with_index do |record, index|
              validate_record!(record, index)
              generation_id = record[:generation_id]
              raise ChainIntegrityError.new(:duplicate_generation, "line #{index + 1}: #{generation_id}") if seen.key?(generation_id)

              seen[generation_id] = true
              previous = index.zero? ? nil : records[index - 1]
              expected_parent = previous && previous[:generation_id]
              unless record[:parent_generation_id] == expected_parent
                raise ChainIntegrityError.new(:parent_mismatch, "line #{index + 1}: expected #{expected_parent.inspect}")
              end

              expected_previous_hash = previous && previous[:record_hash]
              unless record[:prev_record_hash] == expected_previous_hash
                raise ChainIntegrityError.new(:hash_link_mismatch, "line #{index + 1}: previous hash link does not match")
              end
            end
            :ok
          end

          private

          def append_line(record)
            ::FileUtils.mkdir_p(::File.dirname(path))
            line = "#{Record.canonical_bytes(record)}\n"
            ::File.open(path, ::File::WRONLY | ::File::APPEND | ::File::CREAT, 0o644) do |file|
              file.write(line)
              file.flush
              file.fsync
            end
          end

          def validate_record!(record, index)
            raise ChainIntegrityError.new(:malformed_record, "line #{index + 1}: record must be an object") unless record.is_a?(Hash)

            Record.validate_record(record)
            Record.process_record_hash(record)
          rescue Record::RecordError => e
            reason = e.message.start_with?('record_hash') ? :hash_mismatch : :malformed_record
            raise ChainIntegrityError.new(reason, "line #{index + 1}: #{e.message}")
          end
        end

        class ChainIntegrityError < StandardError
          attr_reader :reason

          def initialize(reason, message)
            @reason = reason
            super(message)
          end
        end
      end
    end
  end
end
