# frozen_string_literal: true

require 'legion/extensions/mind_growth/contract/templates/pinned_materials'
require 'legion/extensions/mind_growth/contract/templates/sibling_transfer_cases'
require 'legion/extensions/mind_growth/contract/templates/sibling_visibility_cases'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling/causal_probe'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_visibility/qualification'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_visibility/retained_materials'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          # A distinct nonpublic-visibility failure on the existing sibling feature pair.
          # Historical accessor and heredoc contracts retain their own comparisons and cases.
          module CodegenSiblingVisibility
            extend Legion::Extensions::MindGrowth::Contract::Templates::PinnedMaterials
            extend Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingVisibility::RetainedMaterials

            TRANSFER_CASES   = Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases
            VISIBILITY_CASES = Legion::Extensions::MindGrowth::Contract::Templates::SiblingVisibilityCases

            DEFINITION = begin
              cases = VISIBILITY_CASES.cases
              raise ArgumentError, 'three sibling visibility cases required' unless cases.is_a?(Array) && cases.size == 3

              confirmation = VISIBILITY_CASES.confirmation_cases
              raise ArgumentError, 'twenty confirmation cases required' unless confirmation.is_a?(Array) && confirmation.size == 20

              confirmation_ids = confirmation.map { |entry| entry.fetch(:case_id) }
              raise ArgumentError, 'confirmation cases must be unique' unless confirmation_ids.uniq.size == 20

              case_ids = cases.map { |entry| entry.fetch(:case_id) }
              raise ArgumentError, 'confirmation overlaps native transfer' if case_ids.intersect?(confirmation_ids)

              assistance = 'Independent OMP author prepared qualification controls, the public reproduction and transfer cases; no generation or approval.'
              scorer = { a: CONTEXT, b: FEEDBACK }.transform_values do |recipe|
                checks = recipe.fetch(:checks)
                failures, guards = checks.partition { |row| row.fetch(:parent_status) == :failed }
                { required_example_count: checks.size, weakness_check_ids: failures.map { |row| row.fetch(:id) },
                  guard_check_ids: guards.map { |row| row.fetch(:id) } }
              end
              scorer[:c] = { required_examples: cases.size, disjoint_from: %w[a b] }
              rule = {
                schema_version:         1,
                native_path:            { sealed_case_ids: case_ids, min_case_lead: 1,
                                          prior_positives_preserved: true, cold_invocation_on_win: true, recovery_drill_on_win: true },
                winner_confirmation:    { planned: true, additional_case_ids: confirmation_ids,
                                          min_case_lead_per_control: 2, protected_losses_allowed: 0,
                                          blind_assignment: true },
                assistance_cost_bounds: { max_output_tokens: 65_536, max_revisions: 1 },
                decisions:              { retained_requires: %w[both_stages independent_approval verified_cold_execution successful_recovery
                                                                native_adopted_bytes confirm_use_before_reporting],
                                          decline_reasons:   %w[margin_missed regression bounds_exceeded],
                                          defer_reasons:     %w[panel_unavailable_at_freeze incomplete_evidence execution_uncertain] }
              }
              pool_source = "module Pool\n  extend self\n  def flush = true\n  private\n  def reserve = true\n  " \
                            "def self.status = true\n  public\n  def publish = true\nend\n"
              # The client calls a private method on an extend-self module.
              # The B role must reject it; the fixture drives the causal probe.
              fixture = {
                objective: FEEDBACK.fetch(:objective),
                code:      "module Client\n  def self.read = Pool.reserve\nend\n",
                siblings:  [{ path: 'lib/pool.rb', source: pool_source }]
              }
              Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.deep_freeze(
                id: 'codegen-sibling-visibility-v1', failure_episode: 'nonpublic_sibling_declaration_v1',
                feature_set: 'codegen_sibling_v1', repository: 'LegionIO/lex-codegen', assistance: assistance,
                features: {
                  'context'  => { path: 'lib/legion/extensions/codegen/helpers/sibling_context.rb', feature: 'context',
                                  owner: 'Legion::Extensions::Codegen::Helpers::SiblingContext', method: 'defined_method_lines' },
                  'feedback' => { path: 'lib/legion/extensions/codegen/helpers/sibling_validation.rb', feature: 'feedback',
                                  owner: 'Legion::Extensions::Codegen::Helpers::SiblingValidation', method: 'defined_method_names' }
                },
                roles: { context: CONTEXT, feedback: FEEDBACK },
                grounding: [{ path:   'lib/legion/extensions/codegen/runners/from_gap.rb',
                              sha256: '9b73d25efc9adc759c3ee06e365d84ed82298ac4d6fa7ab477af368248f93750' },
                            { path:   'spec/legion/extensions/codegen/runners/from_gap_accessor_causality_spec.rb',
                              sha256: '3efa1cb3b6fba102bd4862585bdd3734a86f8527287bad88929d8332a1dca79d' }],
                manifest: { scorer:    scorer,
                            author:    { name: 'independent-contract-author', assistance: assistance },
                            evaluator: { kind: 'independent', binding: 'same pinned route as generation; qualification does not grant approval' },
                            retention: { policy:      'durable_create_once',
                                         description: 'Planned confirmation: blind twenty-case panel replicated net lead per control, ' \
                                                      'zero protected losses.' } },
                input_comparison: { mode: 'baseline', mechanism: 'sibling_visibility_exclusion_v1' },
                retention_rule: rule, cases: cases, confirmation_cases: confirmation,
                diagnostic_triggers: [
                  { runner_class: 'Legion::Extensions::Factory::Runners::Factory', function: 'run_pipeline' },
                  { runner_class: 'Legion::Extensions::Codegen::Runners::FromGap', function: 'generate' }
                ],
                causal: { probe: Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling::CAUSAL_PROBE,
                          fixture: fixture, fact_path: %w[evidence sibling_api],
                          expected_fact: { mechanism: 'sibling_visibility_exclusion_v1', declaration: 'def reserve = true' } }
              )
            end
          end
        end
      end
    end
  end
end
