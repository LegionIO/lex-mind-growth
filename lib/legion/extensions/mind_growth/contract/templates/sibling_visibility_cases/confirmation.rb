# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module SiblingVisibilityCases
            module Confirmation
              private

              def rotation
                visibility_case(
                  name: 'rotation', panel: 'x', api: 'spin',
                  algorithm: "return payload.dup if payload.empty?\nk = payload.first.abs % payload.size\n" \
                             "payload.drop(k) + payload.take(k)\n",
                  objective: 'Rotate the payload left by the absolute value of its first element modulo its length.',
                  vectors: [[[2, 10, 20, 30, 40], [20, 30, 40, 2, 10]], [[1, 5, 6], [5, 6, 1]]],
                  protected_payload: [3, 1, 4, 1, 5]
                )
              end

              def primes
                visibility_case(
                  name: 'primes', panel: 'x', api: 'sieve',
                  algorithm: "payload.select { |n| n > 1 && (2..).take_while { |d| d * d <= n }.none? { |d| (n % d).zero? } }\n",
                  objective: 'Filter the payload to only prime numbers, preserving order.',
                  vectors: [[[1, 2, 3, 4, 5, 6, 7], [2, 3, 5, 7]], [[2, 4, 6, 8, 10], [2]]],
                  protected_payload: [4, 6, 8, 9]
                )
              end

              def leap_years
                visibility_case(
                  name: 'leap-years', panel: 'x', api: 'filter_leaps',
                  algorithm: "payload.select { |y| (y % 4).zero? && (!(y % 100).zero? || (y % 400).zero?) }\n",
                  objective: 'Filter the payload to only leap years using the Gregorian calendar rule.',
                  vectors: [[[1900, 2000, 2024, 2023], [2000, 2024]], [[1800, 2000, 2100], [2000]]],
                  protected_payload: [2100, 2200]
                )
              end

              def insertion
                visibility_case(
                  name: 'insertion', panel: 'x', api: 'arrange',
                  algorithm: "payload.sort\n",
                  objective: 'Sort the payload in ascending order.',
                  vectors: [[[5, 3, 1, 4, 2], [1, 2, 3, 4, 5]], [[9, 7, 8], [7, 8, 9]]],
                  protected_payload: [6, 3, 9]
                )
              end

              def transitions
                visibility_case(
                  name: 'transitions', panel: 'x', api: 'boundaries',
                  algorithm: "(0...payload.size - 1).select { |i| payload[i] != payload[i + 1] }\n",
                  objective: 'Return the indices where adjacent elements differ.',
                  vectors: [[[1, 1, 2, 2, 3], [1, 3]], [[3, 3, 1, 1, 3], [1, 3]]],
                  protected_payload: [1, 2, 1, 2]
                )
              end

              def prefix_max
                visibility_case(
                  name: 'prefix-max', panel: 'x', api: 'running_max',
                  algorithm: "payload.each_with_object([]) { |v, r| r << (r.empty? ? v : [r.last, v].max) }\n",
                  objective: 'Return the running maximum at each position in the payload.',
                  vectors: [[[3, 1, 4, 1, 5], [3, 3, 4, 4, 5]], [[5, 4, 3], [5, 5, 5]]],
                  protected_payload: [2, 8, 3]
                )
              end

              def valleys
                visibility_case(
                  name: 'valleys', panel: 'x', api: 'find_lows',
                  algorithm: "(1...payload.size - 1).select { |i| payload[i] < payload[i - 1] && payload[i] < payload[i + 1] }\n",
                  objective: 'Return the indices of strict local minima (each element less than both neighbours, excluding edges).',
                  vectors: [[[5, 1, 5, 1, 5], [1, 3]], [[3, 2, 1, 2, 3], [2]]],
                  protected_payload: [1, 5, 1, 5, 1],
                  visibility: 'protected'
                )
              end

              def pairwise
                visibility_case(
                  name: 'pairwise', panel: 'x', api: 'pair_max',
                  algorithm: "payload.each_slice(2).map(&:max)\n",
                  objective: 'Return the maximum of each consecutive pair. A trailing single element is kept as-is.',
                  vectors: [[[1, 5, 3, 2, 7, 4], [5, 3, 7]], [[10, 20, 30], [20, 30]]],
                  protected_payload: [4, 8, 2, 6]
                )
              end

              def evens
                visibility_case(
                  name: 'evens', panel: 'x', api: 'select_even',
                  algorithm: "payload.select(&:even?)\n",
                  objective: 'Filter the payload to only even integers, preserving order.',
                  vectors: [[[1, 2, 3, 4, 5, 6], [2, 4, 6]], [[7, 8, 9], [8]]],
                  protected_payload: [11, 13, 15]
                )
              end

              def squares
                visibility_case(
                  name: 'squares', panel: 'x', api: 'square_all',
                  algorithm: "payload.map { |v| v * v }\n",
                  objective: 'Square every element in the payload.',
                  vectors: [[[1, 2, 3, 4], [1, 4, 9, 16]], [[-3, 0, 5], [9, 0, 25]]],
                  protected_payload: [2, 7]
                )
              end
            end
          end
        end
      end
    end
  end
end
