# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/canonical_eval_handoff'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module CanonicalVerification
          private

          def verification_reviews(binding:)
            return canonical_reviews(binding: binding, review_candidate: true) if canonical_baseline_request?(request: @request)

            evaluator = Legion::Extensions::Eval::Client.new(trusted_specs: true, spec_evidence: true, measured_review_context: true)
            before = review(evaluator: evaluator, sources: @sources, arm: :baseline)
            return refused(reason: :stale_verification) unless current?

            candidate = review(evaluator: evaluator, sources: @candidate, arm: :candidate)
            return refused(reason: :stale_verification) unless current?

            { success: true, baseline: before, candidate: candidate }
          end

          def canonical_reviews(binding:, review_candidate:)
            before_packet = canonical_packet(sources: @sources, expected: @repair_parent_execution&.dig(:execution, :stages, :specs, :evidence, :code_sha256))
            return refused(reason: :invalid_canonical_parent) unless before_packet

            before = canonical_evaluator(packet: before_packet).evaluate_behavior(code: before_packet[:code], spec_code: @spec)
            return refused(reason: :stale_verification) unless current?
            unless Legion::Extensions::MindGrowth::Helpers::CanonicalEvalHandoff.new.matches_before?(
              actual: before, expected: @repair_parent_execution[:execution]
            )
              return persist_canonical_before_refusal(binding: binding, before: before)
            end

            packet = canonical_packet(sources: @candidate, expected: @repair_candidate_digests&.[](@request[:path]))
            return refused(reason: :invalid_canonical_candidate) unless packet

            evaluator = canonical_evaluator(packet: packet)
            candidate = if review_candidate
                          review(evaluator: evaluator, sources: @candidate, arm: :candidate)
                        else
                          evaluator.evaluate_behavior(code: packet[:code], spec_code: @spec)
                        end
            return refused(reason: :stale_verification) unless current?

            { success: true, baseline: before, candidate: candidate }
          end

          def canonical_packet(sources:, expected:)
            Legion::Extensions::MindGrowth::Helpers::CanonicalEvalHandoff.new.build(
              request: @request, sources: sources, expected_sha256: expected, readonly_sources: baseline_dependency_sources,
              setup: { source: @prelude, sha256: @request[:prelude_sha256] }
            )
          end

          def canonical_evaluator(packet:)
            Legion::Extensions::Eval::Client.new(trusted_specs: true, spec_evidence: true, measured_review_context: true,
                                                 source_snapshot: packet[:source_snapshot])
          end

          def verification_code(sources:)
            raw = sources.fetch(@request[:path])
            canonical_baseline_request?(request: @request) ? raw : "#{@prelude}\n#{raw}"
          end

          def canonical_refusal_path
            generated = @admission && @admission[:generation_id]
            File.join(@root, "repair-before-refusal-#{generated}.json") if checksum?(value: generated)
          end

          def enforce_canonical_publication(record:)
            return unless canonical_baseline_request?(request: @request)

            valid = native_execution_custody?(record: record, kind: 'verification')
            record[:execution_custody] = { passed: valid }
            history = !@request.key?(:rejected_history) || repair_history_join?(binding: record[:binding], parent: @repair_parent_execution)
            record[:rejected_history_custody] = { passed: history } if @request.key?(:rejected_history)
            context = !@request.key?(:task_context) || repair_task_context_join?(binding: record[:binding], parent: @repair_parent_execution)
            record[:task_context_custody] = { passed: context } if @request.key?(:task_context)
            return if valid && history && context

            record[:qualified] = record[:qualification][:passed] = record[:approved] = false
            record[:approval][:passed] = false
            record[:approval][:reason] = if valid
                                           (history ? 'invalid_task_context' : 'invalid_rejected_history')
                                         else
                                           'invalid_canonical_execution_custody'
                                         end
          end

          def restore_canonical_before_refusal(binding:)
            return unless canonical_baseline_request?(request: @request)

            path = canonical_refusal_path
            return refused(reason: :invalid_generated_admission) unless path
            return unless File.exist?(path) || File.symlink?(path)

            bytes = read(path: path, limit: @limits[:input_bytes] * 8)
            record = bytes && json_load(bytes)
            return refused(reason: :stale_canonical_before_refusal) unless canonical_refusal?(record: record, binding: binding)

            canonical_refusal_result(record: record, path: path, replayed: true)
          end

          def canonical_refusal?(record:, binding:)
            return false unless record.is_a?(Hash) && record[:refusal_id] == digest(value: record.except(:refusal_id))
            return false unless record in { classification: 'canonical_before_refusal', qualified: false, approved: false }
            return false unless record[:reason] == 'canonical_baseline_mismatch'
            return false unless record[:binding_sha256] == digest(value: binding) && record[:generation_id] == @admission[:generation_id]

            record[:parent] == @admission[:parent] && record[:parent_record_sha256] == @repair_parent_execution[:record_sha256] &&
              record[:expected_before_sha256] == digest(value: @repair_parent_execution[:execution]) &&
              record[:expected_source_sha256] == @repair_parent_execution.dig(:execution, :stages, :specs, :evidence, :code_sha256)
          end

          def persist_canonical_before_refusal(binding:, before:)
            path = canonical_refusal_path
            return refused(reason: :invalid_generated_admission) unless path

            record = { classification: 'canonical_before_refusal', reason: 'canonical_baseline_mismatch',
                       binding_sha256: digest(value: binding), generation_id: @admission[:generation_id], parent: @admission[:parent],
                       parent_record_sha256: @repair_parent_execution[:record_sha256],
                       expected_before_sha256: digest(value: @repair_parent_execution[:execution]),
                       expected_source_sha256: @repair_parent_execution.dig(:execution, :stages, :specs, :evidence, :code_sha256), actual_before: before,
                       qualified: false, approved: false }
            record[:refusal_id] = digest(value: record)
            File.open(path, 'wx', 0o400) { |file| file.write(json_dump(record)) }
            canonical_refusal_result(record: record, path: path, replayed: false)
          end

          def canonical_refusal_result(record:, path:, replayed:)
            refused(reason: :canonical_baseline_mismatch).merge(refusal_id: record[:refusal_id], artifact: File.basename(path),
                                                                candidate_evaluated: false, replayed: replayed)
          end
        end
      end
    end
  end
end
