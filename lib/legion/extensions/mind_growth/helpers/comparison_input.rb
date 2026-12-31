# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/permitted_local_context'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Inspect only the two admitted B requests. A different request ID,
        # label or serialization is not evidence of new repair context.
        class ComparisonInput
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          def rejection(parent:, bindings:, baseline_reference:, **)
            g0, g1 = bindings.values_at(:g0, :g1)
            return :unbound_comparison_input unless matched?(baseline: g0, successor: g1, parent: parent, baseline_reference: baseline_reference)

            before = json_load(g0[:comparison_input])
            after = json_load(g1[:comparison_input])
            return :comparison_obligations_changed unless before.is_a?(Hash) && after.is_a?(Hash)

            # For contracts declaring public_obligations, the credited delta
            # is the nested counterexample.obligations keyed by executed
            # opaque ID.  Every other byte must be unchanged.
            declared = parent.dig(:scope, :public_obligations)
            return obligation_delta_rejection(before: before, after: after, declared: declared, parent: parent) if declared.is_a?(Hash) && !declared.empty?

            # v1 path: standard top-level additions checked via permitted facts.
            return :comparison_obligations_changed unless before <= after
            return :noncausal_comparison_input if before == after

            facts = permitted_facts(parent: parent)
            return :unbound_comparison_input unless facts && digest(facts) == g1.dig(:input_mechanism, :permitted_local_context, :facts_sha256)

            additions = after.except(*before.keys)
            return if relevant_bindings(facts).any? { |row| witness?(additions, row) && !witness?(before, row) }

            :noncausal_comparison_input
          end

          private

          def matched?(baseline:, successor:, parent:, baseline_reference:)
            selected = parent.dig(:request, :selected_baseline)
            return false unless selected && bound?(binding: baseline, reference: baseline_reference) && bound?(binding: successor, reference: selected)
            return false unless baseline[:instructions_sha256] == successor[:instructions_sha256]
            return false if baseline.dig(:comparison_execution, :producer_pid) == successor.dig(:comparison_execution, :producer_pid)

            first, second = [baseline, successor].map { |binding| binding[:input_mechanism] }
            first[:permitted_local_context] == second[:permitted_local_context] &&
              location_binding_match?(first: first[:location_input], second: second[:location_input], parent: parent) &&
              preparation_binding_match?(first: first, second: second) &&
              first[:feedback_input][:sha256] == second[:feedback_input][:sha256] &&
              first[:request_input][:sha256] == second[:request_input][:sha256]
          end

          # The location_input binding pattern is driven by the contract.
          # Context-selection (A = location source file): sha256 differs,
          # input_sha256 same.  Input-state (A ≠ location source file):
          # sha256 same, input_sha256 differs.
          def location_binding_match?(first:, second:, parent:)
            sha_same = first[:sha256] == second[:sha256]
            input_same = first[:input_sha256] == second[:input_sha256]
            return false if sha_same == input_same # both same = no change; both differ = ambiguous

            a_changes_location = a_target_is_location_source?(parent: parent)
            if a_changes_location
              !sha_same && input_same
            else
              sha_same && !input_same
            end
          end

          # Derive whether the contract's A target defines location_input
          # itself (context-selection) or only prepares its input state.
          # The discriminator is the context feature's method: when it IS
          # location_input the source file changes; otherwise the input
          # state changes.  Falls back to true (the v1 pattern) when the
          # contract identity is unavailable.
          def a_target_is_location_source?(parent:)
            baseline = parent[:selected_baseline]
            return true unless baseline.is_a?(Hash)

            feature_set = baseline[:feature_set] || baseline['feature_set']
            return true unless feature_set.is_a?(String)

            features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: feature_set)
            features.fetch('context')[:method] == 'location_input'
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :a_target_is_location_source)
            true
          end

          # When the input mechanism includes a prepare_verification_input
          # trace, verify the A source file changed (sha differs) while
          # the input state was constant (input_sha same).  Absent on
          # v1 contracts — always passes.
          def preparation_binding_match?(first:, second:)
            prep_first = first[:prepare_verification_input]
            prep_second = second[:prepare_verification_input]
            return true unless prep_first || prep_second
            return false unless prep_first.is_a?(Hash) && prep_second.is_a?(Hash)

            prep_first[:input_sha256] == prep_second[:input_sha256] &&
              prep_first[:sha256] != prep_second[:sha256]
          end

          # Validate the nested counterexample.obligations delta for
          # contracts that declare public_obligations in the repair scope.
          # The obligations must exactly match the declared labels sliced
          # by the executed check IDs; every other byte must be unchanged.
          def obligation_delta_rejection(before:, after:, declared:, parent:)
            before_ce = before[:counterexample]
            after_ce = after[:counterexample]
            return :comparison_obligations_changed unless before_ce.is_a?(Hash) && after_ce.is_a?(Hash)

            obligations = after_ce[:obligations]
            return :noncausal_comparison_input unless obligations.is_a?(Hash) && !obligations.empty?
            return :comparison_obligations_changed if before_ce.key?(:obligations)

            # Strip obligations and require deep equality on everything else
            stripped_ce = after_ce.except(:obligations)
            return :comparison_obligations_changed unless stripped_ce == before_ce
            return :comparison_obligations_changed unless after.merge(counterexample: stripped_ce) == before

            # Obligations must match declared labels sliced by executed IDs
            expected = expected_obligations(declared: declared, parent: parent)
            return :unbound_comparison_input unless expected.is_a?(Hash) && !expected.empty?
            return :comparison_obligations_changed unless normalized_obligations(obligations) == normalized_obligations(expected)

            nil
          end

          def expected_obligations(declared:, parent:)
            rows = Array(parent.dig(:execution, :stages, :specs, :evidence, :examples))
            statuses = %w[failed passed].freeze
            executed = rows.filter_map { |row| row[:id] if statuses.include?(row[:status].to_s) }
            return if executed.empty?

            declared.select { |id, _| executed.include?(id.to_s) || executed.include?(id) }
          end

          def normalized_obligations(hash)
            hash.to_h { |k, v| [k.to_s, v.to_s] }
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
