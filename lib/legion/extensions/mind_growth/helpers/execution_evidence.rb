# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/execution_record_custody'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Typed, read-only custody of native execution records. A baseline
        # evaluation is never presented as a historical candidate or admission.
        module ExecutionEvidence
          def execution_evidence(kind:, id:, **)
            return unless %w[verification evaluation].include?(kind) && checksum?(value: id)

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return unless workspace[:success]

            prior_limits = @limits
            @limits = settings[:canary_limits].dup
            bytes = read(path: File.join(workspace[:path], "#{kind}-record-#{id}.json"), limit: @limits[:input_bytes] * 8)
            return unless bytes

            record = json_load(bytes)
            key = :"#{kind}_id"
            return unless record.is_a?(Hash) && record[key] == id && digest(value: record.except(key)) == id
            return unless execution_source_binding?(record: record, kind: kind)

            project_execution(record: record, kind: kind, id: id, bytes: bytes)
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_execution_evidence)
            nil
          ensure
            @limits = prior_limits if defined?(prior_limits)
          end

          private

          def execution_source_binding?(record:, kind:)
            binding = record[:binding]
            return false unless binding.is_a?(Hash) && valid_request?(request: binding[:request])
            return false unless consumed_inputs?(binding: binding)

            if kind == 'verification'
              return false unless consumed_source_binding?(record: record)
              return true unless %w[behavioral_revision model_generated_repair].include?(record[:classification])

              consumed_repair_chain?(record: record) && native_execution_custody?(record: record, kind: kind)
            else
              record[:classification] == 'independent_baseline' && record[:input_sources].is_a?(Hash) &&
                record[:input_sources].values.all?(String) &&
                digest(value: source_digests(sources: record[:input_sources])) == digest(value: binding[:source_digests])
            end
          end

          def project_execution(record:, kind:, id:, bytes:)
            execution = kind == 'evaluation' ? record[:evaluation] : record[:candidate]
            return unless execution.is_a?(Hash)

            stage = execution.dig(:stages, :specs)
            counts = suite_counts(stage: stage)
            return unless counts && counts[:examples].positive? && stage.is_a?(Hash)
            return unless stage[:passed] == true ? stage[:exit_code].zero? : stage[:passed] == false && stage[:exit_code] == 1
            return if kind == 'evaluation' && !native_execution_custody?(record: record, kind: kind)

            projection = { kind: kind, id: id, record_sha256: Digest::SHA256.hexdigest(bytes),
              sources: kind == 'evaluation' ? record[:input_sources] : record[:candidate_sources], execution: execution, counts: counts,
              request: record[:binding][:request], scope: record[:binding][:scope], limits: record[:binding][:limits],
              repair: record[:binding][:repair], runner_sha256: record.dig(:binding, :verifier, :runner, :sha256),
              approved: execution[:passed] == true && execution[:verdict] == 'approve',
              classification: record[:classification] }
            projection[:review_policy] = record[:binding][:policy] if canonical_baseline_request?(request: record[:binding][:request])
            projection[:selected_baseline] = record[:binding][:selected_baseline] if record[:binding].key?(:selected_baseline)
            projection
          end

          def native_execution_custody?(record:, kind:, current: false)
            request = record.dig(:binding, :request)
            runner = record.dig(:binding, :verifier, :runner)
            return false unless request.is_a?(Hash) && runner in { path: String, sha256: String }

            paths = request.values_at(:prelude_path, :spec_path, :suite_path) + [runner[:path]]
            return false unless paths.all?(String)

            prelude, spec, mapping, runner_bytes = paths.map { |path| read(path: path, limit: @limits[:input_bytes]) }
            return false unless prelude && spec && mapping && runner_bytes

            snapshot_inputs = canonical_custody_inputs(record: record, request: request)
            return false unless snapshot_inputs

            valid = Legion::Extensions::MindGrowth::Helpers::ExecutionRecordCustody.new.valid?(
              record: record, kind: kind, prelude: prelude, spec: spec, mapping: mapping,
              runner_sha256: Digest::SHA256.hexdigest(runner_bytes), **snapshot_inputs
            )
            valid && selected_record_custody?(record: record, kind: kind, current: current)
          end

          def canonical_custody_inputs(record:, request:)
            return {} unless canonical_baseline_request?(request: request)

            helper = record.dig(:binding, :verifier, :source_snapshot)
            return unless helper in { path: String, sha256: String, **nil }

            dependencies = (read(path: request[:verification_dependencies_path], limit: @limits[:input_bytes]) if request.key?(:verification_dependencies_path))
            helper_bytes = read(path: helper[:path], limit: @limits[:input_bytes])
            deployment_source = read(path: File.join(request[:source_root], request[:path]), limit: @limits[:input_bytes])
            return unless helper_bytes && deployment_source
            return if request.key?(:verification_dependencies_path) && !dependencies

            snapshot = selected_baseline_snapshot(request: request, current: false)
            return if request.key?(:selected_baseline) && !snapshot

            { verification_dependencies: dependencies, snapshot_helper_sha256: Digest::SHA256.hexdigest(helper_bytes),
              deployment_source: deployment_source, selected_snapshot: snapshot }
          end
        end
      end
    end
  end
end
