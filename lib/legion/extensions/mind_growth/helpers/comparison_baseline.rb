# frozen_string_literal: true

require 'digest/sha2'

require 'legion/extensions/eval'
require 'legion/extensions/eval/helpers/check_vector_evaluation'
require 'legion/extensions/eval/helpers/comparison_store'
require 'legion/extensions/mind_growth/helpers/check_comparison_attempt'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Native baseline for one frozen C case. The authenticated B evaluation is
        # retained as the common parent/pin source; each case supplies its own
        # broken public source and sealed verifier documents.
        class ComparisonBaseline
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          FILES = %i[source_file scope_file spec_file prelude_file mapping_file control_file sealed_data_file].freeze
          CASE_FIELDS = %i[case_id method owner source_path] + FILES
          ERRORS = [Legion::Extensions::Eval::Helpers::CheckComparisonError, Legion::JSON::ParseError, IOError,
                    SystemCallError].freeze

          def initialize(root:, parent:)
            @root = File.realpath(root)
            @parent = json_load(json_dump(parent))
            @attempt = Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new
            @limits = Legion::Extensions::Eval.settings[:comparison]
            @store_class = Legion::Extensions::Eval::Helpers::ComparisonStore
          end

          def prepare(control:)
            @native_failure = nil
            return held.merge(stage: :control) unless valid_control?(control: control)

            control = json_load(json_dump(control))
            parent = authenticated_parent
            return held.merge(stage: :parent) unless parent

            documents = documents(control: control)
            return held.merge(stage: :documents) unless documents

            key = slot(case_id: control[:case_id])
            store = @store_class.new(root: store_root, bytes: @limits[:record_bytes])
            record = store.synchronize { store.read(name: "baseline-#{key}.json") }
            record ||= measure(store: store, key: key, control: control, documents: documents)
            return held.merge(stage: :execution, native_evaluation: @native_failure) unless record

            reference = { kind: 'comparison_baseline', id: record[:id], case_id: control[:case_id], parent: @parent.dup }
            proof = restore(reference: reference, control: control)
            return held.merge(stage: :restore) unless proof

            proof.slice(:prior_positive_check_ids, :raw_source_sha256, :reset_sha256, :common_pins)
                 .merge(success: true, reference: reference)
          rescue *ERRORS => e
            handle_exception(e, level: :warn, operation: :prepare_comparison_baseline)
            held
          end

          def read(reference:, control: nil)
            return unless reference in { kind: 'comparison_baseline', id: String, case_id: String, parent: ^@parent, **nil }

            restore(reference: reference, control: control)&.except(:prior_positive_check_ids)
          rescue *ERRORS => e
            handle_exception(e, level: :warn, operation: :read_comparison_baseline)
            nil
          end

          private

          def authenticated_parent
            @attempt.authenticated_parent(reference: @parent)
          end

          def valid_control?(control:)
            control.is_a?(Hash) && control.keys.sort_by(&:to_s) == CASE_FIELDS.sort_by(&:to_s) &&
              control[:case_id].is_a?(String) && control[:case_id].match?(/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z/) &&
              %i[method owner source_path].all? { |key| control[key].is_a?(String) && !control[key].empty? } &&
              FILES.all? { |key| file_reference?(reference: control[key]) }
          end

          def file_reference?(reference:)
            reference.is_a?(Hash) && reference.keys.sort == %i[path sha256] &&
              absolute_path?(path: reference[:path]) && checksum?(reference[:sha256])
          end

          def absolute_path?(path:)
            path.is_a?(String) && path.start_with?('/') && !path.include?("\0") &&
              File.realpath(path) == path
          rescue SystemCallError => e
            handle_exception(e, level: :warn, operation: :check_comparison_control_path)
            false
          end

          def documents(control:)
            files = FILES.to_h { |key| [key, read_control_file(reference: control[key])] }
            return unless files.values.all?(String)

            source = files[:source_file]
            scope = json_load(files[:scope_file])
            mapping = json_load(files[:mapping_file])
            control_doc = json_load(files[:control_file])
            return unless scope.is_a?(Hash) && mapping.is_a?(Hash) && control_doc.is_a?(Hash)
            return unless scope[:objective].is_a?(String) && !scope[:objective].strip.empty?
            return unless mapping.keys == [:required_checks] && mapping[:required_checks].is_a?(Array) &&
                          !mapping[:required_checks].empty?
            return unless control_doc == { required_examples: mapping[:required_checks].size }
            return unless scope_source_sha256(scope: scope) == sha(source)

            { source: source, scope: scope, prelude: files[:prelude_file], spec_code: files[:spec_file],
              mapping: mapping[:required_checks], spec_sha256: sha(files[:spec_file]), source_sha256: sha(source) }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_comparison_documents)
            nil
          end

          def scope_source_sha256(scope:)
            return scope[:source_sha256] if checksum?(scope[:source_sha256])

            scope.dig(:files, 0, :sha256)
          end

          def read_control_file(reference:)
            path = reference[:path]
            return unless File.file?(path) && File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              next unless file.stat.file? && file.stat.nlink == 1

              bytes = file.binmode.read(@limits[:input_bytes] + 1)
              bytes if bytes && bytes.bytesize <= @limits[:input_bytes] && sha(bytes) == reference[:sha256]
            end
          end

          def measure(store:, key:, control:, documents:)
            reservation = "attempt-#{key}.json"
            binding = { parent: @parent, control: control, source_sha256: documents[:source_sha256] }
            claim = store.synchronize do
              next if store.exists?(name: reservation)

              store.write(name: reservation, payload: binding)
            end
            return unless claim

            result = vector(control: control).evaluate(source: documents[:source], prelude: documents[:prelude],
                                                       spec_code: documents[:spec_code], mapping: documents[:mapping],
                                                       spec_sha256: documents[:spec_sha256],
                                                       input_bytes: @limits[:input_bytes])
            @native_failure = result unless result[:assessment_status] == 'assessed'
            return unless result[:assessment_status] == 'assessed' && result[:raw_source_sha256] == documents[:source_sha256]

            payload = { input_digest: claim[:id], native_evaluation_json: result[:native_evaluation_json],
                        source: documents[:source], scope: documents[:scope], path: control[:source_path] }
            store.synchronize { store.write(name: "baseline-#{key}.json", payload: payload) }
          end

          def restore(reference:, control:)
            parent = authenticated_parent
            return unless parent

            context = restore_context(reference: reference, control: control)
            return unless context

            assessment = restore_assessment(context: context)
            return unless assessment

            restore_projection(context: context, assessment: assessment, parent: parent)
          end

          def restore_context(reference:, control:)
            store = @store_class.read_only(root: store_root, bytes: @limits[:record_bytes])
            key = slot(case_id: reference[:case_id])
            record = store.read(name: "baseline-#{key}.json")
            return unless record && record[:id] == reference[:id]

            claim = store.read(name: "attempt-#{key}.json")
            return unless claim

            binding = claim[:payload]
            original = binding[:control]
            return unless claim[:id] == record[:payload][:input_digest] && valid_control?(control: original)
            return unless original[:case_id] == reference[:case_id] && binding[:parent] == @parent
            return unless control.nil? || control == original

            docs = documents(control: original)
            return unless docs && binding[:source_sha256] == docs[:source_sha256]

            { binding: binding, control: original, documents: docs, record: record }
          end

          def restore_assessment(context:)
            documents = context[:documents]
            execution = json_load(context[:record][:payload][:native_evaluation_json])
            assessment = vector(control: context[:control]).validate_execution(
              execution: execution, mapping: documents[:mapping], spec_sha256: documents[:spec_sha256],
              code_sha256: sha("#{documents[:prelude]}\n#{documents[:source]}")
            )
            return unless assessment[:assessment_status] == 'assessed'

            { execution: execution, checks: assessment[:checks] }
          end

          def restore_projection(context:, assessment:, parent:)
            record = context[:record]
            binding = context[:binding]
            original = context[:control]
            positives = assessment[:checks].filter_map { |row| row[:id] if row[:status] == 'passed' }.sort
            failures = assessment[:checks].filter_map { |row| row[:id] unless row[:status] == 'passed' }.sort
            { id: record[:id], case_id: original[:case_id], record_sha256: record[:record_sha256],
              execution: assessment[:execution], source: record[:payload][:source], path: record[:payload][:path],
              scope: record[:payload][:scope], contract: original.slice(:method, :owner, :source_path),
              counts: assessment[:execution].dig(:stages, :specs, :evidence, :counts),
              raw_source_sha256: binding[:source_sha256], reset_sha256: @attempt.reset_sha256(parent: parent),
              common_pins: @attempt.common_pins(parent: parent), prior_positive_check_ids: positives,
              retained_checks: positives, failed_checks: failures }
          end

          def vector(control:)
            runner = Legion::Extensions::Eval::Helpers::SpecRunner.for_batch_verifier(
              sealed_data: control.fetch(:sealed_data_file)
            )
            evaluator = Legion::Extensions::Eval::Client.new(spec_runner: runner)
            Legion::Extensions::Eval::Helpers::CheckVectorEvaluation.new(evaluator: evaluator)
          end

          def store_root = File.join(@root, 'comparison-baselines')
          def slot(case_id:) = @attempt.digest({ parent: @parent, case_id: case_id })
          def sha(bytes) = Digest::SHA256.hexdigest(bytes)
          def checksum?(value) = value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
          def held = { success: false, status: :held, reason: :comparison_baseline_unavailable }
        end
      end
    end
  end
end
