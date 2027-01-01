# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/native_baseline_snapshot'
require 'legion/extensions/mind_growth/helpers/spec_execution_custody'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Builds each arm from its own authenticated raw target, sharing only
        # the separately pinned verification dependencies and setup.
        class CanonicalEvalHandoff
          include Legion::JSON::Helper

          def build(request:, sources:, expected_sha256:, readonly_sources:, setup:, **)
            return unless request.is_a?(Hash) && request[:source_layout] == 'canonical' && sources.is_a?(Hash) && sources.keys == [request[:path]]

            source = sources.fetch(request[:path])
            snapshot = Legion::Extensions::MindGrowth::Helpers::NativeBaselineSnapshot.new.build(
              request: request, target: request[:path], target_bytes: source, target_sha256: expected_sha256,
              readonly_sources: readonly_sources, setup: setup
            )
            return unless snapshot

            { code: source, source_snapshot: snapshot.slice(:target_path, :readonly_sources, :setup) }
          end

          def matches_before?(actual:, expected:, **)
            observed = actual.dig(:stages, :specs) if actual.is_a?(Hash)
            prior = expected.dig(:stages, :specs) if expected.is_a?(Hash)
            return false unless observed.is_a?(Hash) && prior.is_a?(Hash) && prior[:evidence].is_a?(Hash)
            return false unless actual[:passed] == false && expected[:passed] == false
            return false unless prior[:passed] == false && prior[:exit_code] == 1

            evidence = prior[:evidence]
            return false unless Legion::Extensions::MindGrowth::Helpers::SpecExecutionCustody.new.valid?(
              stage: observed, code_sha256: evidence[:code_sha256], spec_sha256: evidence[:spec_sha256]
            )
            return false unless observed[:passed] == false && observed[:exit_code] == 1 && observed[:output] == prior[:output]

            same_measurement?(observed: observed[:evidence], expected: evidence)
          end

          private

          def same_measurement?(observed:, expected:)
            return false unless observed[:counts] == expected[:counts] && normalized_rows(observed[:examples]) == normalized_rows(expected[:examples])
            return false unless observed[:source_snapshot].is_a?(Hash) && expected[:source_snapshot].is_a?(Hash)

            json_load(json_dump(observed[:source_snapshot])) == json_load(json_dump(expected[:source_snapshot]))
          end

          def normalized_rows(rows)
            return unless rows.is_a?(Array) && rows.all? { |row| row.is_a?(Hash) && row[:id].is_a?(String) }

            rows.sort_by { |row| row[:id] }
          end
        end
      end
    end
  end
end
