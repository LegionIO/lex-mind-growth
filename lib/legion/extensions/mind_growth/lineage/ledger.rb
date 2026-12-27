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

          def append_record(generation_id:, parent_generation_id:, base_snapshot_digest:, selection_ref:, # rubocop:disable Metrics/ParameterLists
                            approval_ref:, restart_proof_ref:, rollback_target:, actor:, now: ::Time.now, event: nil)
            records = read
            previous = records.last
            expected_parent = resolve_expected_parent(previous: previous, event: event)
            raise Record::RecordError, "parent_generation_id must be #{expected_parent.inspect}" if parent_generation_id != expected_parent
            if event && records.none? { |r| r[:generation_id] == rollback_target }
              raise Record::RecordError, "event target must exist in the chain: #{rollback_target}"
            end
            raise Record::RecordError, "duplicate generation_id: #{generation_id}" if records.any? { |r| r[:generation_id] == generation_id }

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
              prev_record_hash:     previous && previous[:record_hash],
              event:                event
            )
            append_line(record)
            record[:record_hash]
          end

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
              expected_parent = resolve_expected_parent(previous: previous, event: record[:event])
              unless record[:parent_generation_id] == expected_parent
                raise ChainIntegrityError.new(:parent_mismatch, "line #{index + 1}: expected #{expected_parent.inspect}")
              end

              if record[:event] && records[0...index].none? { |r| r[:generation_id] == record[:rollback_target] }
                raise ChainIntegrityError.new(:event_target_missing, "line #{index + 1}: #{record[:rollback_target]}")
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

          # An event record's parent is the immediately preceding record
          # (chronological). A generation record after an event parents to the
          # event's rollback_target — the generation that became active.
          def resolve_expected_parent(previous:, event:)
            return nil if previous.nil?
            return previous[:generation_id] if event

            previous[:event] ? previous[:rollback_target] : previous[:generation_id]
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
