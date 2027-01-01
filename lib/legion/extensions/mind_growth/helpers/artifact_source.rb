# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Preparation data only. Historical readers retain their original
        # paths and bytes; a new source contract names its actual artifact.
        module ArtifactSource
          module_function

          def path(source_contract:, **)
            return unless source_contract.is_a?(Hash) && source_contract[:schema_version] == 1

            artifact = source_contract[:artifact]
            return unless artifact.is_a?(Hash) && artifact[:sha256].is_a?(String) && artifact[:sha256].match?(/\A[0-9a-f]{64}\z/)

            expected = if source_contract[:layout] == 'generated'
                         'generated.rb'
                       elsif source_contract[:layout] == 'snapshot'
                         target = source_contract[:target_path]
                         return unless target.is_a?(String) && target.match?(%r{\A(?:[a-zA-Z0-9_-]+/)*[a-zA-Z0-9_-][a-zA-Z0-9_.-]*\z})

                         "snapshot/#{target}"
                       end
            expected if expected && artifact[:path] == expected
          end

          def resolve(source_contract:, artifacts:, **)
            selected = path(source_contract: source_contract)
            return unavailable unless selected && artifacts.is_a?(Hash)

            source = artifacts[selected]
            return unavailable unless source.is_a?(String) && Digest::SHA256.hexdigest(source) == source_contract[:artifact][:sha256]

            { success: true, path: selected, source: source, sha256: source_contract[:artifact][:sha256] }
          end

          def records(source_contract:, source:, input:, obligation:, expected_data:, references:, **)
            selected = resolve(source_contract: source_contract, artifacts: { path(source_contract: source_contract) => source })
            return selected unless selected[:success]

            values = { source: source, input: input, obligation: obligation, expected_data: expected_data }
            return unavailable unless references.is_a?(Hash) && values.all? do |key, bytes|
              reference = references[key]
              bytes.is_a?(String) && bytes.bytesize <= 65_536 && reference.is_a?(Hash) && reference[:reference].is_a?(String) &&
              reference[:sha256] == Digest::SHA256.hexdigest(bytes)
            end

            records = values.to_h do |key, bytes|
              record = { schema_version: 1, record_kind: "evaluation_#{key}", source_contract: source_contract,
                         original_reference: references[key], bytes: bytes.dup }
              record[:record_sha256] = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: record)
              [key, record]
            end
            { success: true, records: records }
          end

          def verifier(spec:, source_contract:, **)
            selected = path(source_contract: source_contract)
            return unavailable unless selected && spec.is_a?(String)

            before_b = "File.binread(ENV.fetch('GROWTH_CANDIDATE_B') { ENV.fetch('GROWTH_CANDIDATE_A') })"
            before_a = "File.binread(ENV.fetch('GROWTH_CANDIDATE_A'))"
            return unavailable unless spec.include?(before_a) || spec.include?(before_b)

            reader = "File.binread(#{selected.dump})"
            { success: true, spec: spec.gsub(before_b, reader).gsub(before_a, reader), source_contract: source_contract }
          end

          def unavailable(**)
            { success: false, reason: :source_contract_unavailable }
          end
          private_class_method :unavailable
        end
      end
    end
  end
end
