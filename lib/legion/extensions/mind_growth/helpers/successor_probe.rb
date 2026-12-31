# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/settings/helper'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/canary'
require 'legion/extensions/mind_growth/helpers/successor_settings'
require 'legion/extensions/mind_growth/helpers/sibling_repair_invocation'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Exercises the already loaded Growth request builder without model
        # dispatch, mutation or admission. The artifact is observation only.
        class SuccessorProbe
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          extend Legion::Logging::Helper

          MECHANISM_DIGEST_KEYS = %i[sha256 input_sha256 output_sha256].freeze

          # Verify that every loaded source is covered by a mechanism entry
          # with matching identity, that the request chain produced the input,
          # and that source digests match when present (schema 2). The mechanism
          # keys come from the actual trace chain, not the FEATURES registry.
          def self.bound_mechanism?(loaded:, mechanism:, input_sha256:)
            return false unless valid_mechanism_input?(mechanism: mechanism, input_sha256: input_sha256)

            sources = loaded.fetch(:loaded_sources).transform_keys(&:to_s)
            return false unless sources.is_a?(Hash) && !sources.empty?
            return false unless schema2_sources_valid?(loaded: loaded, sources: sources)
            return false unless legacy_v1_output_valid?(loaded: loaded, mechanism: mechanism, input_sha256: input_sha256)

            sources.values.all? { |row| source_mechanism_covered?(row: row, mechanism: mechanism, pid: loaded[:pid]) }
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected, KeyError, TypeError => e
            handle_exception(e, level: :warn, operation: :verify_successor_source_identity)
            false
          end

          def self.valid_mechanism_input?(mechanism:, input_sha256:)
            mechanism.is_a?(Hash) && input_sha256.is_a?(String) && input_sha256.match?(/\A[0-9a-f]{64}\z/) &&
              mechanism.dig(:request_input, :output_sha256) == input_sha256
          end

          # Schema 2: explicit feature_set requires source_digests present and matching.
          def self.schema2_sources_valid?(loaded:, sources:)
            feature_set = loaded[:feature_set]
            return true unless feature_set

            digests = loaded[:source_digests]
            return false unless digests.is_a?(Hash)

            digests = digests.transform_keys(&:to_s)
            features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: feature_set)
            return false unless sources.size >= features.size && digests.size >= features.size

            features.each_value.all? { |feature| schema2_feature_valid?(feature: feature, sources: sources, digests: digests) }
          end

          def self.schema2_feature_valid?(feature:, sources:, digests:)
            return false unless digests[feature[:path]].is_a?(String)

            row = sources[feature[:path]]
            row.is_a?(Hash) && row.slice(:owner, :method) == feature.slice(:owner, :method) && row[:sha256] == digests[feature[:path]]
          end

          # Legacy v1 (no feature_set): enforce location_input output == input invariant.
          def self.legacy_v1_output_valid?(loaded:, mechanism:, input_sha256:)
            return true if loaded[:feature_set]

            mechanism.dig(:location_input, :output_sha256) == input_sha256
          end

          def self.source_mechanism_covered?(row:, mechanism:, pid:)
            return false unless row.is_a?(Hash) && row[:path].is_a?(String) && row[:path].start_with?('/')

            mechanism.each_value.any? do |entry|
              next unless entry.is_a?(Hash)

              entry[:owner] == row[:owner] && entry[:method].to_s == row[:method].to_s &&
                entry[:path] == row[:path] && entry[:sha256] == row[:sha256] &&
                MECHANISM_DIGEST_KEYS.all? { |key| entry[key].is_a?(String) && entry[key].match?(/\A[0-9a-f]{64}\z/) } &&
                (!entry.key?(:pid) || entry[:pid] == pid)
            end
          end

          private_class_method :valid_mechanism_input?, :schema2_sources_valid?, :schema2_feature_valid?,
                               :legacy_v1_output_valid?, :source_mechanism_covered?

          def initialize(root:, **)
            @root = File.realpath(root)
          end

          def call(loaded:, job:, parent:, **)
            return held(reason: :invalid_loaded_state) unless valid_loaded?(loaded: loaded)
            return held(reason: :invalid_probe_job) unless valid_job?(job: job)
            return held(reason: :invalid_probe_parent) unless parent.is_a?(Hash)

            result = nil
            Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.with_job(job: job) do
              result = Legion::Extensions::MindGrowth::Helpers::SiblingRepairInvocation.capture(scope: job[:canary]) do
                Legion::Extensions::MindGrowth::Helpers::Canary.new.probe_verification_input(
                  parent: parent.slice(:kind, :id), scope: job[:local_verification][:repair][:scope]
                )
              end
            end
            return held(reason: result[:reason]) unless result.is_a?(Hash) && result[:success] == true && result[:input].is_a?(String)

            input_sha256 = Digest::SHA256.hexdigest(result[:input])
            mechanism = result[:mechanism]
            return held(reason: :invalid_probe_mechanism) unless mechanism.is_a?(Hash)
            return held(reason: :unbound_probe_mechanism) unless self.class.bound_mechanism?(
              loaded: loaded, mechanism: mechanism, input_sha256: input_sha256
            )

            feature_set = loaded[:feature_set]
            artifact = { pid: ::Process.pid, reference: loaded_reference(loaded: loaded),
                         source_set_sha256: loaded[:source_set_sha256],
                         input_sha256: input_sha256, mechanism: mechanism,
                         observed: observed_behavior(loaded: loaded, input_sha256: input_sha256, mechanism: mechanism,
                                                     input_bytes: result[:input].bytesize) }
            artifact[:feature_set] = feature_set if feature_set
            bytes = json_dump(artifact)
            path = File.join(@root, "successor-invocation-#{Digest::SHA256.hexdigest(bytes)}.json")
            write_once(path: path, bytes: bytes)
            { success: true, invocation: File.realpath(path) }
          rescue IOError, SystemCallError, ArgumentError => e
            handle_exception(e, level: :warn, operation: :successor_probe)
            held(reason: :probe_error)
          end

          private

          def valid_loaded?(loaded:)
            return false unless loaded.is_a?(Hash) && loaded[:loaded] == true && loaded[:pid] == ::Process.pid
            return false unless loaded[:source_set_sha256].is_a?(String)

            loaded_reference(loaded: loaded).is_a?(Hash) && loaded[:loaded_sources].is_a?(Hash)
          end

          def loaded_reference(loaded:)
            reference = loaded[:reference]
            return reference if reference.is_a?(Hash)

            loaded.slice(:generation_id, :selection_id, :selected_manifest_sha256, :worker_id)
          end

          def valid_job?(job:)
            return false unless job.is_a?(Hash) && job[:canary].is_a?(Hash)

            policy = job[:local_verification]
            policy.is_a?(Hash) && policy[:enabled] == true && policy[:input_action] == 'dispatch' &&
              policy[:request].is_a?(Hash) && policy[:repair].is_a?(Hash) && policy[:repair][:scope].is_a?(Hash)
          end

          # Legacy v1 (feature_set nil): preserve the original artifact shape
          # so replaying old receipts produces the same content-addressed hash.
          # Schema 2 (explicit feature_set): versioned shape with role_outputs.
          def observed_behavior(loaded:, input_sha256:, mechanism:, input_bytes:)
            base = { success: true, input_sha256: input_sha256,
                     mechanism_sha256: Digest::SHA256.hexdigest(json_dump(mechanism)),
                     request_sha256: mechanism.dig(:request_input, :output_sha256) }
            if loaded[:feature_set]
              sources = (loaded[:loaded_sources] || {}).transform_keys(&:to_s)
              role_outputs = sources.to_h do |path, row|
                entry = mechanism.values.find { |e| e.is_a?(Hash) && e[:owner] == row[:owner] && e[:method].to_s == row[:method].to_s }
                [path, entry && entry[:output_sha256]]
              end
              base.merge(schema_version: 2, role_outputs: role_outputs)
            else
              base.merge(input_bytes:     input_bytes,
                         location_sha256: mechanism.dig(:location_input, :output_sha256),
                         feedback_sha256: mechanism.dig(:feedback_input, :output_sha256))
            end
          end

          def write_once(path:, bytes:)
            if File.exist?(path)
              raise IOError, 'successor invocation artifact changed' unless File.binread(path) == bytes

              return
            end
            File.open(path, 'wx', 0o600) do |file|
              file.write(bytes)
              file.flush
              file.fsync
            end
          end

          def held(reason:)
            { success: false, reason: reason }
          end
        end
      end
    end
  end
end
