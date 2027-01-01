# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Builds neutral, byte-bound facts for the trusted reviewer. It never
        # exposes source text, test text, exceptions, or an approval decision.
        class MeasuredReviewContext
          include Legion::JSON::Helper

          DEPENDENCIES = %w[lex-eval lex-mind-growth prism].freeze

          def build(path:, before:, after:, prelude:, diagnostics: [], source_layout: 'flat', **)
            return unless path?(path) && [before, after, prelude].all?(String) && before != after
            return unless %w[flat canonical].include?(source_layout)

            { source_change:       { target: path, before_sha256: sha(before), after_sha256: sha(after),
                              before_span: span(before, after), after_span: span(after, before) },
              evaluation_assembly: assembly(prelude: prelude, implementation: after, source_layout: source_layout),
              dependency_versions: dependencies,
              prior_diagnostics:   diagnostics.filter_map { |row| diagnostic(row: row) } }
          end

          private

          def span(value, other)
            prefix = common_prefix(value, other)
            suffix = common_suffix(value, other, prefix)
            finish = value.bytesize - suffix
            changed = value.byteslice(prefix, finish - prefix) || ''
            { sha256: sha(value), bytes: value.bytesize, changed_sha256: sha(changed), changed_bytes: changed.bytesize,
              byte_start: prefix, byte_end: finish, line_start: line_at(value, prefix), line_end: line_at(value, finish) }
          end

          def assembly(prelude:, implementation:, source_layout:)
            if source_layout == 'canonical'
              return { source_layout: 'canonical', setup_sha256: sha(prelude), setup_bytes: prelude.bytesize,
                       raw_source_sha256: sha(implementation), raw_source_bytes: implementation.bytesize, code_sha256: sha(implementation) }
            end

            wrapper = "#{prelude}\n#{implementation}"
            { prelude_sha256: sha(prelude), prelude_bytes: prelude.bytesize, joining_bytes: 1,
              raw_source_sha256: sha(implementation), raw_source_bytes: implementation.bytesize, wrapper_sha256: sha(wrapper) }
          end

          def diagnostic(row:)
            return unless row.is_a?(Hash) && row[:kind] == 'evaluation' && checksum?(row[:id]) && checksum?(row[:record_sha256])
            return unless row[:target].is_a?(String) && counts?(row[:counts]) && opaque?(row[:examples])

            row.slice(:kind, :id, :record_sha256, :target, :source_sha256, :source_side, :counts, :examples, :prelude_sha256, :spec_sha256, :suite_sha256,
                      :runner_sha256)
          end

          def dependencies
            DEPENDENCIES.to_h { |name| [name, Gem.loaded_specs.fetch(name).version.to_s] }
          end

          def common_prefix(one, two)
            limit = [one.bytesize, two.bytesize].min
            (0...limit).find { |index| one.getbyte(index) != two.getbyte(index) } || limit
          end

          def common_suffix(one, two, prefix)
            limit = [one.bytesize, two.bytesize].min - prefix
            limit.times do |index|
              return index if one.getbyte(-index - 1) != two.getbyte(-index - 1)
            end
            limit
          end

          def line_at(value, offset) = value.byteslice(0, offset).to_s.bytes.count(10) + 1
          def sha(value) = Digest::SHA256.hexdigest(value)
          def path?(value) = value.is_a?(String) && !value.empty? && !value.start_with?('/') && !value.include?('..')
          def checksum?(value) = value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)

          def counts?(value)
            value.is_a?(Hash) && value.keys.sort == %i[errors examples failures passed pending] && value.values.all? { |item| item.is_a?(Integer) && item >= 0 }
          end

          def opaque?(value) = value.is_a?(Array) && value.all? { |item| item in { id: String, status: /\A(?:passed|failed)\z/ } }
        end
      end
    end
  end
end
