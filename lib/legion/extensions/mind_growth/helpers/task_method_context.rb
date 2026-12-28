# frozen_string_literal: true

require 'digest/sha2'
require 'prism'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Explicit original-source context only. The native statement descriptor
        # must already expose this entire method; a smaller region is not widened.
        class TaskMethodContext
          include Legion::JSON::Helper

          DEFAULT_NODES = %i[optional_parameter_node optional_keyword_parameter_node].freeze
          DEFINITION_NODES = %i[def_node class_node module_node singleton_class_node].freeze

          def build(sources:, scope:, grant:, **)
            return unless permitted_target?(sources: sources, scope: scope, grant: grant)

            source = sources[grant[:path]]
            return unless source.is_a?(String) && sha(source) == grant[:source_sha256]

            points = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new.descriptors(sources: sources, scope: scope)
            point = points&.find { |row| selected?(point: row, selector: grant[:selector]) }
            return unless point && region?(region: point[:region], grant: grant)

            definition = definition(source: source, name: grant[:selector][:method])
            return unless definition && definition.location.start_line == grant[:span][:first_line] &&
                          definition.location.end_line == grant[:span][:last_line] && public_body?(definition: definition)

            excerpt = point[:region][:before]
            return unless sha(excerpt) == grant[:excerpt_sha256]

            immutable(json_load(json_dump(grant)).merge(excerpt: excerpt.dup))
          end

          private

          def permitted_target?(sources:, scope:, grant:)
            grant?(value: grant) && sources.is_a?(Hash) && scope.is_a?(Hash) &&
              grant.values_at(:path, :source_sha256) == scope.values_at(:path, :source_sha256) &&
              Array(scope[:statements]).include?(grant[:selector])
          end

          def grant?(value:)
            return false unless value.is_a?(Hash) && value.keys.sort == %i[excerpt_sha256 path selector source_sha256 span]
            return false unless value[:path].is_a?(String) && checksum?(value: value[:source_sha256]) && checksum?(value: value[:excerpt_sha256])

            selector?(selector: value[:selector]) && span?(span: value[:span])
          end

          def selector?(selector:)
            selector.is_a?(Hash) && selector.keys.sort == %i[line method sha256] && selector[:method].is_a?(String) &&
              selector[:line].is_a?(Integer) && selector[:line].positive? && checksum?(value: selector[:sha256])
          end

          def span?(span:)
            span.is_a?(Hash) && span.keys.sort == %i[first_line last_line] && span.values.all?(Integer) &&
              span[:first_line].positive? && span[:last_line] >= span[:first_line]
          end

          def selected?(point:, selector:)
            point[:method] == selector[:method] && point[:statement][:line] == selector[:line] &&
              sha(point[:statement][:text]) == selector[:sha256]
          end

          def region?(region:, grant:)
            region.is_a?(Hash) && region[:before].is_a?(String) &&
              region.values_at(:path, :first_line, :last_line, :match_line) ==
                [grant[:path], grant[:span][:first_line], grant[:span][:last_line], grant[:selector][:line]]
          end

          def definition(source:, name:)
            parsed = Prism.parse(source)
            return unless parsed.success?

            matches = []
            parsed.value.breadth_first_search do |node|
              matches << node if node.is_a?(Prism::DefNode) && node.name.to_s == name
              false
            end
            matches.first if matches.one?
          end

          def public_body?(definition:)
            # A literal nil on the pinned method's own keyword carries no
            # private value or expression. Block defaults remain out of scope.
            keywords = definition.parameters&.keywords
            forbidden = false
            definition.breadth_first_search do |node|
              forbidden = true if DEFAULT_NODES.include?(node.type) && !(keywords&.include?(node) && node.value.is_a?(Prism::NilNode))
              forbidden = true if !node.equal?(definition) && DEFINITION_NODES.include?(node.type)
              false
            end
            !forbidden
          end

          def checksum?(value:)
            value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
          end

          def sha(value) = Digest::SHA256.hexdigest(value)

          def immutable(value)
            case value
            when Hash
              value.each do |key, entry|
                immutable(key)
                immutable(entry)
              end
            when Array
              value.each { |entry| immutable(entry) }
            end
            value.freeze
          end
        end
      end
    end
  end
end
