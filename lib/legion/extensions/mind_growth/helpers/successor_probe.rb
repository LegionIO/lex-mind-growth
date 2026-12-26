# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/settings/helper'
require 'legion/extensions/mind_growth/helpers/canary'
require 'legion/extensions/mind_growth/helpers/successor_settings'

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

          def initialize(root:, **)
            @root = File.realpath(root)
          end

          def call(loaded:, job:, parent:, **)
            return held(reason: :invalid_loaded_state) unless valid_loaded?(loaded: loaded)
            return held(reason: :invalid_probe_job) unless valid_job?(job: job)
            return held(reason: :invalid_probe_parent) unless parent.is_a?(Hash)

            result = nil
            Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.with_job(job: job) do
              result = Legion::Extensions::MindGrowth::Helpers::Canary.new.probe_verification_input(
                parent: parent.slice(:kind, :id), scope: job[:local_verification][:repair][:scope]
              )
            end
            return held(reason: result[:reason]) unless result.is_a?(Hash) && result[:success] == true && result[:input].is_a?(String)

            input_sha256 = Digest::SHA256.hexdigest(result[:input])
            mechanism = result[:mechanism]
            return held(reason: :invalid_probe_mechanism) unless mechanism.is_a?(Hash)
            return held(reason: :unbound_probe_mechanism) unless bound_mechanism?(loaded: loaded, mechanism: mechanism)

            artifact = { pid: ::Process.pid, reference: loaded_reference(loaded: loaded),
                         source_set_sha256: loaded[:source_set_sha256], input_sha256: input_sha256, mechanism: mechanism,
                         observed: observed_behavior(result: result, input_sha256: input_sha256, mechanism: mechanism) }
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

          def bound_mechanism?(loaded:, mechanism:)
            expected = {
              location_input: 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb',
              feedback_input: 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb'
            }
            expected.all? do |method, relative|
              actual = mechanism[method]
              loaded_row = loaded[:loaded_sources][relative] || loaded[:loaded_sources][relative.to_sym]
              actual.is_a?(Hash) && loaded_row.is_a?(Hash) &&
                actual[:owner] == loaded_row[:owner] && actual[:method] == method.to_s &&
                actual[:path] == loaded_row[:path] && actual[:sha256] == loaded_row[:sha256]
            end
          end

          def observed_behavior(result:, input_sha256:, mechanism:)
            { success: result[:success] == true, input_bytes: result[:input].bytesize, input_sha256: input_sha256,
              mechanism_sha256: Digest::SHA256.hexdigest(json_dump(mechanism)),
              request_sha256: mechanism.dig(:request_input, :output_sha256),
              location_sha256: mechanism.dig(:location_input, :output_sha256),
              feedback_sha256: mechanism.dig(:feedback_input, :output_sha256) }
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
