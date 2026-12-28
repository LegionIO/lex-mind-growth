# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/json/helper'
require 'legion/extensions/exec/helpers/public_call'
require 'legion/logging'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        class TransferVerifier
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          ROOT = File.expand_path('../../../../../spec/support/growth_controls/transfer', __dir__).freeze
          FILES = %i[source_file scope_file mapping_file spec_file control_file prelude_file sealed_data_file].freeze

          def self.for_case(case_id:)
            new.case_inputs(case_id: case_id)
          end

          # Eval stages the sealed vectors beside the trusted, pinned case spec,
          # not beside a copy of the entire author's controls directory.
          def self.verify_staged(case_id:, module_name:, required_checks:, regression_checks:, required_vectors:,
                                 source:, source_sha256:, sealed_data:)
            sealed_data_path = sealed_data.fetch(:path)
            sealed_data_sha256 = sealed_data.fetch(:sha256)
            inputs = { module_name: module_name, required_checks: required_checks, regression_checks: regression_checks,
                       required_vectors: required_vectors, sealed_data_file: sealed_data }
            new(root: File.dirname(sealed_data_path)).send(
              :verify_inputs, case_id: case_id, source: source, source_sha256: source_sha256, inputs: inputs,
              sealed_data_path: sealed_data_path, sealed_data_sha256: sealed_data_sha256
            )
          end

          def initialize(root: ROOT, executor: nil, **)
            @root = File.realpath(root)
            @executor = executor || Legion::Extensions::Exec::Helpers::PublicCall.new
          rescue IOError, SystemCallError => e
            raise ArgumentError, "transfer controls unavailable: #{e.message}"
          end

          def case_inputs(case_id:)
            manifest = read_json(path: File.join(@root, 'case_manifest.json'))
            rows = manifest.fetch(:cases)
            raise ArgumentError, 'invalid transfer cases' unless rows.is_a?(Array) && rows.all?(Hash) && rows.map do |item|
              item[:case_id]
            end.uniq.size == rows.size

            row = rows.find { |entry| entry[:case_id] == case_id }
            raise ArgumentError, 'unknown transfer case' unless row

            refs = row.fetch(:files)
            raise ArgumentError, 'invalid transfer files' unless refs.is_a?(Hash) && refs.keys.sort == FILES.sort

            refs.each do |name, reference|
              next if name == :sealed_data_file && reference.is_a?(Hash) && reference[:path].nil? && checksum?(reference[:sha256])

              verify_reference(reference: reference)
            end
            validate_case_documents!(row: row, refs: refs)
            refs.merge(case_id: case_id, module_name: row.fetch(:module), required_checks: row.fetch(:required_checks),
                       regression_checks: row.fetch(:regression_checks), required_vectors: row.fetch(:required_vectors)).freeze
          rescue KeyError, TypeError, Legion::JSON::ParseError => e
            raise ArgumentError, "invalid transfer case: #{e.message}"
          end

          def verify(case_id:, source:, source_sha256:, sealed_data_path:, sealed_data_sha256:, **)
            inputs = case_inputs(case_id: case_id)
            verify_inputs(case_id: case_id, source: source, source_sha256: source_sha256, inputs: inputs,
                          sealed_data_path: sealed_data_path, sealed_data_sha256: sealed_data_sha256)
          end

          private

          def verify_inputs(case_id:, source:, source_sha256:, inputs:, sealed_data_path:, sealed_data_sha256:)
            checks = inputs[:required_checks]
            protected_ids = inputs[:regression_checks]
            unless checks.is_a?(Array) && checks.any? && checks.uniq == checks && protected_ids.is_a?(Array) &&
                   (protected_ids - checks).empty? && inputs[:required_vectors].is_a?(Integer) && inputs[:required_vectors] >= checks.size
              return unassessed(case_id: case_id, reason: :invalid_sealed_data)
            end

            return unassessed(case_id: case_id, reason: :invalid_source) unless valid_source_identity?(source: source, sha256: source_sha256)

            pin = inputs.fetch(:sealed_data_file)
            return unassessed(case_id: case_id, reason: :sealed_data_mismatch) if pin[:path] && sealed_data_sha256 != pin[:sha256]

            sealed = read_sealed(path: sealed_data_path, expected: sealed_data_sha256)
            return unassessed(case_id: case_id, reason: :sealed_data_unavailable) unless sealed

            checks = validate_checks(data: sealed, inputs: inputs)
            return unassessed(case_id: case_id, reason: :invalid_sealed_data) unless checks

            execute_and_assess(case_id: case_id, source: source, source_sha256: source_sha256,
                               checks: checks, sealed_data_path: sealed_data_path,
                               sealed_data_sha256: sealed_data_sha256, inputs: inputs)
          rescue IOError, SystemCallError, Legion::JSON::ParseError => e
            { case_id: case_id, status: 'unassessed', reason: :transfer_verification_unavailable, error: e.class.name }
          end

          def valid_source_identity?(source:, sha256:)
            source.is_a?(String) && checksum?(sha256) && Digest::SHA256.hexdigest(source) == sha256
          end

          def execute_and_assess(case_id:, source:, source_sha256:, checks:, sealed_data_path:, sealed_data_sha256:, inputs:)
            vectors = checks.flat_map { |check| check.fetch(:vectors) }
            denied = controller_protected_paths(sealed_data_path: sealed_data_path)
            result = @executor.call(source: source, module_name: inputs.fetch(:module_name),
                                    payloads: vectors.map { |vector| vector.fetch(:input) },
                                    protected_paths: denied)
            return unassessed(case_id: case_id, reason: result[:reason] || :isolated_execution_failed) unless result[:success] == true

            execution = result[:execution]
            unless valid_execution?(execution: execution, source_sha256: source_sha256, denied: denied)
              return unassessed(case_id: case_id, reason: :invalid_transfer_execution)
            end

            observations = result[:observations]
            return unassessed(case_id: case_id, reason: :invalid_observations) unless observations.is_a?(Array) && observations.size == vectors.size

            rows = compare_checks(checks: checks, observations: observations)
            { case_id: case_id, status: 'assessed', checks: rows, executed_vectors: observations.size,
              required_vectors: vectors.size, passed: rows.all? { |row| row.fetch(:passed) },
              execution: execution.merge(sealed_data_sha256: sealed_data_sha256, case_id: case_id) }
          end

          def valid_execution?(execution:, source_sha256:, denied:)
            return false unless execution in { boundary: :seatbelt, pid: Integer, source_sha256: ^source_sha256, protected_paths: Array }

            execution[:pid].positive? && execution[:pid] != ::Process.pid && (denied - execution[:protected_paths]).empty?
          end

          def validate_case_documents!(row:, refs:)
            validate_scope_identity!(row: row, refs: refs)
            validate_check_mapping!(row: row, refs: refs)
          end

          def validate_scope_identity!(row:, refs:)
            scope = read_json(path: File.join(@root, refs.fetch(:scope_file).fetch(:path)))
            valid = scope.is_a?(Hash) && scope[:case_id] == row[:case_id] &&
                    scope[:method] == 'call' && scope[:module] == row[:module] &&
                    scope[:source_path] == row.fetch(:source_path, refs.dig(:source_file, :path)) &&
                    scope[:source_sha256] == refs.dig(:source_file, :sha256)
            raise ArgumentError, 'invalid transfer scope' unless valid
          end

          def validate_check_mapping!(row:, refs:)
            checks = read_json(path: File.expand_path(refs.fetch(:mapping_file).fetch(:path), @root)).fetch(:required_checks)
            control = read_json(path: File.expand_path(refs.fetch(:control_file).fetch(:path), @root))
            expected = row.fetch(:required_checks)
            return if valid_check_mapping?(checks: checks, control: control, expected: expected, vectors: row[:required_vectors])

            raise ArgumentError, 'invalid transfer check mapping'
          end

          def valid_check_mapping?(checks:, control:, expected:, vectors:)
            return false unless expected.is_a?(Array) && !expected.empty? && expected.uniq == expected
            return false unless vectors.is_a?(Integer) && vectors >= expected.size
            return false unless control == { required_examples: expected.size }
            return false unless checks.is_a?(Array) && checks.size == expected.size

            checks.each_with_index.all? do |check, index|
              check.keys.sort == %i[check_id native_rspec_id opaque_example_id] &&
                check[:check_id] == expected[index] &&
                check[:native_rspec_id] == "./spec/generated_spec.rb[1:#{index + 1}]" &&
                checksum?(check[:opaque_example_id])
            end
          end

          def controller_protected_paths(sealed_data_path:)
            paths = [@root]
            begin
              paths << File.realpath(File.dirname(sealed_data_path))
            rescue IOError, SystemCallError => e
              handle_exception(e, level: :warn, operation: :controller_protected_paths)
            end
            paths.uniq
          end

          def read_sealed(path:, expected:)
            return unless path.is_a?(String) && !path.include?("\0") && checksum?(expected)

            canonical = File.realpath(path)
            return unless File.file?(canonical) && !File.symlink?(path)

            bytes = File.binread(canonical)
            json_load(bytes) if Digest::SHA256.hexdigest(bytes) == expected
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :transfer_verifier_read_sealed)
            nil
          end

          def validate_checks(data:, inputs:)
            return unless data.is_a?(Hash) && data.keys == [:checks] && data[:checks].is_a?(Array)
            return unless data[:checks].all? { |check| valid_check?(check: check) }
            return unless data[:checks].map { |check| check[:id] } == inputs.fetch(:required_checks)
            return unless data[:checks].sum { |check| Array(check[:vectors]).size } == inputs.fetch(:required_vectors)

            data[:checks]
          end

          def valid_check?(check:)
            check.is_a?(Hash) && check.keys.sort == %i[id vectors] && check[:id].is_a?(String) && check[:vectors].is_a?(Array) && !check[:vectors].empty? &&
              check[:vectors].all? { |vector| vector.is_a?(Hash) && vector.keys.sort == %i[expected input] && vector[:input].is_a?(Hash) }
          end

          def compare_checks(checks:, observations:)
            index = 0
            checks.map do |check|
              vectors = check.fetch(:vectors)
              group_observations = observations.slice(index, vectors.length)
              index += vectors.length
              passed = vectors.zip(group_observations).all? do |vector, observation|
                observation.is_a?(Hash) && observation[:unchanged] == true && observation[:output] == vector[:expected]
              end
              { id: check.fetch(:id), passed: passed }
            end
          end

          def verify_reference(reference:)
            unless reference.is_a?(Hash) && reference.keys.sort == %i[path sha256] && reference[:path].is_a?(String) && checksum?(reference[:sha256])
              raise ArgumentError, 'invalid transfer control reference'
            end

            path = File.expand_path(reference[:path], @root)
            unless path.start_with?("#{@root}/") && path == File.join(@root, reference[:path]) && File.realpath(path) == path
              raise ArgumentError, 'transfer control escaped root'
            end
            raise ArgumentError, 'transfer control digest mismatch' unless File.file?(path) && Digest::SHA256.file(path).hexdigest == reference[:sha256]
          end

          def read_json(path:)
            raise ArgumentError, 'transfer control escaped root' unless File.realpath(path) == path

            json_load(File.binread(path))
          end

          def checksum?(value)
            value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
          end

          def unassessed(case_id:, reason:)
            { case_id: case_id, status: 'unassessed', reason: reason }
          end
        end
      end
    end
  end
end
