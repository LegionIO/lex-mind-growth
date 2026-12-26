# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/spec_execution_custody'
require 'legion/extensions/mind_growth/helpers/canonical_snapshot_custody'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Pure validation of bytes already read through the controller's pinned
        # input boundary. This helper never reads files or executes a candidate.
        class ExecutionRecordCustody
          include Legion::JSON::Helper

          def valid?(record:, kind:, prelude:, spec:, runner_sha256:, mapping: nil,
                     verification_dependencies: nil, **options)
            snapshot_helper_sha256 = options[:snapshot_helper_sha256]
            return false unless record?(record: record, kind: kind)

            binding = record[:binding]
            request = binding[:request]
            operation = operation(record: record, kind: kind)
            return false unless operation && inputs?(binding: binding, operation: operation, prelude: prelude, spec: spec, runner_sha256: runner_sha256)

            measured = measurement(record: record, kind: kind)
            sources = string_keys(value: measured[:sources])
            digests = string_keys(value: measured[:digests])
            return false unless source_record?(record: record, kind: kind, sources: sources, digests: digests)

            execution = measured[:execution]
            return false unless stages?(execution: execution)

            stage = execution[:stages][:specs]
            return false unless snapshot_custody?(record: record, kind: kind, sources: sources, setup: prelude, stage: stage,
                                                  dependencies: verification_dependencies, helper_sha256: snapshot_helper_sha256,
                                                  deployment_source: options[:deployment_source], selected_snapshot: options[:selected_snapshot])

            code = assembled_code(request: request, setup: prelude, source: sources.fetch(request[:path]))
            return false unless Legion::Extensions::MindGrowth::Helpers::SpecExecutionCustody.new.valid?(
              stage: stage, code_sha256: Digest::SHA256.hexdigest(code), spec_sha256: request[:spec_sha256]
            )
            return false unless summary?(stage: stage, counts: measured[:counts])
            return false unless before_execution?(record: record, kind: kind, prelude: prelude, mapping: mapping)

            required = kind == 'evaluation' || record[:classification] == 'behavioral_revision'
            suite?(mapping: mapping, request: request, binding: binding, stage: stage, required: required)
          end

          private

          def measurement(record:, kind:)
            if kind == 'evaluation'
              { sources: record[:input_sources], digests: record[:binding][:source_digests], execution: record[:evaluation], counts: record[:counts] }
            else
              { sources: record[:candidate_sources], digests: record[:binding][:candidate_digests], execution: record[:candidate], counts: nil }
            end
          end

          def snapshot_custody?(record:, kind:, sources:, setup:, stage:, dependencies:, helper_sha256:, **identity)
            request = record[:binding][:request]
            if request[:source_layout] == 'canonical'
              return Legion::Extensions::MindGrowth::Helpers::CanonicalSnapshotCustody.new.valid?(
                record: record, kind: kind, sources: sources, setup: setup,
                verification_dependencies: dependencies, snapshot_helper_sha256: helper_sha256, **identity
              )
            end

            return false if request.keys.intersect?(%i[source_layout verification_dependencies_path verification_dependencies_sha256])
            return false if record[:binding].key?(:source_snapshot)
            return false if stage.is_a?(Hash) && stage[:evidence].is_a?(Hash) && stage[:evidence].key?(:source_snapshot)

            dependencies.nil? && helper_sha256.nil?
          end

          def assembled_code(request:, setup:, source:)
            request[:source_layout] == 'canonical' ? source : "#{setup}\n#{source}"
          end

          def record?(record:, kind:)
            %w[evaluation verification].include?(kind) && record.is_a?(Hash) && record[:binding].is_a?(Hash) && record[:binding][:request].is_a?(Hash)
          end

          def operation(record:, kind:)
            return 'evaluate_behavior' if kind == 'evaluation'
            return 'review_generated' unless record[:classification] == 'behavioral_revision'
            return unless record[:binding][:request][:mode] == 'baseline' && record[:approved] == false
            return if %i[approval verdict].any? { |key| record.key?(key) }
            return unless [true, false].include?(record[:qualified]) && %i[baseline candidate].all? { |key| behavior_execution?(execution: record[key]) }

            'evaluate_behavior'
          end

          def behavior_execution?(execution:)
            return false unless stages?(execution: execution) && execution.keys.sort == %i[passed stages]

            execution[:stages].keys.sort == %i[security specs syntax] && [true, false].include?(execution[:passed]) &&
              execution[:passed] == execution.dig(:stages, :specs, :passed)
          end

          def inputs?(binding:, operation:, prelude:, spec:, runner_sha256:)
            request = binding[:request]
            pinned?(bytes: prelude, checksum: request[:prelude_sha256]) && pinned?(bytes: spec, checksum: request[:spec_sha256]) &&
              runner?(verifier: binding[:verifier], operation: operation, expected: runner_sha256)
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

          def runner?(verifier:, operation:, expected:)
            return false unless verifier.is_a?(Hash) && checksum?(value: verifier[:source_sha256]) && verifier[:runner].is_a?(Hash)

            runner = verifier[:runner]
            verifier[:name] == "Legion::Extensions::Eval::Client##{operation}" && checksum?(value: expected) && runner[:sha256] == expected &&
              runner[:path].is_a?(String) && runner[:path].start_with?('/') && runner[:path].end_with?('.rb')
          end

          def before_execution?(record:, kind:, prelude:, mapping:)
            return true unless kind == 'verification'

            required = record[:classification] == 'behavioral_revision'
            binding = record[:binding]
            return !required unless record.key?(:before_sources) || binding.key?(:before_digests)

            before = string_keys(value: record[:before_sources])
            digests = string_keys(value: binding[:before_digests])
            request = binding[:request]
            return false unless sources?(sources: before, digests: digests) && before.key?(request[:path]) && stages?(execution: record[:baseline])

            stage = record[:baseline][:stages][:specs]
            code = assembled_code(request: request, setup: prelude, source: before.fetch(request[:path]))
            return false unless Legion::Extensions::MindGrowth::Helpers::SpecExecutionCustody.new.valid?(
              stage: stage, code_sha256: Digest::SHA256.hexdigest(code), spec_sha256: request[:spec_sha256]
            )
            return false unless summary?(stage:  stage,
                                         counts: nil) && suite?(mapping: mapping, request: request, binding: binding,
                                                                stage: stage, required: required)

            !required || record[:qualified] == behavioral_gain?(before: stage, after: record[:candidate][:stages][:specs])
          end

          def behavioral_gain?(before:, after:)
            before[:passed] == false && after[:passed] == true &&
              before[:evidence][:counts].values_at(:examples, :pending) == after[:evidence][:counts].values_at(:examples, :pending)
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
