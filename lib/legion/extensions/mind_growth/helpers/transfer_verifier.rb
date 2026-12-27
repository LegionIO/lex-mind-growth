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
          CASES = %w[c07 c19 c31].freeze

          def self.for_case(case_id:)
            new.case_inputs(case_id: case_id)
          end

          def initialize(root: ROOT, executor: nil, **)
            @root = File.realpath(root)
            @executor = executor || Legion::Extensions::Exec::Helpers::PublicCall.new
          rescue IOError, SystemCallError => e
            raise ArgumentError, "transfer controls unavailable: #{e.message}"
          end

          def case_inputs(case_id:)
            manifest = read_json(path: File.join(@root, 'case_manifest.json'))
            row = manifest.fetch(:cases).find { |entry| entry[:case_id] == case_id }
            raise ArgumentError, 'unknown transfer case' unless row

            refs = row.fetch(:files)
            refs.each { |name, reference| verify_reference(reference: reference) unless name == :sealed_data_file }
            validate_case_documents!(row: row, refs: refs)
            refs.merge(case_id: case_id, module_name: row.fetch(:module), required_checks: row.fetch(:required_checks),
                       regression_checks: row.fetch(:regression_checks), required_vectors: row.fetch(:required_vectors)).freeze
          rescue KeyError, TypeError, Legion::JSON::ParseError => e
            raise ArgumentError, "invalid transfer case: #{e.message}"
          end

          def verify(case_id:, source:, source_sha256:, sealed_data_path:, sealed_data_sha256:, **)
            inputs = case_inputs(case_id: case_id)
            return unassessed(case_id: case_id, reason: :invalid_source) unless source.is_a?(String) && checksum?(source_sha256)
            return unassessed(case_id: case_id, reason: :source_digest_mismatch) unless Digest::SHA256.hexdigest(source) == source_sha256

            sealed = read_sealed(path: sealed_data_path, expected: sealed_data_sha256)
            return unassessed(case_id: case_id, reason: :sealed_data_unavailable) unless sealed

            checks = validate_checks(data: sealed, inputs: inputs)
            return unassessed(case_id: case_id, reason: :invalid_sealed_data) unless checks

            vectors = checks.flat_map { |check| check.fetch(:vectors) }
            denied = controller_protected_paths(sealed_data_path: sealed_data_path)
            result = @executor.call(source: source, module_name: inputs.fetch(:module_name),
                                    payloads: vectors.map { |vector| vector.fetch(:input) },
                                    protected_paths: denied)
            return unassessed(case_id: case_id, reason: result[:reason] || :isolated_execution_failed) unless result[:success] == true

            observations = result[:observations]
            return unassessed(case_id: case_id, reason: :invalid_observations) unless observations.is_a?(Array) && observations.size == vectors.size

            rows = compare_checks(checks: checks, observations: observations)
            { case_id: case_id, status: 'assessed', checks: rows, executed_vectors: observations.size,
              required_vectors: vectors.size, passed: rows.all? { |row| row.fetch(:passed) },
              execution: result[:execution] }
          rescue IOError, SystemCallError, Legion::JSON::ParseError => e
            { case_id: case_id, status: 'unassessed', reason: :transfer_verification_unavailable, error: e.class.name }
          end

          private

          def validate_case_documents!(row:, refs:)
            checks = read_json(path: File.expand_path(refs.fetch(:mapping_file).fetch(:path), @root)).fetch(:required_checks)
            control = read_json(path: File.expand_path(refs.fetch(:control_file).fetch(:path), @root))
            expected = row.fetch(:required_checks)
            return if control == { required_examples: expected.size } && checks.is_a?(Array) && checks.size == expected.size &&
                      checks.each_with_index.all? do |check, index|
                        check.keys.sort == %i[check_id native_rspec_id opaque_example_id] && check[:check_id] == expected[index] &&
                        check[:native_rspec_id] == "./spec/generated_spec.rb[1:#{index + 1}]" && checksum?(check[:opaque_example_id])
                      end

            raise ArgumentError, 'invalid transfer check mapping'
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
            return unless File.file?(canonical) && !File.symlink?(canonical)
            return unless Digest::SHA256.file(canonical).hexdigest == expected

            read_json(path: canonical)
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :transfer_verifier_read_sealed)
            nil
          end

          def validate_checks(data:, inputs:)
            return unless data.is_a?(Hash) && data.keys == [:checks] && data[:checks].is_a?(Array)
            return unless data[:checks].map { |check| check[:id] } == inputs.fetch(:required_checks)
            return unless data[:checks].sum { |check| Array(check[:vectors]).size } == inputs.fetch(:required_vectors)
            return unless data[:checks].all? { |check| valid_check?(check: check) }

            data[:checks]
          end

          def valid_check?(check:)
            check.is_a?(Hash) && check.keys == %i[id vectors] && check[:id].is_a?(String) && check[:vectors].is_a?(Array) &&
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
            unless reference.is_a?(Hash) && reference.keys == %i[path sha256] && reference[:path].is_a?(String) && checksum?(reference[:sha256])
              raise ArgumentError, 'invalid transfer control reference'
            end

            path = File.expand_path(reference[:path], @root)
            raise ArgumentError, 'transfer control escaped root' unless path.start_with?("#{@root}/")
            raise ArgumentError, 'transfer control digest mismatch' unless File.file?(path) && Digest::SHA256.file(path).hexdigest == reference[:sha256]
          end

          def read_json(path:)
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
