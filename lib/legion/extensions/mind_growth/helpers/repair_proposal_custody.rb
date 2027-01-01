# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/rejected_history_custody'
require 'legion/extensions/mind_growth/helpers/task_context_custody'
require 'legion/extensions/mind_growth/helpers/selected_baseline_custody'
require 'legion/extensions/mind_growth/helpers/check_comparison_attempt'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Provenance of an inert native proposal is distinct from permission
        # to execute or adopt it. Comparison custody reopens the proposer snapshot.
        class RepairProposalCustody
          include Legion::JSON::Helper

          def valid?(proposal:, admission:, parent:, sources:, rejected_history: nil, task_context: nil, **)
            return false unless proposal.is_a?(Hash) && proposal[:status] == 'proposed'
            return false unless record_bound?(proposal: proposal, admission: admission, parent: parent,
                                              rejected_history: rejected_history, task_context: task_context)

            terminal?(proposal: proposal) && materialized?(proposal: proposal, parent: parent, sources: sources)
          end

          def record_bound?(proposal:, admission:, parent:, rejected_history: nil, task_context: nil, **)
            return false unless proposal.is_a?(Hash) && admission.is_a?(Hash) && parent.is_a?(Hash)
            return false unless proposal in { classification: 'model_generated_repair', qualified: false, approved: false }
            return false unless %w[proposed rejected].include?(proposal[:status])
            return false unless proposal[:generation_id] == digest(proposal.except(:generation_id))
            return false unless admission_bound?(proposal: proposal, admission: admission)
            return false unless bound_parent?(binding: proposal[:binding], parent: parent) && comparison_bound?(binding: proposal[:binding], parent: parent)
            return false unless Legion::Extensions::MindGrowth::Helpers::RejectedHistoryCustody.new.valid?(
              binding: proposal[:binding], parent: parent, projection: rejected_history
            )
            return false unless Legion::Extensions::MindGrowth::Helpers::TaskContextCustody.new.valid?(
              binding: proposal[:binding], parent: parent, projection: task_context
            )

            proposal[:status] != 'rejected' || (proposal[:reason].is_a?(String) && !proposal[:reason].empty?)
          end

          private

          def admission_bound?(proposal:, admission:)
            return false unless proposal[:admission_sha256] == digest(admission) && admission[:binding] == proposal[:binding]

            admission[:call_id].is_a?(String) && admission[:call_id].match?(/\A[a-f0-9]{24}\z/) && admission[:started_at].is_a?(String)
          end

          def comparison_bound?(binding:, parent:)
            return true unless binding.key?(:comparison_execution)

            context = binding[:comparison_execution]
            attempt = Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new
            attempt.valid?(context: context, parent: parent) &&
              attempt.mechanism_bound?(context: context, binding: binding)
          end

          def bound_parent?(binding:, parent:)
            return false unless binding.is_a?(Hash) && binding[:parent] == parent.slice(:kind, :id)
            return false unless Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.parent?(binding: binding, parent: parent)
            return false unless %w[evaluation verification].include?(parent[:kind]) && checksum?(parent[:id])
            return false unless digest(binding[:request]) == digest(parent[:request]) && digest(binding[:policy]) == digest(parent[:repair])
            return false unless binding[:limits] == parent[:limits] && checksum?(binding[:input_sha256])
            return false unless binding[:parent_record_sha256] == parent[:record_sha256] && checksum?(binding[:parent_record_sha256])
            return false unless canonical_parent_policy?(binding: binding, parent: parent)

            source = string_keys(parent[:sources])
            source && digest(binding[:source_digests]) == digest(source.transform_values { |text| sha(text) })
          end

          def canonical_parent_policy?(binding:, parent:)
            return true unless parent.dig(:request, :source_layout) == 'canonical'
            return false unless parent.dig(:execution, :stages, :specs) in { passed: false, exit_code: 1 }
            return false unless parent.dig(:counts, :failures).is_a?(Integer) && parent[:counts][:failures].positive?

            parent[:review_policy].is_a?(Hash) && !parent[:review_policy].empty? &&
              digest(binding[:review_policy]) == digest(parent[:review_policy])
          end

          def terminal?(proposal:)
            metadata = proposal[:native_metadata]
            binding = proposal[:binding]
            return false unless metadata.is_a?(Hash) && metadata[:routing].is_a?(Hash)
            return false unless terminal_route?(metadata: metadata, policy: binding[:policy])
            return false unless metadata[:output_limit] in { requested_max_tokens: Integer => requested, effective_max_tokens: Integer => effective }
            return false unless requested == binding[:limits][:output_tokens] && effective.between?(1, requested)

            output = metadata.dig(:tokens, :output)
            output.is_a?(Integer) && output.positive? && output <= effective && proposal[:raw].is_a?(String) &&
              proposal[:raw].bytesize <= binding[:limits][:output_bytes] && sha(proposal[:raw]) == proposal[:raw_sha256]
          end

          def terminal_route?(metadata:, policy:)
            return false unless policy.is_a?(Hash) && %i[provider model].all? { |key| !metadata[:routing][key].to_s.empty? }
            return false unless %i[provider instance model].all? { |key| policy[key].nil? || metadata[:routing][key].to_s == policy[key] }

            metadata[:request_id].is_a?(String) && !metadata[:request_id].empty? &&
              %w[end_turn stop_sequence stop].include?(metadata.dig(:stop, :reason).to_s)
          end

          def materialized?(proposal:, parent:, sources:)
            before = string_keys(parent[:sources])
            after = string_keys(sources)
            declared = string_keys(proposal[:candidate_sources])
            scope = proposal.dig(:binding, :policy, :scope)
            return false unless before && after && declared && materialization_scope?(scope: scope, source: before, parent: parent)
            return false unless after == declared && digest(proposal[:candidate_digests]) == digest(after.transform_values { |value| sha(value) })

            edits = proposal[:edits]
            maximum = proposal.dig(:binding, :limits, :max_edits)
            return false unless edits.is_a?(Array) && maximum.is_a?(Integer) && edits.size.between?(1, maximum)

            source = before.fetch(scope[:path])
            ranges = edits.map { |edit| edit_range(edit: edit, scope: scope, source: source) }
            return false if ranges.any?(nil)

            revised = apply_ranges(source: source, ranges: ranges)
            revised && before.merge(scope[:path] => revised) == after && before != after
          end

          def materialization_scope?(scope:, source:, parent:)
            scope.is_a?(Hash) && source[scope[:path]].is_a?(String) && scope[:source_sha256] == sha(source[scope[:path]]) &&
              scope[:task] == parent.dig(:scope, :objective)
          end

          def apply_ranges(source:, ranges:)
            revised = source.dup
            boundary = source.size
            ranges.sort_by(&:first).reverse_each do |first, last, replacement|
              return false if last > boundary

              revised[first...last] = replacement
              boundary = first
            end
            revised
          end

          def edit_range(edit:, scope:, source:)
            return unless edit.is_a?(Hash) && edit.keys.sort == %i[after before path] && edit[:path] == scope[:path]
            return unless edit[:before].is_a?(String) && !edit[:before].empty? && edit[:after].is_a?(String)
            return if edit[:after].include?("\n") || edit[:after].include?("\r")
            return unless selected?(scope: scope, source: source, text: edit[:before])

            first = source.index(edit[:before])
            return unless first && !source.index(edit[:before], first + 1)

            [first, first + edit[:before].size, edit[:after]]
          end

          def selected?(scope:, source:, text:)
            scope[:statements].is_a?(Array) && scope[:statements].any? do |row|
              row.is_a?(Hash) && row[:line].is_a?(Integer) && row[:line].positive? && row[:method].is_a?(String) &&
                row[:sha256] == sha(text) && source.lines[row[:line] - 1]&.strip == text
            end
          end

          def string_keys(value)
            return unless value.is_a?(Hash) && value.values.all?(String) && value.keys.map(&:to_s).uniq.size == value.size

            value.transform_keys(&:to_s)
          end

          def sha(value) = Digest::SHA256.hexdigest(value)
          def digest(value) = sha(json_dump(value))
          def checksum?(value) = value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)
        end
      end
    end
  end
end
