# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging/helper'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # A terminal hold is an open question to the owner, not permission to
        # retry the held job. The owner's answer is persisted exactly once,
        # bound to the exact held verification, and is neither re-asked nor
        # re-answered for that hold. New-episode admission is NOT performed
        # here: recording a decision is not admitting a new episode, which
        # stays closed until its independent requirements are implemented.
        class HeldDecision
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          HELD_RECEIPT = 'successor-a-held.json'
          DECISION_RECEIPT = 'successor-owner-decision.json'
          DECISION = /\A[a-z][a-z0-9_]{0,63}\z/

          def initialize(root:, **)
            @root = root
          end

          # Record the owner's decision for the held verification. One decision
          # per held verification (dedup via exclusive create); a stale answer
          # (bound to a different verification identity) is rejected; the held
          # receipt is never modified.
          def record(reference:, decision:, decided_by:, **)
            return rejected(:invalid_reference) unless reference?(reference: reference)
            return rejected(:invalid_decision) unless decision?(decision: decision)
            return rejected(:invalid_decided_by) unless decided_by?(decided_by: decided_by)

            held = read_receipt(name: HELD_RECEIPT)
            return rejected(:no_held_receipt) unless held.is_a?(Hash) && held[:status].to_s == 'held'

            # Stale-answer rejection: the answer must be bound to the SAME
            # held verification identity, not a different (stale) one.
            held_ref = held[:reference]
            return rejected(:stale_answer) unless held_ref.is_a?(Hash) &&
                                                  held_ref[:id] == reference[:id] &&
                                                  held_ref[:record_sha256] == reference[:record_sha256]

            receipt = {
              success:    true,
              status:     'decided',
              decision:   decision.to_s,
              decided_by: decided_by,
              decided_at: Time.now.utc.iso8601,
              reference:  json_load(json_dump(reference)),
              held:       { status: held[:status], reason: held[:reason] }
            }
            path = File.join(root_path, DECISION_RECEIPT)
            return rejected(:decision_already_recorded) if File.exist?(path)

            File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |file|
              file.write(json_dump(receipt))
              file.flush
              file.fsync
            end
            receipt
          rescue Errno::EEXIST => e
            handle_exception(e, level: :warn, operation: :record_held_decision, reason: :decision_already_recorded)
            rejected(:decision_already_recorded)
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :record_held_decision)
            rejected(:decision_unavailable)
          end

          # Read the persisted owner decision for the held verification. A
          # decision bound to a different (stale) verification identity is
          # rejected (returns nil).
          def read(reference:, **)
            return nil unless reference?(reference: reference)

            receipt = read_receipt(name: DECISION_RECEIPT)
            return nil unless receipt.is_a?(Hash) && receipt[:status].to_s == 'decided'

            receipt_ref = receipt[:reference]
            return nil unless receipt_ref.is_a?(Hash) &&
                              receipt_ref[:id] == reference[:id] &&
                              receipt_ref[:record_sha256] == reference[:record_sha256]

            deep_freeze(receipt)
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_held_decision)
            nil
          end

          private

          def reference?(reference:)
            reference.is_a?(Hash) && reference.keys.sort == %i[id kind record_sha256] &&
              reference[:kind] == 'verification' && checksum?(reference[:id]) && checksum?(reference[:record_sha256])
          end

          def decision?(decision:)
            decision.is_a?(String) && DECISION.match?(decision)
          end

          def decided_by?(decided_by:)
            decided_by.is_a?(String) && !decided_by.strip.empty? && decided_by.bytesize <= 256
          end

          def root_path
            File.realpath(@root)
          end

          def read_receipt(name:)
            path = File.join(root_path, name)
            return nil unless File.file?(path) && File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              next nil unless file.stat.file? && file.stat.nlink == 1

              json_load(file.read || '')
            end
          end

          def rejected(reason)
            { success: false, status: :rejected, reason: reason }
          end

          def checksum?(value) = value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)

          def deep_freeze(value)
            case value
            when Hash
              value.each do |key, entry|
                deep_freeze(key)
                deep_freeze(entry)
              end
            when Array
              value.each { |entry| deep_freeze(entry) }
            end
            value.freeze
          end
        end
      end
    end
  end
end
