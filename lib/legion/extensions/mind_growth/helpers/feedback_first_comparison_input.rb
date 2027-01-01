# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
require 'legion/extensions/mind_growth/helpers/permitted_local_context'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Versioned comparator for the feedback-first experiment. The feedback
        # mechanism is the only input that may vary between the two proposers;
        # the context selector, request builder, history and available
        # evidence must stay constant. Its verdicts never authorize the
        # original context-selection comparator's verdicts, and a feedback
        # change that has no effect on the repair context is rejected.
        class FeedbackFirstComparisonInput
          include Legion::JSON::Helper

          CONTRACT_VERSION = 1

          def rejection(parent:, bindings:, baseline_reference:, **)
            g0, g1 = bindings.values_at(:g0, :g1)
            return :unbound_feedback_first_input unless matched?(baseline: g0, successor: g1, parent: parent, baseline_reference: baseline_reference)

            before = json_load(g0[:comparison_input])
            after = json_load(g1[:comparison_input])
            return :feedback_first_obligations_changed unless before.is_a?(Hash) && after.is_a?(Hash) && before <= after
            return :noncausal_feedback_first_input if before == after

            facts = permitted_facts(parent: parent)
            return :unbound_feedback_first_input unless facts && digest(facts) == g1.dig(:input_mechanism, :permitted_local_context, :facts_sha256)

            additions = after.except(*before.keys)
            return if relevant_bindings(facts).any? { |row| witness?(additions, row) && !witness?(before, row) }

            :noncausal_feedback_first_input
          end

          private

          # The trace hashes each defining file, so the feedback mechanism
          # identity moves whenever revision_feedback.rb changes between the
          # proposers, while the context selector and request builder
          # identities must not.
          def matched?(baseline:, successor:, parent:, baseline_reference:)
            selected = parent.dig(:request, :selected_baseline)
            return false unless selected && bound?(binding: baseline, reference: baseline_reference) && bound?(binding: successor, reference: selected)
            return false unless baseline[:instructions_sha256] == successor[:instructions_sha256]
            return false if baseline.dig(:comparison_execution, :producer_pid) == successor.dig(:comparison_execution, :producer_pid)

            first, second = [baseline, successor].map { |binding| binding[:input_mechanism] }
            first[:permitted_local_context] == second[:permitted_local_context] &&
              first[:rejected_history] == second[:rejected_history] && first[:task_context] == second[:task_context] &&
              first[:location_input][:input_sha256] == second[:location_input][:input_sha256] &&
              first[:location_input][:sha256] == second[:location_input][:sha256] &&
              first[:feedback_input][:input_sha256] == second[:feedback_input][:input_sha256] &&
              first[:feedback_input][:sha256] != second[:feedback_input][:sha256] &&
              first[:request_input][:sha256] == second[:request_input][:sha256]
          end

          def bound?(binding:, reference:)
            return false unless binding.is_a?(Hash) && binding[:comparison_input].is_a?(String)
            return false unless binding.dig(:comparison_execution, :loaded, :reference) == reference

            input = Digest::SHA256.hexdigest(binding[:comparison_input])
            mechanism = binding[:input_mechanism]
            return false unless input == binding[:input_sha256] && mechanism.is_a?(Hash)
            return false unless %i[request_input location_input].all? { |key| mechanism.dig(key, :output_sha256) == input }

            feedback = mechanism[:feedback_input]
            feedback.is_a?(Hash) && feedback[:feedback_digest] == binding.dig(:parent, :id) &&
              feedback[:direct_grade] == feedback[:feedback_digest] && feedback[:feedback_sha256] == feedback[:external_feedback_sha256]
          end

          def permitted_facts(parent:)
            scope = parent.dig(:repair, :scope)
            return unless scope.is_a?(Hash) && scope[:local_context].is_a?(Hash)

            sources = parent[:sources].transform_keys(&:to_s)
            point = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new.descriptors(sources: sources, scope: scope)&.first
            return unless point

            Legion::Extensions::MindGrowth::Helpers::PermittedLocalContext.new.build(
              source: sources.fetch(scope[:path]), path: scope[:path], source_sha256: scope[:source_sha256],
              method_name: point[:method], statement: point[:statement], input_byte_limit: parent[:limits][:input_bytes], **scope[:local_context]
            )
          end

          def relevant_bindings(facts)
            rows = facts[:statements]
            target = rows.find { |row| row[:id] == facts.dig(:selection, :statement_id) }
            rows.select do |row|
              row[:source_text] && row[:scope_id] == target[:scope_id] && row[:line] < target[:line] &&
                row[:write_names].intersect?(target[:read_names])
            end
          end

          # Recognize both source and structured name/expression projections.
          def witness?(value, row)
            text = row[:source_text]
            name, separator, expression = text.partition('=')
            case value
            when String then value.strip == text
            when Hash
              (!separator.empty? && value[name.strip.to_sym] == expression.strip) || witness?(value.values, row)
            when Array
              (!separator.empty? && value.include?(name.strip) && value.include?(expression.strip)) || value.any? { |item| witness?(item, row) }
            else false
            end
          end

          def digest(value) = Digest::SHA256.hexdigest(json_dump(value))
        end
      end
    end
  end
end
