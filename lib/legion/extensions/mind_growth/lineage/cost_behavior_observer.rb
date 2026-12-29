# frozen_string_literal: true

require 'legion/json/helper'
require 'legion/logging'

module Legion
  module Extensions
    module MindGrowth
      module Lineage
        # Aggregates cost and behavior evidence already present in runtime records.
        # It never invents usage values: absent token usage remains nil.
        class CostBehaviorObserver
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          CALL_READ_LIMIT = 1 << 20

          def summarize(generation_records:)
            generation_records.each_with_object({}) do |(generation_id, records), summary|
              summary[generation_id] = summarize_generation(records)
            end
          end

          def behavior_deltas(generation_records:)
            summaries = summarize(generation_records: generation_records)
            generation_records.keys.each_cons(2).map do |from, to|
              from_behavior = summaries.fetch(from).fetch(:behavior)
              to_behavior = summaries.fetch(to).fetch(:behavior)
              {
                from:            from,
                to:              to,
                counts_delta:    numeric_delta(from_behavior[:counts], to_behavior[:counts]),
                approved_delta:  to_behavior[:approved_records] - from_behavior[:approved_records],
                qualified_delta: to_behavior[:qualified_records] - from_behavior[:qualified_records]
              }
            end
          end

          def trial_usage(root:)
            records = collect_trial_records(root: root)
            accounting = request_accounting(records)
            invocations = invocation_summary(accounting)
            output_limits = records.filter_map { |r| r.dig(:binding, :limits, :output_tokens) }
                                   .select { |v| v.is_a?(Integer) && v.positive? }
            usage = {
              model_invocations: invocations,
              tokens:            token_summary(accounting[:requests].values, invocations[:coverage_complete],
                                               output_token_limit_max: output_limits.max)
            }
            observation = peer_observation(root: root, records: records)
            usage[:comparison] = observation if observation
            usage
          end

          private

          # Report a delivered input separately from any comparison verdict.
          # Neither this view nor a terminal marker can authorize promotion.
          def peer_observation(root:, records:)
            progress = safe_read_json(path: File.join(root, 'successor-b-progress.json'))
            return unless progress in { status: 'unassessed', promotable: false, g0: Hash, g1: Hash }

            arms = %i[g0 g1].map { |role| progress.fetch(role) }
            return unless arms.map { |arm| arm[:request_id] }.uniq.size == 2
            return unless arms.all? do |arm|
              records.any? do |row|
                row.dig(:native_metadata, :request_id) == arm[:request_id] && row.dig(:binding, :input_sha256) == arm[:input_sha256] &&
                  row.dig(:binding, :comparison_execution, :producer_pid) == arm[:producer_pid] &&
                  row.dig(:binding, :comparison_execution, :parent) == progress[:parent] &&
                  row.dig(:binding, :request, :selected_baseline, :selection_id) == progress[:selection_id]
              end
            end

            progress.slice(:status, :reason, :controls_rejection, :input_rejection, :causal_input_change, :promotable)
                    .merge(arms: progress.slice(:g0, :g1).transform_values { |row| row.slice(:status, :reason) })
          end

          def summarize_generation(records)
            normalized = records.map do |record|
              value = normalize(record)
              value[:payload].is_a?(Hash) ? value[:payload] : value
            end
            evaluations = normalized.select { |record| record.key?(:evaluation_id) }
            verifications = normalized.select { |record| record.key?(:verification_id) }
            accounting = request_accounting(normalized)
            invocations = invocation_summary(accounting)
            output_limits = normalized.filter_map { |record| record.dig(:binding, :limits, :output_tokens) }
                                      .select { |value| value.is_a?(Integer) && value.positive? }
            {
              records_total:        normalized.length,
              evaluation_records:   evaluations.length,
              verification_records: verifications.length,
              model_invocations:    invocations,
              tokens:               token_summary(accounting[:requests].values, invocations[:coverage_complete],
                                                  output_token_limit_max: output_limits.max),
              behavior:             behavior_summary(evaluations, verifications)
            }
          end

          def behavior_summary(evaluations, verifications)
            evaluation_counts = aggregate_counts(evaluations.map { |record| record[:counts] })
            baseline_counts = aggregate_counts(
              verifications.map { |record| record.dig(:qualification, :baseline_counts) }
            )
            candidate_counts = aggregate_counts(
              verifications.map { |record| record.dig(:qualification, :candidate_counts) }
            )
            verdicts = verifications.each_with_object(Hash.new(0)) do |record, total|
              verdict_values = [record.dig(:candidate, :verdict), record.dig(:approval, :verdict)].compact
              verdict_values.each { |verdict| total[verdict] += 1 }
            end
            {
              counts:            evaluations.empty? ? candidate_counts : evaluation_counts,
              baseline_counts:   baseline_counts,
              candidate_counts:  candidate_counts,
              review_verdicts:   verdicts,
              qualified_records: verifications.count { |record| record[:qualified] == true },
              approved_records:  verifications.count { |record| record[:approved] == true }
            }
          end

          def aggregate_counts(count_hashes)
            count_hashes.compact.each_with_object({}) do |counts, total|
              counts.each do |key, value|
                total[key] = total.fetch(key, 0) + value if value.is_a?(Numeric)
              end
            end
          end

          def numeric_delta(from, to)
            keys = from.keys | to.keys
            keys.each_with_object({}) do |key, delta|
              left = from.fetch(key, 0)
              right = to.fetch(key, 0)
              delta[key] = right - left if left.is_a?(Numeric) && right.is_a?(Numeric)
            end
          end

          def request_accounting(records)
            accounting = { requests: {}, admissions: {}, responded_calls: {}, unidentified_responses: {} }
            records.each do |record|
              call_id = record[:call_id]
              call_id = nil unless observed_id?(call_id)
              accounting[:admissions][call_id] = true if call_id
              [record[:native_metadata], record[:metadata]].each do |metadata|
                observe_response(metadata, call_id, accounting) if metadata.is_a?(Hash)
              end
              review_metadata = record.dig(:candidate, :stages, :llm_review, :metadata)
              observe_response(review_metadata, nil, accounting) if review_metadata.is_a?(Hash)
            end
            accounting
          end

          def observe_response(metadata, call_id, accounting)
            request_id = metadata[:request_id]
            unless observed_id?(request_id)
              accounting[:unidentified_responses][[call_id, metadata.slice(:request_id, :tokens)]] = true
              return
            end

            accounting[:responded_calls][call_id] = true if call_id
            request = accounting[:requests][request_id] ||= { input: nil, output: nil, total: nil, conflict: false }
            merge_token_usage(request, metadata[:tokens])
          end

          def observed_id?(value)
            value.is_a?(String) && !value.strip.empty?
          end

          def merge_token_usage(request, tokens)
            return if tokens.nil?

            unless tokens.is_a?(Hash)
              request[:conflict] = true
              return
            end

            { input: %i[input input_tokens], output: %i[output output_tokens], total: %i[total total_tokens] }.each do |field, aliases|
              values = aliases.filter_map { |key| tokens[key] if tokens.key?(key) }
              next if values.empty?

              unless values.all? { |value| value.is_a?(Integer) && value >= 0 } && values.uniq.one?
                request[:conflict] = true
                next
              end

              value = values.first
              request[:conflict] = true if !request[field].nil? && request[field] != value
              request[field] = value
            end
          end

          def invocation_summary(accounting)
            unresponded = accounting[:admissions].keys.count { |call_id| !accounting[:responded_calls].key?(call_id) }
            conflicts = accounting[:requests].count { |_request_id, request| request[:conflict] }
            {
              count:                  accounting[:requests].length,
              basis:                  'distinct response-backed native request IDs per generation',
              coverage_complete:      !accounting[:requests].empty? && unresponded.zero? &&
                accounting[:unidentified_responses].empty? && conflicts.zero?,
              unresponded_admissions: unresponded,
              unidentified_responses: accounting[:unidentified_responses].length,
              conflicting_requests:   conflicts
            }
          end

          def token_summary(requests, invocation_coverage, output_token_limit_max:)
            observed = requests.reject { |request| request[:conflict] }
            inputs = observed.filter_map { |request| request[:input] }
            outputs = observed.filter_map { |request| request[:output] }
            totals = observed.filter_map do |request|
              request[:total] || (request[:input] + request[:output] if request[:input] && request[:output])
            end
            complete = invocation_coverage && totals.length == requests.length
            usage = { input: inputs.empty? ? nil : inputs.sum, output: outputs.empty? ? nil : outputs.sum,
                      total: totals.empty? ? nil : totals.sum }.compact
            {
              output_token_limit_max: output_token_limit_max,
              usage_fields:           usage,
              usage_total:            complete ? usage[:total] : nil,
              observed_input_tokens:  usage[:input],
              observed_output_tokens: usage[:output],
              observed_total_tokens:  usage[:total],
              coverage_complete:      complete,
              requests_with_usage:    totals.length,
              requests_without_usage: requests.length - totals.length
            }
          end

          # --- Trial root file scanning ---

          def collect_trial_records(root:)
            records = []
            collect_repair_calls(dir: root, records: records)
            collect_verification_calls(dir: root, records: records)
            each_arm_dir(root: root, prefix: 'comparison-arms') do |arm_dir|
              collect_repair_calls(dir: arm_dir, records: records)
              collect_transfer_calls(dir: arm_dir, records: records)
            end
            each_arm_dir(root: root, prefix: 'confirmation-arms') do |arm_dir|
              collect_transfer_calls(dir: arm_dir, records: records)
            end
            records
          end

          def collect_repair_calls(dir:, records:)
            groups = repair_call_groups(dir: dir)
            groups.each_value do |group|
              source = group.dig(:proposal, :native_metadata).is_a?(Hash) ? group[:proposal] : group[:receipt]
              metadata = source&.fetch(:native_metadata, nil)
              call_id = group.dig(:admission, :call_id)

              if metadata.is_a?(Hash)
                records << { native_metadata: metadata, call_id: call_id, binding: source[:binding] }
              elsif call_id
                records << { call_id: call_id }
              end
            end
          end

          def repair_call_groups(dir:)
            groups = {}
            each_named_file(dir: dir, prefix: 'repair-', suffix: '.json') do |path, name|
              if name.start_with?('repair-attempt-')
                id = name.delete_prefix('repair-attempt-').delete_suffix('.json')
                next unless id.match?(/\A[a-f0-9]+\z/)

                (groups[id] ||= {})[:admission] = safe_read_json(path: path)
              elsif name.start_with?('repair-receipt-')
                id = name.delete_prefix('repair-receipt-').delete_suffix('.json')
                next unless id.match?(/\A[a-f0-9]+\z/)

                (groups[id] ||= {})[:receipt] = safe_read_json(path: path)
              else
                id = name.delete_prefix('repair-').delete_suffix('.json')
                next unless id.match?(/\A[a-f0-9]+\z/)

                (groups[id] ||= {})[:proposal] = safe_read_json(path: path)
              end
            end
            groups
          end

          def collect_transfer_calls(dir:, records:)
            files = Dir.children(dir).grep(/\Atransfer-(?:invocation|attempt)-[0-9a-f]+\.json\z/)
            return if files.empty?

            store = comparison_store_reader(dir: dir)
            unless store
              records << { metadata: {} }
              return
            end

            files.sort.each do |name|
              payload = store_read_payload(store: store, name: name)
              records << if name.start_with?('transfer-attempt-') && payload && observed_id?(payload[:call_id])
                           { call_id: payload[:call_id] }
                         elsif payload && payload[:metadata].is_a?(Hash)
                           { metadata: payload[:metadata], call_id: payload[:call_id] }
                         else
                           { metadata: {} }
                         end
            end
          end

          def collect_verification_calls(dir:, records:)
            each_named_file(dir: dir, prefix: 'verification-record-', suffix: '.json') do |path, _name|
              record = safe_read_json(path: path)
              next unless record.is_a?(Hash)

              review_metadata = record.dig(:candidate, :stages, :llm_review, :metadata)
              records << { candidate: record[:candidate], binding: record[:binding] } if review_metadata.is_a?(Hash)
            end
          end

          def each_arm_dir(root:, prefix:)
            parent = File.join(root, prefix)
            return unless File.directory?(parent) && !File.symlink?(parent)

            Dir.children(parent).sort.each do |name|
              next unless name.match?(/\A[a-zA-Z0-9][\w.-]*\z/)

              path = File.join(parent, name)
              next unless File.directory?(path) && !File.symlink?(path)
              next unless File.realpath(path) == path

              yield path
            end
          end

          def each_named_file(dir:, prefix:, suffix:)
            return unless File.directory?(dir)

            Dir.children(dir).sort.each do |name|
              next unless name.start_with?(prefix) && name.end_with?(suffix)

              path = File.join(dir, name)
              yield(path, name)
            end
          end

          def safe_read_json(path:)
            return unless File.file?(path) && !File.symlink?(path)
            return unless File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              stat = file.stat
              next unless stat.file? && stat.nlink == 1

              bytes = file.read(CALL_READ_LIMIT + 1)
              next unless bytes && bytes.bytesize <= CALL_READ_LIMIT

              json_load(bytes)
            end
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :debug, operation: :read_trial_record)
            nil
          end

          def comparison_store_reader(dir:)
            require 'legion/extensions/eval/helpers/comparison_store'
            Legion::Extensions::Eval::Helpers::ComparisonStore.read_only(root: dir)
          rescue Legion::Extensions::Eval::Helpers::CheckComparisonError => e
            handle_exception(e, level: :debug, operation: :open_comparison_store)
            nil
          rescue LoadError => e
            handle_exception(e, level: :debug, operation: :load_comparison_store)
            nil
          end

          def store_read_payload(store:, name:)
            result = store.read(name: name)
            result[:payload] if result.is_a?(Hash)
          rescue Legion::Extensions::Eval::Helpers::CheckComparisonError => e
            handle_exception(e, level: :debug, operation: :read_comparison_record)
            nil
          end

          def normalize(value)
            case value
            when Hash
              value.each_with_object({}) { |(key, child), result| result[key.to_sym] = normalize(child) }
            when Array
              value.map { |child| normalize(child) }
            else
              value
            end
          end
        end
      end
    end
  end
end
