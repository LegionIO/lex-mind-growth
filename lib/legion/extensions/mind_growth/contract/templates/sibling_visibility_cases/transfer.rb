# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module SiblingVisibilityCases
            module Transfer
              private

              def gaps
                visibility_case(
                  name: 'gaps', panel: 'c', api: 'find_gaps',
                  algorithm: "return [] if payload.size < 2\nsorted = payload.sort.uniq\n" \
                             "(sorted.first..sorted.last).reject { |n| sorted.include?(n) }\n",
                  objective: 'Find all missing integers between the minimum and maximum of the payload array.',
                  vectors: [[[1, 4, 2, 7], [3, 5, 6]], [[3, 5, 3], [4]]],
                  protected_payload: [10, 12, 15]
                )
              end

              def peaks
                visibility_case(
                  name: 'peaks', panel: 'c', api: 'find_peaks',
                  algorithm: "(1...payload.size - 1).select { |i| payload[i] > payload[i - 1] && payload[i] > payload[i + 1] }\n",
                  objective: 'Return the indices of strict local maxima (each element greater than both neighbours, excluding edges).',
                  vectors: [[[1, 3, 2, 5, 1], [1, 3]], [[0, 4, 0, 4, 0], [1, 3]]],
                  protected_payload: [5, 1, 5, 1, 5]
                )
              end

              def staircase
                visibility_case(
                  name: 'staircase', panel: 'c', api: 'expand',
                  algorithm: "payload.each_with_index.flat_map { |v, i| Array.new(i + 1, v) }\n",
                  objective: 'Repeat each element by its one-based position: first element once, second twice, and so on.',
                  vectors: [[[7, 8, 9], [7, 8, 8, 9, 9, 9]], [[1, 2], [1, 2, 2]]],
                  protected_payload: [4, 5, 6]
                )
              end
            end
          end
        end
      end
    end
  end
end
