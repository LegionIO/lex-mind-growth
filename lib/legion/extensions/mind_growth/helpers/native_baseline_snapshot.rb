# frozen_string_literal: true

require 'digest/sha2'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        class NativeBaselineSnapshot
          def build(request:, target:, target_bytes:, readonly_sources:, setup:, **identity)
            return unless target_identity?(request: request, target: target, target_bytes: target_bytes, identity: identity)
            return unless readonly_sources.is_a?(Hash) && setup.is_a?(Hash)

            entries = readonly_sources.transform_keys(&:to_s)
            return unless entries.all? { |path, entry| canonical?(path) && entry.is_a?(Hash) && pinned?(entry[:source], entry[:sha256]) }

            sources = entries.to_h do |path, entry|
              [path, { source: entry[:source].dup.freeze, sha256: entry[:sha256] }]
            end
            return unless !sources.key?(target) && pinned?(setup[:source], setup[:sha256])

            { target_path: target, readonly_sources: sources.freeze, setup: { source: setup[:source].dup.freeze, sha256: setup[:sha256] },
              raw_target_sha256: Digest::SHA256.hexdigest(target_bytes), raw_target_bytes: target_bytes.bytesize }
          end

          private

          def target_identity?(request:, target:, target_bytes:, identity:)
            return false unless identity in { target_sha256: String, **nil }

            request[:mode] == 'baseline' && target == request[:path] && canonical?(target) && pinned?(target_bytes, identity[:target_sha256])
          end

          def canonical?(path) = path.is_a?(String) && path.match?(%r{\Alib/[a-z0-9_/]+\.rb\z}) && !path.include?('//')

          def pinned?(bytes, digest)
            bytes.is_a?(String) && digest.is_a?(String) && digest.match?(/\A[a-f0-9]{64}\z/) && Digest::SHA256.hexdigest(bytes) == digest
          end
        end
      end
    end
  end
end
