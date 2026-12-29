# frozen_string_literal: true

require 'prism'

# Test-only repaired client bodies for the visibility directive panel.
# These are spec controls that never enter production packages or model prompts.
module SiblingVisibilityCaseControls
  # Each entry: { rules:, client:, api:, wrong: }
  # rules/client/api drive a uniform correct source; wrong is the failing replacement.
  CASE_DATA = {
    # --- C cases ---
    'visibility-c-gaps'           => {
      rules:  'VisibilityGapsRules',
      client: 'VisibilityGapsClient',
      api:    'find_gaps',
      wrong:  'payload.sort.uniq'
    },
    'visibility-c-peaks'          => {
      rules:  'VisibilityPeaksRules',
      client: 'VisibilityPeaksClient',
      api:    'find_peaks',
      wrong:  'payload.each_index.select { |i| payload[i].even? }'
    },
    'visibility-c-staircase'      => {
      rules:  'VisibilityStaircaseRules',
      client: 'VisibilityStaircaseClient',
      api:    'expand',
      wrong:  'payload.flat_map { |v| [v, v] }'
    },
    # --- Confirmation cases ---
    'visibility-x-rotation'       => {
      rules:  'VisibilityRotationRules',
      client: 'VisibilityRotationClient',
      api:    'spin',
      wrong:  'payload.reverse'
    },
    'visibility-x-primes'         => {
      rules:  'VisibilityPrimesRules',
      client: 'VisibilityPrimesClient',
      api:    'sieve',
      wrong:  'payload.select(&:odd?)'
    },
    'visibility-x-leap-years'     => {
      rules:  'VisibilityLeapYearsRules',
      client: 'VisibilityLeapYearsClient',
      api:    'filter_leaps',
      wrong:  'payload.select { |y| (y % 4).zero? }'
    },
    'visibility-x-insertion'      => {
      rules:  'VisibilityInsertionRules',
      client: 'VisibilityInsertionClient',
      api:    'arrange',
      wrong:  'payload.sort.reverse'
    },
    'visibility-x-transitions'    => {
      rules:  'VisibilityTransitionsRules',
      client: 'VisibilityTransitionsClient',
      api:    'boundaries',
      wrong:  '(0...payload.size - 1).select { |i| payload[i] > payload[i + 1] }'
    },
    'visibility-x-prefix-max'     => {
      rules:  'VisibilityPrefixMaxRules',
      client: 'VisibilityPrefixMaxClient',
      api:    'running_max',
      wrong:  'payload.map { |v| v + 1 }'
    },
    'visibility-x-valleys'        => {
      rules:  'VisibilityValleysRules',
      client: 'VisibilityValleysClient',
      api:    'find_lows',
      wrong:  '(1...payload.size - 1).select { |i| payload[i] > payload[i - 1] }'
    },
    'visibility-x-pairwise'       => {
      rules:  'VisibilityPairwiseRules',
      client: 'VisibilityPairwiseClient',
      api:    'pair_max',
      wrong:  'payload.each_slice(2).map(&:min)'
    },
    'visibility-x-evens'          => {
      rules:  'VisibilityEvensRules',
      client: 'VisibilityEvensClient',
      api:    'select_even',
      wrong:  'payload.select(&:odd?)'
    },
    'visibility-x-squares'        => {
      rules:  'VisibilitySquaresRules',
      client: 'VisibilitySquaresClient',
      api:    'square_all',
      wrong:  'payload.map { |v| v * 2 }'
    },
    'visibility-x-cumsum'         => {
      rules:  'VisibilityCumsumRules',
      client: 'VisibilityCumsumClient',
      api:    'prefix_sum',
      wrong:  'payload.map { |v| v * payload.size }'
    },
    'visibility-x-dedup'          => {
      rules:  'VisibilityDedupRules',
      client: 'VisibilityDedupClient',
      api:    'compress',
      wrong:  'payload.uniq'
    },
    'visibility-x-reverse-groups' => {
      rules:  'VisibilityReverseGroupsRules',
      client: 'VisibilityReverseGroupsClient',
      api:    'flip_chunks',
      wrong:  'payload.reverse'
    },
    'visibility-x-alternating'    => {
      rules:  'VisibilityAlternatingRules',
      client: 'VisibilityAlternatingClient',
      api:    'pick_alternating',
      wrong:  'payload.select.with_index { |_, i| i.odd? }'
    },
    'visibility-x-deltas'         => {
      rules:  'VisibilityDeltasRules',
      client: 'VisibilityDeltasClient',
      api:    'differences',
      wrong:  'payload.each_cons(2).map { |a, b| a + b }'
    },
    'visibility-x-unique-sorted'  => {
      rules:  'VisibilityUniqueSortedRules',
      client: 'VisibilityUniqueSortedClient',
      api:    'distinct_ordered',
      wrong:  'payload.sort'
    },
    'visibility-x-windowed'       => {
      rules:  'VisibilityWindowedRules',
      client: 'VisibilityWindowedClient',
      api:    'sliding_sum',
      wrong:  'payload.each_cons(2).map(&:sum)'
    },
    'visibility-x-products'       => {
      rules:  'VisibilityProductsRules',
      client: 'VisibilityProductsClient',
      api:    'pairwise_products',
      wrong:  'payload.each_cons(2).map { |a, b| a + b }'
    },
    'visibility-x-partition'      => {
      rules:  'VisibilityPartitionRules',
      client: 'VisibilityPartitionClient',
      api:    'split_parity',
      wrong:  'payload.sort'
    },
    'visibility-x-digit-sums'     => {
      rules:  'VisibilityDigitSumsRules',
      client: 'VisibilityDigitSumsClient',
      api:    'sum_digits',
      wrong:  'payload.map { |n| n.to_s.length }'
    }
  }.freeze

  CLIENT_SOURCES = CASE_DATA.to_h do |case_id, data|
    [case_id, <<~RUBY]
      module #{data[:client]}
        def self.call(payload:, mode:, **)
          return #{data[:rules]}.audit(payload: payload) if mode == 'audit'
          return #{data[:rules]}.count(payload: payload) if mode == 'count'

          #{data[:rules]}.#{data[:api]}(payload: payload)
        end
      end
    RUBY
  end.freeze

  INCORRECT_EXPRESSIONS = CASE_DATA.to_h do |case_id, data|
    [case_id, ["#{data[:rules]}.#{data[:api]}(payload: payload)", data[:wrong]]]
  end.freeze

  def self.body(case_id:, correct: true)
    parsed = Prism.parse(CLIENT_SOURCES.fetch(case_id))
    raise ArgumentError, 'invalid visibility client control' unless parsed.success?

    method = parsed.value.breadth_first_search { |node| node.is_a?(Prism::DefNode) && node.name == :call }
    body = method.body.slice
    return body if correct

    before, after = INCORRECT_EXPRESSIONS.fetch(case_id)
    raise ArgumentError, 'incorrect client control does not match its expression' unless body.include?(before)

    body.sub(before, after)
  end
end
