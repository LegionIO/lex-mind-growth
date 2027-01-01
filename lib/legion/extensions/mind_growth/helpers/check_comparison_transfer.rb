# frozen_string_literal: true

require 'legion/logging'
require 'legion/settings/helper'
require 'legion/extensions/eval'
require 'legion/extensions/eval/client'
require 'legion/extensions/mind_growth/helpers/check_comparison_execution_reader'
require 'legion/extensions/mind_growth/helpers/transfer_repair'
require 'legion/extensions/mind_growth/helpers/artifact_source'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Transports an existing native first attempt to Eval. It neither
        # generates another candidate nor grants review or adoption authority.
        class CheckComparisonTransfer
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          def initialize(root:, cases:, stores:, case_controls: nil, transfer_repair_opts: {}, **)
            @root = root
            @cases = cases
            @case_controls = case_controls
            @transfer_repair_opts = transfer_repair_opts
            @reader = Legion::Extensions::MindGrowth::Helpers::CheckComparisonExecutionReader.new(cases: cases, stores: stores,
                                                                                                  transfer_repair_opts: transfer_repair_opts)
          end

          def freeze(plan:, **)
            ordinary = Legion::Extensions::Eval::Helpers::SpecRunner.new(evidence: true)
            client(operation: ordinary).freeze_check_comparison(plan: plan)
          end

          def evaluate(plan_id:, arm_id:, case_id:, reference:, **)
            admitted = @reader.proposal(reference: reference, case_id: case_id)
            return unavailable(reason: :native_admission_required) unless admitted

            proof = admitted[:proof]
            return unavailable(reason: :comparison_slot_mismatch) unless proof[:arm_id] == arm_id && proof[:case_id] == case_id
            return unavailable(reason: :batch_operation_unavailable) unless Legion::Extensions::Eval::Helpers::SpecRunner.respond_to?(:for_batch_verifier)

            operation = Legion::Extensions::Eval::Helpers::SpecRunner.for_batch_verifier(
              sealed_data: sealed_data_for(case_id: case_id)
            )
            client(operation: operation).evaluate_check_vector(
              plan_id: plan_id, arm_id: arm_id, case_id: case_id,
              source: admitted[:source], execution_binding: reference
            )
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :transfer_check_comparison)
            unavailable(reason: :native_execution_unavailable)
          end

          def score(plan_id:, **)
            client(operation: Legion::Extensions::Eval::Helpers::SpecRunner.new(evidence: true)).score_check_comparison(plan_id: plan_id)
          end

          def prepared_comparison_source(source_contract:, artifacts:, **)
            Legion::Extensions::MindGrowth::Helpers::ArtifactSource.resolve(source_contract: source_contract, artifacts: artifacts)
          end

          def decide(plan_id:, reveal:, **)
            client(operation: Legion::Extensions::Eval::Helpers::SpecRunner.new(evidence: true)).decide_check_comparison(
              plan_id: plan_id, reveal: reveal
            )
          end

          private

          def sealed_data_for(case_id:)
            if @case_controls
              row = @case_controls.find { |item| item[:case_id] == case_id }
              return row && row[:sealed_data_file]
            end

            settings_cases = settings.dig(:local_verification, :successor, :cases) ||
                             settings.dig(:local_verification, :enrollment, :cases)
            # Prefer settings cases when the case_id exists there; otherwise
            # fall through to the constructor-supplied cases so confirmation
            # panels can resolve their own sealed_data documents.
            cases = if settings_cases.is_a?(Array) && settings_cases.any? { |item| item[:case_id] == case_id }
                      settings_cases
                    else
                      @cases
                    end
            row = cases.find { |item| item[:case_id] == case_id } if cases.is_a?(Array)
            row && row[:sealed_data_file]
          end

          def client(operation:)
            Legion::Extensions::Eval::Client.new(
              spec_runner: operation, comparison_root: @root, execution_reader: @reader
            )
          end

          def unavailable(reason:) = { status: 'unassessed', reason: reason.to_s }
        end
      end
    end
  end
end
