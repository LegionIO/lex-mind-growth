# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/approved_source_set'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Selection authority comes from the native reader, never this comparison.
        class SelectedBaselineCustody
          include Legion::Logging::Helper

          FIELDS = %i[reference feature_set source_set_sha256 source_digests authorities].freeze

          def metadata(snapshot:)
            return unless snapshot.is_a?(Hash) && snapshot.keys.sort == Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::STATE_FIELDS

            features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: snapshot[:feature_set])
            paths = features.values.map { |item| item[:path] }.sort
            sources = canonical(snapshot[:sources])
            digests = canonical(snapshot[:source_digests])
            authorities = canonical(snapshot[:authorities])
            return unless [sources, digests, authorities].all? { |value| value.is_a?(Hash) && value.keys.sort == paths }
            return unless sources.values.all?(String) && sources.transform_values { |bytes| Digest::SHA256.hexdigest(bytes) } == digests
            return unless reference?(snapshot[:reference])

            identity = snapshot.slice(:feature_set, :source_digests, :authorities)
            return unless Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: identity) == snapshot[:source_set_sha256]

            snapshot.slice(*FIELDS).freeze
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected, ArgumentError, TypeError => e
            handle_exception(e, level: :warn, operation: :selected_baseline_metadata)
            nil
          end

          def sources_match?(sources:, snapshot:)
            !metadata(snapshot: snapshot).nil? && canonical(sources) == canonical(snapshot[:sources])
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :selected_baseline_sources_match)
            false
          end

          # The latest approved edit must be the context role. Feedback may
          # already carry an authenticated gain retained from an earlier trial.
          def successor_source?(loaded:, metadata:)
            return false unless successor_source_inputs?(loaded: loaded, metadata: metadata)

            features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: metadata[:feature_set])
            return false unless successor_authorities_match?(loaded: loaded, metadata: metadata, features: features)

            successor_loaded_sources_match?(loaded: loaded, metadata: metadata, features: features)
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected, KeyError, TypeError => e
            handle_exception(e, level: :warn, operation: :selected_successor_source)
            false
          end

          def binding?(binding:, snapshot:)
            return false unless binding.is_a?(Hash) && binding[:request].is_a?(Hash)
            return !binding.key?(:selected_baseline) unless binding[:request].key?(:selected_baseline)

            expected = metadata(snapshot: snapshot)
            return false unless expected && canonical(binding[:selected_baseline]) == canonical(expected)
            return false unless canonical(binding[:request][:selected_baseline]) == canonical(expected[:reference])

            path = binding[:request][:path]
            return false unless canonical(expected[:source_digests]).key?(path)

            canonical(binding[:source_digests]) == canonical(expected[:source_digests]).slice(path) &&
              canonical(binding.dig(:source_snapshot, :source_digests)) == canonical(expected[:source_digests])
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :selected_baseline_binding)
            false
          end

          def parent?(binding:, parent:)
            return false unless binding.is_a?(Hash) && parent.is_a?(Hash) && parent[:request].is_a?(Hash)
            return !binding.key?(:selected_baseline) && !parent.key?(:selected_baseline) unless parent[:request].key?(:selected_baseline)

            expected = parent[:selected_baseline]
            expected.is_a?(Hash) && expected.keys.sort == FIELDS.sort &&
              canonical(expected[:reference]) == canonical(parent[:request][:selected_baseline]) &&
              canonical(binding[:request]) == canonical(parent[:request]) &&
              canonical(binding[:selected_baseline]) == canonical(expected)
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :selected_baseline_parent)
            false
          end

          def valid?(record:, kind:, snapshot:)
            return false unless record.is_a?(Hash) && binding?(binding: record[:binding], snapshot: snapshot)
            return true unless record[:binding][:request].key?(:selected_baseline)
            return false unless %w[evaluation verification].include?(kind)

            path = record[:binding][:request][:path]
            if kind == 'evaluation'
              canonical(record[:input_sources]) == canonical(snapshot[:sources]).slice(path) &&
                arm?(execution: record[:evaluation], sources: record[:input_sources], binding: record[:binding], snapshot: snapshot)
            else
              canonical(record[:before_sources]) == canonical(snapshot[:sources]).slice(path) &&
                arm?(execution: record[:baseline], sources: record[:before_sources], binding: record[:binding], snapshot: snapshot) &&
                arm?(execution: record[:candidate], sources: record[:candidate_sources], binding: record[:binding], snapshot: snapshot)
            end
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected, ArgumentError, TypeError => e
            handle_exception(e, level: :warn, operation: :selected_baseline_valid)
            false
          end

          private

          def successor_source_inputs?(loaded:, metadata:)
            loaded.is_a?(Hash) && metadata.is_a?(Hash) &&
              loaded[:status].to_s == 'loaded' && loaded[:generation_id] == metadata.dig(:reference, :generation_id)
          end

          def successor_authorities_match?(loaded:, metadata:, features:)
            authorities = metadata[:authorities]
            return false unless authorities.is_a?(Hash)

            context = authorities.fetch(features.fetch('context')[:path])
            feedback = authorities.fetch(features.fetch('feedback')[:path])
            context[:kind] == 'verified' && context[:verification_id] == loaded[:verification_id] &&
              (feedback == { kind: 'baseline' } || feedback[:kind] == 'verified')
          end

          def successor_loaded_sources_match?(loaded:, metadata:, features:)
            observed = loaded[:loaded_sources]
            digests = metadata[:source_digests]
            return false unless observed.is_a?(Hash) && digests.is_a?(Hash) && observed.keys.sort == digests.keys.sort

            features.each_value.all? do |feature|
              successor_loaded_source_match?(observed: observed, digests: digests, feature: feature)
            end
          end

          def successor_loaded_source_match?(observed:, digests:, feature:)
            row = observed[feature[:path]]
            row.is_a?(Hash) && row.slice(:owner, :method) == feature.slice(:owner, :method) &&
              row[:sha256] == digests[feature[:path]] && row[:path].is_a?(String) && row[:path].start_with?('/')
          end

          def arm?(execution:, sources:, binding:, snapshot:)
            return false unless execution.is_a?(Hash)

            path = binding[:request][:path]
            values = canonical(sources)
            return false unless values.is_a?(Hash) && values.keys == [path] && values[path].is_a?(String)

            evidence = execution&.dig(:stages, :specs, :evidence)
            return false unless evidence.is_a?(Hash) && evidence[:code_sha256] == Digest::SHA256.hexdigest(values[path])

            expected = canonical(snapshot[:source_digests]).merge(path => evidence[:code_sha256])
            canonical(evidence.dig(:source_snapshot, :source_digests)) == expected
          end

          def reference?(value)
            row = canonical(value)
            row.is_a?(Hash) && row.keys.sort == %w[generation_id manifest_sha256 selection_id worker_id] &&
              row['worker_id'].is_a?(String) && row['worker_id'].match?(/\A[a-zA-Z0-9][\w.-]{0,127}\z/) &&
              %w[generation_id selection_id manifest_sha256].all? { |key| row[key].is_a?(String) && row[key].match?(/\A[a-f0-9]{64}\z/) }
          end

          def canonical(value) = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical(value)
        end
      end
    end
  end
end
