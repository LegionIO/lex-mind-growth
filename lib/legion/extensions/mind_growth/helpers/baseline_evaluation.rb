# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module BaselineEvaluation
          private

          def baseline_seed?
            @request[:mode] == 'baseline' && @candidate.nil?
          end

          def baseline_binding
            path = Legion::Extensions::Eval::Helpers::SpecRunner.instance_method(:run).source_location.first
            checksum = Digest::SHA256.file(path).hexdigest
            @watched[path] = checksum
            { request: @request, scope: @scope, runner_scope_sha256: Digest::SHA256.hexdigest(@runner_scope),
              source_digests: source_digests(sources: @sources), policy: @policy, limits: @limits, repair: @repair_policy,
              verifier: { name: 'Legion::Extensions::Eval::Client#evaluate_behavior', source_sha256: Digest::SHA256.file(__FILE__).hexdigest,
                          runner: { path: path, sha256: checksum } } }
          end

          def assess_baseline(path:, binding:)
            return refused(reason: :stale_verification) unless current?

            evaluator = Legion::Extensions::Eval::Client.new(trusted_specs: true, spec_evidence: true)
            return refused(reason: :behavioral_evaluator_unavailable) unless evaluator.respond_to?(:evaluate_behavior)

            evaluation = evaluator.evaluate_behavior(code: "#{@prelude}\n#{@sources.fetch(@request[:path])}", spec_code: @spec)
            return refused(reason: :stale_verification) unless current?

            record = { binding: binding, classification: 'independent_baseline', input_sources: @sources,
                       evaluation: evaluation, counts: suite_counts(stage: evaluation.dig(:stages, :specs)) }
            record[:evaluation_id] = digest(value: record)
            File.open(path, 'wx', 0o600) { |file| file.write(json_dump(record)) }
            publish_record(record: record, kind: 'evaluation')
            baseline_result(record: record, path: path).merge(replayed: false)
          end

          def restore_baseline(path:, binding:)
            bytes = read(path: path, limit: @limits[:input_bytes] * 8)
            return refused(reason: :invalid_evaluation_record) unless bytes

            record = json_load(bytes)
            unless record.is_a?(Hash) && record[:evaluation_id] == digest(value: record.except(:evaluation_id))
              return refused(reason: :invalid_evaluation_record)
            end
            return refused(reason: :invalid_evaluation_record) unless digest(value: record[:binding]) == digest(value: binding)
            return refused(reason: :invalid_evaluation_record) unless digest(value: record[:input_sources]) == digest(value: @sources) && current?

            publish_record(record: record, kind: 'evaluation')
            baseline_result(record: record, path: path).merge(replayed: true)
          end

          def baseline_result(record:, path:)
            stage = record.dig(:evaluation, :stages, :specs)
            assessed = stage.is_a?(Hash) && native_execution_custody?(record: record, kind: 'evaluation') && !record[:counts].nil?
            { success: assessed, status: :baseline_recorded, qualified: false, approved: false,
              assessment_status: if assessed
                                   stage[:passed] ? :passed : :failed
                                 else
                                   :unassessed
                                 end,
              evaluation_id: record[:evaluation_id], artifact: File.basename(path),
              reason: assessed ? :independent_baseline : :missing_execution_evidence }
          end
        end
      end
    end
  end
end
