# frozen_string_literal: true

require 'legion/extensions/mind_growth/contract/templates/sibling_transfer_cases'
require 'legion/extensions/mind_growth/contract/templates/sibling_visibility_cases/transfer'
require 'legion/extensions/mind_growth/contract/templates/sibling_visibility_cases/confirmation'
require 'legion/extensions/mind_growth/contract/templates/sibling_visibility_cases/confirmation_sequences'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          # Authored visibility transfer panel. Each sibling uses extend-self
          # with private or protected implicit methods, an explicit singleton
          # method (always public), and a public reset. Expected values are
          # fixed examples independent of any reference repair.
          module SiblingVisibilityCases
            include Transfer
            include Confirmation
            include ConfirmationSequences
            extend self

            def cases
              [gaps, peaks, staircase].freeze
            end

            def confirmation_cases
              [rotation, primes, leap_years, insertion, transitions, prefix_max, valleys,
               pairwise, evens, squares, cumsum, dedup, reverse_groups, alternating,
               deltas, unique_sorted, windowed, products, partition, digit_sums].freeze
            end

            private

            def visibility_case(name:, panel:, api:, algorithm:, objective:, vectors:, protected_payload:, visibility: 'private')
              owner, sibling, client = visibility_sources(name: name, api: api, algorithm: algorithm, visibility: visibility)
              Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                case_id: "visibility-#{panel}-#{name}", owner: owner, client: client,
                siblings: [{ path: "visibility_#{name.tr('-', '_')}_rules.rb", source: sibling }],
                objective: "#{objective} Input is the payload array; mode is solve, audit or count. " \
                           'Solve must use the callable sibling API, not its nonpublic draft. ' \
                           'Audit reverses the outer payload and count returns its outer length. Preserve inputs and both modes.',
                failures: vectors.map { |input, expected| { input: { payload: input, mode: 'solve' }, expected: expected } },
                protected_groups: [
                  [{ input: { payload: protected_payload, mode: 'audit' }, expected: protected_payload.reverse },
                   { input: { payload: [], mode: 'audit' }, expected: [] }],
                  [{ input: { payload: protected_payload, mode: 'count' }, expected: protected_payload.length },
                   { input: { payload: [], mode: 'count' }, expected: 0 }]
                ]
              )
            end

            def visibility_sources(name:, api:, algorithm:, visibility:)
              prefix = name.split('-').map(&:capitalize).join
              sibling_name = "Visibility#{prefix}Rules"
              owner = "Visibility#{prefix}Client"
              sibling = <<~RUBY
                module #{sibling_name}
                  extend self
                  def #{api}(payload:)
                #{algorithm.lines.map { |line| "    #{line}" }.join.chomp}
                  end
                  #{visibility}
                  def draft_#{api}(payload:) = payload
                  protected
                  def internal_#{api} = true
                  def self.audit(payload:) = payload.reverse
                  public
                  def count(payload:) = payload.length
                end
              RUBY
              client = <<~RUBY
                module #{owner}
                  def self.call(payload:, mode:, **)
                    return #{sibling_name}.audit(payload: payload) if mode == 'audit'
                    return #{sibling_name}.count(payload: payload) if mode == 'count'

                    #{sibling_name}.respond_to?(:draft_#{api}) ? #{sibling_name}.draft_#{api}(payload: payload) : nil
                  end
                end
              RUBY
              [owner, sibling, client]
            end
          end
        end
      end
    end
  end
end
