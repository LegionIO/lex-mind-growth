# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/selected_baseline_custody'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Dependencies are verified locally but never returned as proposer input.
        class CanonicalSnapshotCustody
          include Legion::JSON::Helper

          def valid?(record:, kind:, sources:, setup:, verification_dependencies:, snapshot_helper_sha256:, **identity)
            return false unless record.is_a?(Hash) && record[:binding].is_a?(Hash) && supported?(record: record, kind: kind)

            binding = record[:binding]
            request = binding[:request]
            return false unless canonical_request?(request: request, sources: sources)
            return false unless helper?(verifier: binding[:verifier], expected: snapshot_helper_sha256)
            return false unless delivery_matches?(record: record, kind: kind)

            dependencies = enrolled_dependencies(binding: binding, bytes: verification_dependencies, snapshot: identity[:selected_snapshot])
            return false unless dependencies && setup.is_a?(String)

            target = sources.fetch(request[:path])
            origin = kind == 'evaluation' ? target : identity[:deployment_source]
            return false unless origin.is_a?(String) && origin?(binding: binding, path: request[:path], target: origin)

            original = dependencies.merge(request[:path] => sha(origin))
            return false unless enrolled?(snapshot: binding[:source_snapshot], path: request[:path], target: origin, digests: original, setup: setup)
            return child_snapshots?(record: record, sources: sources, dependencies: dependencies, setup: setup) if kind == 'verification'

            expected = dependencies.merge(request[:path] => sha(target))
            native?(snapshot: record.dig(:evaluation, :stages, :specs, :evidence, :source_snapshot), path: request[:path], digests: expected, setup: setup)
          end

          private

          def delivery_matches?(record:, kind:)
            expected = record.dig(:binding, :policy, :candidate_delivery)
            return true unless expected
            return false unless expected == 'inert_snapshot'

            arms = kind == 'evaluation' ? [:evaluation] : %i[baseline candidate]
            arms.all? { |arm| record.dig(arm, :stages, :specs, :evidence, :candidate_delivery) == expected }
          end

          def supported?(record:, kind:)
            return true if kind == 'evaluation'
            return false unless kind == 'verification' && %w[model_generated_repair behavioral_revision].include?(record[:classification])

            admission = record.dig(:binding, :admission)
            return false unless admission in { generation_id: String, artifact_sha256: String, parent: { kind: String, id: String, **nil }, **nil }

            %w[evaluation verification].include?(admission[:parent][:kind]) &&
              [admission[:generation_id], admission[:artifact_sha256], admission[:parent][:id]].all? { |value| checksum?(value) }
          end

          def child_snapshots?(record:, sources:, dependencies:, setup:)
            path = record[:binding][:request][:path]
            before = string_keys(record[:before_sources])
            return false unless before.is_a?(Hash) && before.keys == [path] && before[path].is_a?(String)
            return false unless string_keys(record[:binding][:before_digests]) == { path => sha(before[path]) }
            return false unless string_keys(record[:binding][:candidate_digests]) == { path => sha(sources[path]) }

            original = record.dig(:baseline, :stages, :specs, :evidence)
            candidate = record.dig(:candidate, :stages, :specs, :evidence)
            return false unless arm?(evidence: original, path: path, source: before[path], dependencies: dependencies, setup: setup)
            return false unless arm?(evidence: candidate, path: path, source: sources[path], dependencies: dependencies, setup: setup)

            original[:pid] != candidate[:pid] && original[:source_snapshot][:loader_sha256] == candidate[:source_snapshot][:loader_sha256]
          end

          def arm?(evidence:, path:, source:, dependencies:, setup:)
            return false unless evidence.is_a?(Hash) && evidence[:pid].is_a?(Integer) && evidence[:pid].positive? && evidence[:code_sha256] == sha(source)

            native?(snapshot: evidence[:source_snapshot], path: path, digests: dependencies.merge(path => sha(source)), setup: setup)
          end

          def canonical_request?(request:, sources:)
            request.is_a?(Hash) && request[:mode] == 'baseline' && request[:source_layout] == 'canonical' && canonical?(request[:path]) &&
              sources.is_a?(Hash) && sources.keys == [request[:path]] && sources.values.all?(String) &&
              dependency_request?(request: request)
          end

          def dependency_request?(request:)
            fields = %i[verification_dependencies_path verification_dependencies_sha256]
            return true if request.key?(:selected_baseline) && fields.none? { |key| request.key?(key) }

            fields.all? { |key| request.key?(key) } && request[:verification_dependencies_path].is_a?(String) &&
              request[:verification_dependencies_path].start_with?('/') && checksum?(request[:verification_dependencies_sha256])
          end

          def enrolled_dependencies(binding:, bytes:, snapshot:)
            request = binding[:request]
            if request.key?(:selected_baseline)
              return unless Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.binding?(binding: binding, snapshot: snapshot)

              expected = string_keys(snapshot[:source_digests]).except(request[:path])
              return expected if !request.key?(:verification_dependencies_path) && bytes.nil?
              return unless pinned?(bytes: bytes, expected: request[:verification_dependencies_sha256])

              actual = dependency_digests(document: json_load(bytes), target: request[:path])
              return actual if actual == expected

              return
            end
            return unless pinned?(bytes: bytes, expected: request[:verification_dependencies_sha256])

            dependency_digests(document: json_load(bytes), target: request[:path])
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
