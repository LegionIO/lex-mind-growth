# frozen_string_literal: true

require 'digest/sha2'
require 'legion/logging'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Observes already-bound code. This never loads code, changes selection,
        # invokes a repair method, or grants permission from telemetry.
        class GrowthSourceStatus
          include Legion::Logging::Helper

          FEATURES = {
            'lib/legion/extensions/mind_growth/helpers/canary_practice.rb'   =>
                                                                                { method: :location_input,
                                                                                  owner:  'Legion::Extensions::MindGrowth::Helpers::CanaryPractice' },
            'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb' =>
                                                                                { method: :feedback_input, owner: 'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback' }
          }.freeze
          RECEIPT_FIELDS = %i[
            loaded status pid worker_id worker_store_path generation_id parent_generation_id producer_generation_id
            selection_id verification_id candidate_id scope_sha256 feature_set source_set_sha256 source_digests reference
            selected_manifest_path selected_manifest_sha256 rollback_target rolled_back_from loaded_path loaded_sha256
            descriptor_ready execution_source_set_digest
          ].freeze

          def capture(feature_set: nil, **)
            features = resolved_features(feature_set: feature_set)
            return { pid: ::Process.pid, status: :held, reason: :unknown_feature_set, methods: {}, adoption: nil } unless features

            adoption = already_loaded(:LocalAdoption)
            receipt = adoption.loaded if adoption
            canary = already_loaded(:Canary)
            methods = bound_methods(canary: canary, features: features)
            adopted = receipt.is_a?(Hash) && (receipt[:loaded] == true || receipt[:descriptor_ready] == true)
            { pid: ::Process.pid, status: binding_status(methods: methods, receipt: receipt, features: features), methods: methods,
              adoption: adopted ? metadata_copy(receipt.slice(*RECEIPT_FIELDS)) : nil }
          end

          private

          def already_loaded(name)
            namespace = Legion::Extensions::MindGrowth::Helpers
            return unless namespace.const_defined?(name, false) && !namespace.autoload?(name, false)

            namespace.const_get(name, false)
          end

          def bound_methods(canary:, features:)
            return {} unless canary.is_a?(Class)

            features.each_with_object({}) do |(feature, expected), result|
              name = expected[:method]
              owner = bound_owner(name: expected[:owner])
              next unless owner && (owner.method_defined?(name, false) || owner.private_method_defined?(name, false))

              result[feature] = method_identity(implementation: owner.instance_method(name))
            end
          end

          def bound_owner(name:)
            name.split('::').reduce(Object) do |namespace, part|
              break nil unless namespace.is_a?(Module) && namespace.const_defined?(part, false) && !namespace.autoload?(part, false)

              namespace.const_get(part, false)
            end
          end

          def method_identity(implementation:)
            path, line = implementation.source_location
            identity = { method: implementation.name.to_s, owner: implementation.owner.to_s, path: path, line: line, sha256: nil }
            return identity unless path

            path = File.realpath(path)
            identity.merge(path: path, sha256: Digest::SHA256.file(path).hexdigest)
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :capture_growth_source)
            identity.merge(error: e.class.name)
          end

          def binding_status(methods:, receipt:, features:)
            managed = managed_binding_status(receipt: receipt)
            return managed if managed
            return :unbound unless methods.size == features.size && methods.values.all? { |entry| entry[:sha256].is_a?(String) }
            return :bound if receipt.is_a?(Hash) && receipt[:loaded] == true
            return :baseline if receipt.is_a?(Hash) && receipt[:loaded] == false && receipt[:status].to_s == 'baseline'

            baseline = features.all? do |feature, expected|
              actual = methods.fetch(feature)
              actual[:owner] == expected[:owner] && actual[:path] == File.expand_path(File.basename(feature), __dir__)
            end
            baseline ? :baseline : :bound
          end

          def managed_binding_status(receipt:, **)
            return unless receipt.is_a?(Hash)
            return :descriptor_ready if receipt[:descriptor_ready] == true
            return :held if receipt[:status] == :held

            nil
          end

          def resolved_features(feature_set:)
            return FEATURES unless feature_set.is_a?(String)

            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: feature_set).to_h do |_, entry|
              [entry[:path], { method: entry[:method].to_sym, owner: entry[:owner] }]
            end
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :resolve_growth_features)
            nil
          end

          def metadata_copy(value)
            case value
            when Hash then value.transform_values { |entry| metadata_copy(entry) }
            when Array then value.map { |entry| metadata_copy(entry) }
            when String then value.dup
            else value
            end
          end
        end
      end
    end
  end
end
