# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # A digest joins informational facts to the fresh parent. It grants no
        # authority from the rejected record and performs no archive reads.
        class RejectedHistoryCustody
          include Legion::JSON::Helper

          def valid?(binding:, parent:, projection: nil, require_mechanism: true, **)
            return false unless containers?(binding: binding, parent: parent)

            request = parent[:request]
            unless request.key?(:rejected_history)
              return projection.nil? && !binding.key?(:rejected_history) &&
                     (!require_mechanism || !binding[:input_mechanism].is_a?(Hash) || !binding[:input_mechanism].key?(:rejected_history))
            end
            return false unless request[:mode] == 'baseline' && request[:source_layout] == 'canonical'
            return false unless parent[:kind] == 'evaluation' && parent[:classification] == 'independent_baseline'

            reference = request[:rejected_history]
            metadata = binding[:rejected_history]
            return false unless facts?(binding: binding, metadata: metadata, reference: reference, projection: projection)

            !require_mechanism || binding.dig(:input_mechanism, :rejected_history) == metadata
          end

          private

          def containers?(binding:, parent:)
            binding.is_a?(Hash) && parent.is_a?(Hash) && parent[:request].is_a?(Hash)
          end

          def facts?(binding:, metadata:, reference:, projection:)
            return false unless reference?(reference) && metadata.is_a?(Hash) && metadata.keys.sort == %i[id kind projection_sha256 record_sha256]
            return false unless binding.dig(:request, :rejected_history) == reference && metadata.except(:projection_sha256) == reference
            return false unless projection.is_a?(Hash) && projection[:source] == 'independent_rejected_repair' && projection[:reference] == reference

            checksum?(metadata[:projection_sha256]) && metadata[:projection_sha256] == Digest::SHA256.hexdigest(json_dump(projection))
          end

          def reference?(value)
            value.is_a?(Hash) && value.keys.sort == %i[id kind record_sha256] && value[:kind] == 'verification' &&
              checksum?(value[:id]) && checksum?(value[:record_sha256])
          end

          def checksum?(value) = value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)
        end
      end
    end
  end
end
