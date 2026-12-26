# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Lineage
        # Aggregates cost and behavior evidence already present in runtime records.
        # It never invents usage values: absent token usage remains nil.
        class CostBehaviorObserver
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

          private

          def summarize_generation(records)
            normalized = records.map { |record| normalize(record) }
            evaluations = normalized.select { |record| record.key?(:evaluation_id) }
            verifications = normalized.select { |record| record.key?(:verification_id) }
            token_fields = normalized.each_with_object({}) do |record, found|
              collect_token_fields(record, found)
            end
            usage = token_fields.reject { |path, _value| path.include?('.limits.') }
            output_limits = token_fields.filter_map do |path, value|
              value if path.end_with?('.limits.output_tokens') && value.is_a?(Numeric)
            end

            usage_total = usage.values.sum if usage.values.all?(Numeric) && !usage.empty?
            {
              records_total:        normalized.length,
              evaluation_records:   evaluations.length,
              verification_records: verifications.length,
              model_invocations:    {
                count: normalized.count { |record| record[:candidate].is_a?(Hash) },
                basis: 'one per record whose payload contains a candidate block (model-generated repair output)'
              },
              tokens:               {
                output_token_limit_max: output_limits.max,
                usage_fields:           usage,
                usage_total:            usage_total
              },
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

          def collect_token_fields(value, found, path = '')
            case value
            when Hash
              value.each do |key, child|
                child_path = path.empty? ? key.to_s : "#{path}.#{key}"
                found[child_path] = child if key.to_s.match?(/token/i) && child.is_a?(Numeric)
                collect_token_fields(child, found, child_path)
              end
            when Array
              value.each_with_index do |child, index|
                collect_token_fields(child, found, "#{path}[#{index}]")
              end
            end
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
