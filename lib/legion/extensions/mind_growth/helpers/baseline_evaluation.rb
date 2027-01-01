# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/native_baseline_snapshot'
require 'legion/extensions/mind_growth/helpers/transfer_worker'
require 'legion/extensions/mind_growth/helpers/artifact_source'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module BaselineEvaluation
          def prepared_baseline_source(source_contract:, artifacts:, **)
            Legion::Extensions::MindGrowth::Helpers::ArtifactSource.resolve(source_contract: source_contract, artifacts: artifacts)
          end

          private

          def baseline_seed?
            @request[:mode] == 'baseline' && @candidate.nil?
          end

          def canonical_baseline_request?(request:)
            request.is_a?(Hash) && request[:mode] == 'baseline' && request[:source_layout] == 'canonical'
          end

          def prepare_baseline_snapshot
            @baseline_snapshot = @baseline_snapshot_metadata = @verification_dependencies = nil
            @selected_baseline = nil
            @selected_dependency_sources = nil
            return { success: true } unless canonical_baseline_request?(request: @request)
            # Canonical staging is an optional Eval 0.3.33 capability.
            return refused(reason: :canonical_evaluator_unavailable) unless defined?(Legion::Extensions::Eval::Helpers::SourceSnapshot)
            return refused(reason: :invalid_canonical_scope) unless @sources.keys == [@request[:path]]

            if @request.key?(:verification_dependencies_path)
              @verification_dependencies = pinned(path: @request[:verification_dependencies_path], expected: @request[:verification_dependencies_sha256])
              return refused(reason: :invalid_verification_dependencies) unless @verification_dependencies
            end

            dependencies = baseline_dependency_sources
            return refused(reason: :invalid_verification_dependencies) unless dependencies

            approved = @scope[:files].find { |entry| entry[:path] == @request[:path] }.fetch(:sha256)
            snapshot = Legion::Extensions::MindGrowth::Helpers::NativeBaselineSnapshot.new.build(
              request: @request, target: @request[:path], target_bytes: @sources.fetch(@request[:path]), target_sha256: approved,
              readonly_sources: dependencies, setup: { source: @prelude, sha256: @request[:prelude_sha256] }
            )
            return refused(reason: :invalid_canonical_snapshot) unless snapshot

            @baseline_snapshot = snapshot.slice(:target_path, :readonly_sources, :setup)
            execution_sources = @sources.merge(dependencies.transform_values { |entry| entry[:source] })
            selection = prepare_selected_baseline(execution_sources: execution_sources)
            return selection unless selection[:success]

            @baseline_snapshot_metadata = snapshot.slice(:target_path, :raw_target_sha256, :raw_target_bytes).merge(
              source_digests: source_digests(sources: execution_sources), setup_sha256: @request[:prelude_sha256]
            )
            { success: true }
          end

          def baseline_dependency_sources
            if @request.key?(:selected_baseline) && !@request.key?(:verification_dependencies_path)
              return @selected_dependency_sources ||= selected_dependency_sources
            end

            document = json_load(@verification_dependencies)
            return unless document in { schema_version: 1, readonly_sources: Array, **nil }

            rows = document[:readonly_sources]
            return unless rows.size + @sources.size <= @limits[:max_files]
            return unless rows.all? { |row| row in { path: String, source: String, sha256: String, **nil } }
            return unless rows.map { |row| row[:path] }.uniq.size == rows.size
            return if rows.sum { |row| row[:source].bytesize } + @sources.values.sum(&:bytesize) > @limits[:input_bytes]

            rows.to_h { |row| [row[:path], row.slice(:source, :sha256)] }
          end

          def baseline_binding
            path = Legion::Extensions::Eval::Helpers::SpecRunner.instance_method(:run).source_location.first
            checksum = Digest::SHA256.file(path).hexdigest
            @watched[path] = checksum
            binding = { request: @request, scope: @scope, runner_scope_sha256: Digest::SHA256.hexdigest(@runner_scope),
              source_digests: source_digests(sources: @sources), policy: @policy, limits: @limits, repair: @repair_policy,
              verifier: { name: 'Legion::Extensions::Eval::Client#evaluate_behavior', source_sha256: Digest::SHA256.file(__FILE__).hexdigest,
                          runner: { path: path, sha256: checksum } } }
            return binding unless canonical_baseline_request?(request: @request)

            helper = Legion::Extensions::Eval::Helpers::SourceSnapshot.instance_method(:stage).source_location.first
            @watched[helper] = Digest::SHA256.file(helper).hexdigest
            binding[:verifier][:source_snapshot] = { path: helper, sha256: @watched[helper] }
            binding[:selected_baseline] = @selected_baseline if @request.key?(:selected_baseline)
            binding.merge(source_snapshot: @baseline_snapshot_metadata)
          end

          def assess_baseline(path:, binding:)
            return refused(reason: :stale_verification) unless current?

            evaluator = baseline_evaluator
            return refused(reason: :behavioral_evaluator_unavailable) unless evaluator.respond_to?(:evaluate_behavior)

            source = @sources.fetch(@request[:path])
            code = canonical_baseline_request?(request: @request) ? source : "#{@prelude}\n#{source}"
            evaluation = evaluator.evaluate_behavior(code: code, spec_code: @spec)
            return refused(reason: :stale_verification) unless current?

            record = { binding: binding, classification: 'independent_baseline', input_sources: @sources,
                       evaluation: evaluation, counts: suite_counts(stage: evaluation.dig(:stages, :specs)) }
            if @request.key?(:selected_baseline) && !selected_record_custody?(record: record, kind: 'evaluation', current: true)
              return refused(reason: :invalid_selected_baseline)
            end

            record[:evaluation_id] = digest(value: record)
            File.open(path, 'wx', 0o600) { |file| file.write(json_dump(record)) }
            publish_record(record: record, kind: 'evaluation')
            baseline_result(record: record, path: path).merge(replayed: false)
          end

          def baseline_evaluator
            return spec_evaluator unless canonical_baseline_request?(request: @request)

            spec_evaluator(source_snapshot: @baseline_snapshot)
          end

          def spec_evaluator(source_snapshot: nil, measured_review_context: false)
            if source_snapshot
              source_snapshot = source_snapshot.merge(
                child_settings: { extensions: { mind_growth: { local_adoption: { enabled: false } } } }
              )
            end
            feature_set = settings.dig(:local_adoption, :feature_set)
            if source_snapshot
              contract_version = Legion::Extensions::MindGrowth::Helpers::TransferWorker.contract_version_for_feature_set(feature_set: feature_set)
            end
            runner = if contract_version == :codegen_sibling_v1
                       Legion::Extensions::Eval::Helpers::SpecRunner.for_inert_snapshot(source_snapshot: source_snapshot)
                     else
                       Legion::Extensions::Eval::Helpers::SpecRunner.new(evidence: true, source_snapshot: source_snapshot)
                     end
            Legion::Extensions::Eval::Client.new(spec_runner: runner, measured_review_context: measured_review_context)
          end

          def preview_baseline(binding:)
            path = File.join(@root, "evaluation-#{digest(value: binding)}.json")
            restore_baseline(path: path, binding: binding, publish: false)
          end

          def restore_baseline(path:, binding:, publish: true)
            bytes = read(path: path, limit: @limits[:input_bytes] * 8)
            return refused(reason: :invalid_evaluation_record) unless bytes

            record = json_load(bytes)
            unless record.is_a?(Hash) && record[:evaluation_id] == digest(value: record.except(:evaluation_id))
              return refused(reason: :invalid_evaluation_record)
            end
            return refused(reason: :invalid_evaluation_record) unless digest(value: record[:binding]) == digest(value: binding)
            return refused(reason: :invalid_evaluation_record) unless digest(value: record[:input_sources]) == digest(value: @sources) && current?

            if publish
              publish_record(record: record, kind: 'evaluation')
            else
              archived = read(path: File.join(@root, "evaluation-record-#{record[:evaluation_id]}.json"), limit: @limits[:input_bytes] * 8)
              return refused(reason: :missing_immutable_baseline) unless archived == bytes
            end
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
