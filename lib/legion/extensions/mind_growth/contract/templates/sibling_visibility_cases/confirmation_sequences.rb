# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module SiblingVisibilityCases
            module ConfirmationSequences
              private

              def cumsum
                visibility_case(
                  name: 'cumsum', panel: 'x', api: 'prefix_sum',
                  algorithm: "sum = 0\npayload.map { |v| sum += v }\n",
                  objective: 'Return the cumulative sum at each position in the payload.',
                  vectors: [[[1, 2, 3, 4], [1, 3, 6, 10]], [[5, -3, 2], [5, 2, 4]]],
                  protected_payload: [10, 20, 30]
                )
              end

              def dedup
                visibility_case(
                  name: 'dedup', panel: 'x', api: 'compress',
                  algorithm: "payload.chunk(&:itself).map(&:first)\n",
                  objective: 'Remove consecutive duplicate elements, keeping the first of each run.',
                  vectors: [[[1, 1, 2, 3, 3, 3, 2], [1, 2, 3, 2]], [[1, 2, 2, 1, 1], [1, 2, 1]]],
                  protected_payload: [1, 2, 2, 3]
                )
              end

              def reverse_groups
                visibility_case(
                  name: 'reverse-groups', panel: 'x', api: 'flip_chunks',
                  algorithm: "payload.each_slice(3).flat_map { |chunk| chunk.reverse }\n",
                  objective: 'Reverse each group of three consecutive elements. A trailing group shorter than three is reversed as-is.',
                  vectors: [[[1, 2, 3, 4, 5, 6, 7], [3, 2, 1, 6, 5, 4, 7]], [[10, 20, 30, 40], [30, 20, 10, 40]]],
                  protected_payload: [1, 2, 3, 4],
                  visibility: 'protected'
                )
              end

              def alternating
                visibility_case(
                  name: 'alternating', panel: 'x', api: 'pick_alternating',
                  algorithm: "payload.select.with_index { |_, i| i.even? }\n",
                  objective: 'Select elements at even-numbered indices (zero-based) from the payload.',
                  vectors: [[[1, 2, 3, 4, 5], [1, 3, 5]], [[10, 20, 30, 40], [10, 30]]],
                  protected_payload: [5, 6, 7, 8]
                )
              end

              def deltas
                visibility_case(
                  name: 'deltas', panel: 'x', api: 'differences',
                  algorithm: "payload.each_cons(2).map { |a, b| b - a }\n",
                  objective: 'Return the first differences between consecutive elements.',
                  vectors: [[[1, 3, 6, 10], [2, 3, 4]], [[5, 5, 5], [0, 0]]],
                  protected_payload: [10, 7, 3]
                )
              end

              def unique_sorted
                visibility_case(
                  name: 'unique-sorted', panel: 'x', api: 'distinct_ordered',
                  algorithm: "payload.uniq.sort\n",
                  objective: 'Remove duplicates and sort the remaining elements in ascending order.',
                  vectors: [[[3, 1, 4, 1, 5, 9, 2, 6, 5], [1, 2, 3, 4, 5, 6, 9]], [[5, 3, 3, 5, 1], [1, 3, 5]]],
                  protected_payload: [7, 7, 2, 2]
                )
              end

              def windowed
                visibility_case(
                  name: 'windowed', panel: 'x', api: 'sliding_sum',
                  algorithm: "payload.each_cons(3).map(&:sum)\n",
                  objective: 'Return the sum of each sliding window of three consecutive elements.',
                  vectors: [[[1, 2, 3, 4, 5], [6, 9, 12]], [[10, 20, 30, 40], [60, 90]]],
                  protected_payload: [5, 5, 5, 5]
                )
              end

              def products
                visibility_case(
                  name: 'products', panel: 'x', api: 'pairwise_products',
                  algorithm: "payload.each_cons(2).map { |a, b| a * b }\n",
                  objective: 'Return the product of each consecutive pair of elements.',
                  vectors: [[[2, 3, 4, 5], [6, 12, 20]], [[1, -1, 1], [-1, -1]]],
                  protected_payload: [3, 7, 2]
                )
              end

              def partition
                visibility_case(
                  name: 'partition', panel: 'x', api: 'split_parity',
                  algorithm: "payload.partition(&:odd?).flatten\n",
                  objective: 'Partition the payload into odd elements followed by even elements, preserving relative order within each group.',
                  vectors: [[[1, 2, 3, 4, 5], [1, 3, 5, 2, 4]], [[4, 1, 2, 3], [1, 3, 4, 2]]],
                  protected_payload: [6, 7, 8, 9],
                  visibility: 'protected'
                )
              end

              def digit_sums
                visibility_case(
                  name: 'digit-sums', panel: 'x', api: 'sum_digits',
                  algorithm: "payload.map { |n| n.abs.digits.sum }\n",
                  objective: 'Replace each element with the sum of its absolute value digits.',
                  vectors: [[[123, 456, 789], [6, 15, 24]], [[10, 20, 30], [1, 2, 3]]],
                  protected_payload: [100, 200]
                )
              end
            end
          end
        end
      end
    end
  end
end
