# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/sibling_repair_invocation'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Only the newly disclosed declaration may differ. The actual client,
        # reported missing methods, edit, independent grade and task stay fixed.
        class SiblingComparisonInput
          include Legion::JSON::Helper
          extend Legion::JSON::Helper
          include Legion::Logging::Helper

          # Preparation, enrollment and execution must agree on the same
          # predicate. A versioned episode never falls back to the original.
          def self.for_mechanism(mechanism:)
            require 'legion/extensions/mind_growth/helpers/sibling_visibility_comparison_input'
            require 'legion/extensions/mind_growth/helpers/sibling_alias_comparison_input'

            [Legion::Extensions::MindGrowth::Helpers::SiblingLiteralComparisonInput,
             Legion::Extensions::MindGrowth::Helpers::SiblingVisibilityComparisonInput,
             Legion::Extensions::MindGrowth::Helpers::SiblingAliasComparisonInput].find { |predicate| mechanism == predicate::MECHANISM }
          end

          def self.declaration_delta?(before:, after:, declaration:)
            return false unless before.is_a?(Hash) && after.is_a?(Hash) && declaration.is_a?(String)
            return false unless declaration.match?(/\A(?:[mc]?attr_(?:reader|writer|accessor))\s+:[a-z_]\w*(?:,\s*:[a-z_]\w*)*\z/)
            return false if json_dump(before).include?(declaration)

            old_api = before.dig(:evidence, :sibling_api)
            api = after.dig(:evidence, :sibling_api)
            return false unless old_api.is_a?(String) && api.is_a?(String) && api.lines(chomp: true).count(declaration) == 1

            stripped = api.lines.reject { |line| line.chomp == declaration }.join
            normalized = after.merge(evidence: after[:evidence].merge(sibling_api: stripped))
            normalized == before
          end

          def rejection(parent:, bindings:, baseline_reference:, **)
            baseline, successor = bindings.values_at(:g0, :g1)
            reference = parent.dig(:request, :selected_baseline)
            facts = parent.dig(:scope, :sibling_evidence)
            return :unbound_comparison_input unless reference && facts && matched?(first: baseline, second: successor)

            before = document(binding: baseline, reference: baseline_reference, facts: facts, parent: parent)
            after = document(binding: successor, reference: reference, facts: facts, parent: parent)
            return :unbound_comparison_input unless before && after
            return :noncausal_comparison_input if before == after

            delta_rejection(before: before, after: after, facts: facts)
          rescue Legion::JSON::ParseError, KeyError, TypeError, ArgumentError => e
            handle_exception(e, level: :warn, operation: :compare_sibling_evidence)
            :unbound_comparison_input
          end

          private

          def delta_rejection(before:, after:, facts:)
            new_lines = after.dig(:evidence, :sibling_api).lines(chomp: true) - before.dig(:evidence, :sibling_api).lines(chomp: true)
            return :comparison_obligations_changed unless new_lines.one? && self.class.declaration_delta?(
              before: before, after: after, declaration: new_lines.first
            )

            names = new_lines.first.scan(/:([a-z_]\w*)/).flatten
            return :noncausal_comparison_input unless names.intersect?(before.dig(:evidence, :missing_methods))
            return :noncausal_comparison_input unless facts.fetch(:siblings).first.fetch(:source).lines.map(&:strip).include?(new_lines.first)

            nil
          end

          def matched?(first:, second:)
            return false unless first.is_a?(Hash) && second.is_a?(Hash) && first[:instructions_sha256] == second[:instructions_sha256]
            return false if first.dig(:comparison_execution, :producer_pid) == second.dig(:comparison_execution, :producer_pid)

            left, right = [first, second].map { |binding| binding[:input_mechanism] }
            return false unless left.is_a?(Hash) && right.is_a?(Hash)
            return false unless left[:permitted_local_context] == right[:permitted_local_context]
            return false unless left.dig(:request_input, :input_sha256) == right.dig(:request_input, :input_sha256)
            return false unless left.dig(:defined_method_lines, :sha256) != right.dig(:defined_method_lines, :sha256)
            return false unless left.dig(:defined_method_lines, :output_sha256) != right.dig(:defined_method_lines, :output_sha256)
            return false unless left.dig(:defined_method_names, :output_sha256) == right.dig(:defined_method_names, :output_sha256)

            %i[request_input location_input feedback_input prepare_verification_input defined_method_names].all? do |name|
              left.dig(name, :sha256).is_a?(String) && left.dig(name, :sha256) == right.dig(name, :sha256)
            end
          end

          def document(binding:, reference:, facts:, parent:)
            return unless binding.dig(:comparison_execution, :loaded, :reference) == reference
            return unless binding[:comparison_input].is_a?(String) && Digest::SHA256.hexdigest(binding[:comparison_input]) == binding[:input_sha256]

            mechanism = binding.fetch(:input_mechanism)
            return unless %i[request_input location_input].all? { |name| mechanism.dig(name, :output_sha256) == binding[:input_sha256] }
            return unless mechanism.dig(:sibling_evidence, :facts_sha256) == digest(facts)
            return unless mechanism.dig(:feedback_input, :direct_grade) == parent[:id] && mechanism.dig(:feedback_input, :feedback_digest) == parent[:id]
            return unless role_calls?(binding: binding, facts: facts)

            document = json_load(binding.fetch(:comparison_input))
            return unless document.is_a?(Hash) && evidence_matches?(document: document, mechanism: mechanism, facts: facts, parent: parent)
            return unless document[:objective] == parent.dig(:scope, :objective) && document.dig(:counterexample, :parent, :id) == parent[:id]

            document
          end

          def evidence_matches?(document:, mechanism:, facts:, parent:)
            evidence = document[:evidence]
            return false unless evidence.is_a?(Hash) && evidence[:sibling_api].is_a?(String) && evidence[:missing_methods].is_a?(Array)
            return false unless evidence[:sibling_client] == facts[:code] && evidence[:public_obligations] == parent.dig(:scope, :public_obligations)

            mechanism.dig(:sibling_evidence, :projection_sha256) == digest(evidence.slice(:sibling_api, :missing_methods))
          end

          def role_calls?(binding:, facts:)
            pid = binding.dig(:comparison_execution, :producer_pid)
            return false unless pid.is_a?(Integer) && pid.positive?

            source = facts.fetch(:siblings).first.fetch(:source)
            Legion::Extensions::MindGrowth::Helpers::SiblingRepairInvocation::OWNERS.all? do |name, owner|
              row = binding.dig(:input_mechanism, name)
              row.is_a?(Hash) && row[:pid] == pid && row[:owner] == owner && row[:method] == name.to_s &&
                row[:input_sha256] == digest(source) && row[:output_sha256].is_a?(String)
            end
          end

          def digest(value) = Digest::SHA256.hexdigest(json_dump(value))
        end
      end
    end
  end
end
