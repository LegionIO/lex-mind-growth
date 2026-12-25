# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Dependencies are verified locally but never returned as proposer input.
        class CanonicalSnapshotCustody
          include Legion::JSON::Helper

          def valid?(record:, kind:, sources:, setup:, verification_dependencies:, snapshot_helper_sha256:, **)
            return false unless kind == 'evaluation' && record.is_a?(Hash) && record[:binding].is_a?(Hash)

            binding = record[:binding]
            request = binding[:request]
            return false unless canonical_request?(request: request, sources: sources)
            return false unless pinned?(bytes: verification_dependencies, expected: request[:verification_dependencies_sha256])
            return false unless helper?(verifier: binding[:verifier], expected: snapshot_helper_sha256)

            dependencies = dependency_digests(document: json_load(verification_dependencies), target: request[:path])
            return false unless dependencies && setup.is_a?(String)

            target = sources.fetch(request[:path])
            expected = dependencies.merge(request[:path] => sha(target))
            return false unless origin?(binding: binding, path: request[:path], target: target)
            return false unless enrolled?(snapshot: binding[:source_snapshot], path: request[:path], target: target, digests: expected, setup: setup)

            native?(snapshot: record.dig(:evaluation, :stages, :specs, :evidence, :source_snapshot), path: request[:path], digests: expected, setup: setup)
          end

          private

          def canonical_request?(request:, sources:)
            request.is_a?(Hash) && request[:mode] == 'baseline' && request[:source_layout] == 'canonical' && canonical?(request[:path]) &&
              sources.is_a?(Hash) && sources.keys == [request[:path]] && sources.values.all?(String) &&
              request[:verification_dependencies_path].is_a?(String) && request[:verification_dependencies_path].start_with?('/')
          end

          def helper?(verifier:, expected:)
            return false unless verifier.is_a?(Hash) && verifier[:source_snapshot].is_a?(Hash) && checksum?(expected)

            helper = verifier[:source_snapshot]
            helper.keys.sort == %i[path sha256] && helper[:sha256] == expected && helper[:path].is_a?(String) &&
              helper[:path].start_with?('/') && helper[:path].end_with?('.rb')
          end

          def dependency_digests(document:, target:)
            return unless document.is_a?(Hash) && document.keys.sort == %i[readonly_sources schema_version] && document[:schema_version] == 1

            rows = document[:readonly_sources]
            return unless rows.is_a?(Array) && rows.all? { |row| dependency?(row: row, target: target) }
            return unless rows.map { |row| row[:path] }.uniq.size == rows.size

            rows.to_h { |row| [row[:path], row[:sha256]] }
          end

          def dependency?(row:, target:)
            row.is_a?(Hash) && row.keys.sort == %i[path sha256 source] && canonical?(row[:path]) && row[:path] != target &&
              pinned?(bytes: row[:source], expected: row[:sha256])
          end

          def origin?(binding:, path:, target:)
            digests = string_keys(binding[:source_digests])
            digests == { path => sha(target) }
          end

          def enrolled?(snapshot:, path:, target:, digests:, setup:)
            return false unless snapshot.is_a?(Hash) && snapshot.keys.sort == %i[raw_target_bytes raw_target_sha256 setup_sha256 source_digests target_path]

            snapshot[:target_path] == path && snapshot[:raw_target_sha256] == sha(target) && snapshot[:raw_target_bytes] == target.bytesize &&
              snapshot[:setup_sha256] == sha(setup) && string_keys(snapshot[:source_digests]) == digests
          end

          def native?(snapshot:, path:, digests:, setup:)
            return false unless snapshot.is_a?(Hash) && snapshot.keys.sort == %i[loader_sha256 setup_sha256 source_digests target_path]

            snapshot[:target_path] == path && snapshot[:setup_sha256] == sha(setup) && string_keys(snapshot[:source_digests]) == digests &&
              checksum?(snapshot[:loader_sha256])
          end

          def string_keys(value)
            return unless value.is_a?(Hash) && value.keys.all? { |key| key.is_a?(String) || key.is_a?(Symbol) }
            return unless value.keys.map(&:to_s).uniq.size == value.size

            value.transform_keys(&:to_s)
          end

          def canonical?(value) = value.is_a?(String) && value.match?(%r{\Alib/(?:[a-z0-9_-]+/)*[a-z0-9_-]+\.rb\z})
          def sha(value) = Digest::SHA256.hexdigest(value)
          def checksum?(value) = value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)
          def pinned?(bytes:, expected:) = bytes.is_a?(String) && checksum?(expected) && sha(bytes) == expected
        end
      end
    end
  end
end
