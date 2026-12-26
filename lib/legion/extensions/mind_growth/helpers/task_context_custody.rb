# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Read permission for one original method never expands the edit grant.
        class TaskContextCustody
          include Legion::JSON::Helper

          FIELDS = %i[path source_sha256 selector span excerpt_sha256].freeze

          def valid?(binding:, parent:, projection: nil, require_mechanism: true, **)
            return false unless binding.is_a?(Hash) && parent.is_a?(Hash) && parent[:request].is_a?(Hash)

            request = parent[:request]
            return absent?(binding: binding, projection: projection, required: require_mechanism) unless request.key?(:task_context)

            grant = request[:task_context]
            metadata = binding[:task_context]
            return false unless reference?(binding: binding, parent: parent, grant: grant, metadata: metadata)
            return false unless projection?(projection: projection, grant: grant, metadata: metadata)

            !require_mechanism || binding.dig(:input_mechanism, :task_context) == metadata
          end

          private

          def absent?(binding:, projection:, required:)
            projection.nil? && !binding.key?(:task_context) &&
              (!required || !binding[:input_mechanism].is_a?(Hash) || !binding[:input_mechanism].key?(:task_context))
          end

          def reference?(binding:, parent:, grant:, metadata:)
            return false unless grant.is_a?(Hash) && grant.keys.sort == FIELDS.sort && metadata.is_a?(Hash)
            return false unless metadata.keys.sort == (FIELDS + [:projection_sha256]).sort
            return false unless parent[:kind] == 'evaluation' && parent[:classification] == 'independent_baseline'
            return false unless parent.dig(:request, :mode) == 'baseline' && parent.dig(:request, :source_layout) == 'canonical'

            grant[:path] == parent[:request][:path] && binding.dig(:request, :task_context) == grant && metadata.except(:projection_sha256) == grant
          end

          def projection?(projection:, grant:, metadata:)
            return false unless projection.is_a?(Hash) && projection.keys.sort == (FIELDS + [:excerpt]).sort
            return false unless projection.except(:excerpt) == grant && projection[:excerpt].is_a?(String)
            return false unless Digest::SHA256.hexdigest(projection[:excerpt]) == grant[:excerpt_sha256]

            checksum?(metadata[:projection_sha256]) && metadata[:projection_sha256] == Digest::SHA256.hexdigest(json_dump(projection))
          end

          def checksum?(value) = value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)
        end
      end
    end
  end
end
