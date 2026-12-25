# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/spec_execution_custody'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Pure validation of bytes already read through the controller's pinned
        # input boundary. This helper never reads files or executes a candidate.
        class ExecutionRecordCustody
          include Legion::JSON::Helper

          def valid?(record:, kind:, prelude:, spec:, runner_sha256:, mapping: nil, **)
            return false unless record?(record: record, kind: kind)

            binding = record[:binding]
            request = binding[:request]
            return false unless inputs?(binding: binding, kind: kind, prelude: prelude, spec: spec, runner_sha256: runner_sha256)

            sources = string_keys(value: kind == 'evaluation' ? record[:input_sources] : record[:candidate_sources])
            digests = string_keys(value: kind == 'evaluation' ? binding[:source_digests] : binding[:candidate_digests])
            return false unless source_record?(record: record, kind: kind, sources: sources, digests: digests)

            execution = kind == 'evaluation' ? record[:evaluation] : record[:candidate]
            return false unless stages?(execution: execution)

            stage = execution[:stages][:specs]
            code = "#{prelude}\n#{sources.fetch(request[:path])}"
            return false unless Legion::Extensions::MindGrowth::Helpers::SpecExecutionCustody.new.valid?(
              stage: stage, code_sha256: Digest::SHA256.hexdigest(code), spec_sha256: request[:spec_sha256]
            )
            return false unless summary?(stage: stage, counts: kind == 'evaluation' ? record[:counts] : nil)

            suite?(mapping: mapping, request: request, binding: binding, stage: stage, required: kind == 'evaluation')
          end

          private

          def record?(record:, kind:)
            %w[evaluation verification].include?(kind) && record.is_a?(Hash) && record[:binding].is_a?(Hash) && record[:binding][:request].is_a?(Hash)
          end

          def inputs?(binding:, kind:, prelude:, spec:, runner_sha256:)
            request = binding[:request]
            pinned?(bytes: prelude, checksum: request[:prelude_sha256]) && pinned?(bytes: spec, checksum: request[:spec_sha256]) &&
              runner?(verifier: binding[:verifier], kind: kind, expected: runner_sha256)
          end

          def source_record?(record:, kind:, sources:, digests:)
            request = record[:binding][:request]
            return false unless sources?(sources: sources, digests: digests) && sources.key?(request[:path])
            return true unless kind == 'evaluation'

            request[:mode] == 'baseline' && record[:classification] == 'independent_baseline' && record[:counts].is_a?(Hash)
          end

          def stages?(execution:)
            execution.is_a?(Hash) && execution[:stages].is_a?(Hash)
          end

          def runner?(verifier:, kind:, expected:)
            return false unless verifier.is_a?(Hash) && checksum?(value: verifier[:source_sha256]) && verifier[:runner].is_a?(Hash)

            runner = verifier[:runner]
            method = kind == 'evaluation' ? 'evaluate_behavior' : 'review_generated'
            verifier[:name] == "Legion::Extensions::Eval::Client##{method}" && checksum?(value: expected) && runner[:sha256] == expected &&
              runner[:path].is_a?(String) && runner[:path].start_with?('/') && runner[:path].end_with?('.rb')
          end

          def sources?(sources:, digests:)
            return false unless sources.is_a?(Hash) && !sources.empty? && digests.is_a?(Hash) && sources.keys.sort == digests.keys.sort

            sources.all? { |path, bytes| path.is_a?(String) && pinned?(bytes: bytes, checksum: digests[path]) }
          end

          def summary?(stage:, counts:)
            match = stage[:output].to_s.match(/\A(\d+) examples?, (\d+) failures?(?:, (\d+) pending)?\z/)
            return false unless match

            observed = { examples: match[1].to_i, failures: match[2].to_i, pending: match[3].to_i }
            evidence = stage[:evidence][:counts]
            observed == evidence.slice(:examples, :failures, :pending) && (counts.nil? || counts == observed)
          end

          def suite?(mapping:, request:, binding:, stage:, required:)
            return !required && !request.key?(:suite_sha256) && !request.key?(:suite_path) if mapping.nil?
            return false unless mapping_input?(mapping: mapping, request: request)

            suite = json_load(mapping)
            return false unless suite_identity?(suite: suite, request: request, binding: binding)

            rows = suite[:required_checks]
            return false unless mapping_rows?(rows: rows, spec_sha256: request[:spec_sha256])

            suite_counts?(suite: suite, rows: rows, evidence: stage[:evidence])
          end

          def mapping_input?(mapping:, request:)
            pinned?(bytes: mapping, checksum: request[:suite_sha256]) && request[:suite_path].is_a?(String) && request[:suite_path].start_with?('/')
          end

          def suite_identity?(suite:, request:, binding:)
            return false unless suite.is_a?(Hash) && suite[:spec_sha256] == request[:spec_sha256] && suite[:prelude_sha256] == request[:prelude_sha256]

            origin = string_keys(value: binding[:source_digests])
            return false unless origin && checksum?(value: suite[:source_sha256]) && suite[:source_sha256] == origin[request[:path]]

            checksum?(value: suite[:verifier_sha256]) && checksum?(value: suite[:case_manifest_sha256])
          end

          def mapping_rows?(rows:, spec_sha256:)
            return false unless rows.is_a?(Array) && !rows.empty? && rows.all? { |row| mapping_row?(row: row, spec_sha256: spec_sha256) }

            %i[check_id native_rspec_id opaque_example_id].all? { |key| rows.map { |row| row[key] }.uniq.size == rows.size }
          end

          def suite_counts?(suite:, rows:, evidence:)
            suite.values_at(:required_pending, :required_suite_errors) == [0, 0] && suite[:required_example_count] == rows.size &&
              evidence[:counts][:examples] == rows.size && evidence[:examples].map { |row| row[:id] }.sort == rows.map { |row| row[:opaque_example_id] }.sort
          end

          def mapping_row?(row:, spec_sha256:)
            return false unless row.is_a?(Hash) && row.keys.sort == %i[check_id native_rspec_id opaque_example_id]
            return false unless %i[check_id native_rspec_id].all? { |key| row[key].is_a?(String) && !row[key].empty? }

            row[:opaque_example_id] == Digest::SHA256.hexdigest(json_dump([spec_sha256, row[:native_rspec_id]]))
          end

          def string_keys(value:)
            return unless value.is_a?(Hash) && value.keys.all? { |key| key.is_a?(String) || key.is_a?(Symbol) }
            return unless value.keys.map(&:to_s).uniq.size == value.size

            value.transform_keys(&:to_s)
          end

          def pinned?(bytes:, checksum:)
            bytes.is_a?(String) && checksum?(value: checksum) && Digest::SHA256.hexdigest(bytes) == checksum
          end

          def checksum?(value:)
            value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)
          end
        end
      end
    end
  end
end
