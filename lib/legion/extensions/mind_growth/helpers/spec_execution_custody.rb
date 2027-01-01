# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        class SpecExecutionCustody
          include Legion::JSON::Helper

          def valid?(stage:, code_sha256:, spec_sha256:, **)
            return false unless checksum?(value: code_sha256) && checksum?(value: spec_sha256)
            return false unless stage.is_a?(Hash) && stage[:evidence].is_a?(Hash)

            evidence = stage[:evidence]
            return false unless evidence_identity?(evidence: evidence, stage: stage, code_sha256: code_sha256, spec_sha256: spec_sha256)
            return false unless counts?(counts: evidence[:counts], rows: evidence[:examples])

            if stage[:passed] == true
              stage[:exit_code].zero? && evidence[:counts][:failures].zero?
            else
              stage[:passed] == false && stage[:exit_code] == 1 && evidence[:counts][:failures].positive?
            end
          end

          private

          def evidence_identity?(evidence:, stage:, code_sha256:, spec_sha256:)
            evidence[:pid].is_a?(Integer) && evidence[:pid].positive? && evidence[:exit_code] == stage[:exit_code] &&
              evidence[:code_sha256] == code_sha256 && evidence[:spec_sha256] == spec_sha256 && checksum?(value: evidence[:report_sha256]) &&
              evidence[:evidence_sha256] == Digest::SHA256.hexdigest(json_dump(evidence.except(:evidence_sha256)))
          end

          def counts?(counts:, rows:)
            return false unless count_totals?(counts: counts)
            return false unless example_set?(rows: rows, count: counts[:examples])

            rows.count { |row| row[:status] == 'passed' } == counts[:passed] && rows.count { |row| row[:status] == 'failed' } == counts[:failures]
          end

          def count_totals?(counts:)
            return false unless counts.is_a?(Hash) && counts.keys.sort == %i[errors examples failures passed pending]
            return false unless counts.values.all? { |value| value.is_a?(Integer) && value >= 0 }
            return false unless counts[:examples].positive? && counts[:errors].zero? && counts[:pending].zero?

            counts[:passed] + counts[:failures] == counts[:examples]
          end

          def example_set?(rows:, count:)
            rows.is_a?(Array) && rows.size == count && rows.all? { |row| example?(row: row) } && rows.map { |row| row[:id] }.uniq.size == rows.size
          end

          def example?(row:)
            row.is_a?(Hash) && row.keys.sort == %i[id status] && checksum?(value: row[:id]) && %w[passed failed].include?(row[:status])
          end

          def checksum?(value:)
            value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)
          end
        end
      end
    end
  end
end
