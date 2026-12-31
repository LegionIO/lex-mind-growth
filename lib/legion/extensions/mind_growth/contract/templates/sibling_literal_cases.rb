# frozen_string_literal: true

require 'legion/extensions/mind_growth/contract/templates/sibling_transfer_cases'
require 'legion/extensions/mind_growth/contract/templates/sibling_literal_cases/clients'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          # Independent heredoc-only declarations, not accessor omissions. These
          # authored vectors are retained unchanged once a package is prepared;
          # neither observations nor later repairs may replace its sealed panel.
          module SiblingLiteralCases
            include Clients
            extend self

            def cases
              [parcel, calendar, coupon].freeze
            end

            def confirmation_cases
              [temperature, weighted_score, run_lengths, line_folding, column_totals,
               dense_ranking, recipe_scaling, interval_overlap, elapsed_time, invoice_tax,
               coordinates, histogram, stable_unique, pagination, breadcrumbs,
               common_indent, volume_units, rectangle_clip, ballot, polynomial].freeze
            end

            private

            def parcel
              sibling = <<~RUBY
                module ParcelTariff
                  GUIDE = <<~TARIFF
                    def quote_cents = 0
                  TARIFF
                  def self.postage(grams:)
                    grams.zero? ? 0 : 180 + ((grams + 249) / 250) * 75
                  end
                end
              RUBY
              client = <<~RUBY
                module ParcelCheckout
                  def self.call(grams:, prepaid:, **)
                    return 0 if prepaid

                    ParcelTariff.respond_to?(:quote_cents) ? ParcelTariff.quote_cents(grams: grams) : grams
                  end
                end
              RUBY
              Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                case_id: 'literal-c-parcel', owner: 'ParcelCheckout', client: client,
                siblings: [{ path: 'parcel_tariff.rb', source: sibling }],
                objective: 'Quote postage in integer cents using the tariff, unless prepaid. Mass is 0..10000 grams; ' \
                           'return a single bounded integer and preserve inputs. Zero mass costs zero.',
                failures: [{ input: { grams: 251, prepaid: false }, expected: 330 },
                           { input: { grams: 1000, prepaid: false }, expected: 480 }],
                protected_groups: [[{ input: { grams: 777, prepaid: true }, expected: 0 },
                                    { input: { grams: 0, prepaid: false }, expected: 0 }]]
              )
            end

            def calendar
              sibling = <<~RUBY
                module CalendarIntervals
                  EXAMPLE = <<-WINDOWS
                    def compact_windows = []
                  WINDOWS
                  def self.coalesce(windows:)
                    windows.sort_by(&:first).each_with_object([]) do |window, merged|
                      if !merged.empty? && window.first <= merged.last.last
                        merged[-1] = [merged.last.first, [merged.last.last, window.last].max]
                      else
                        merged << window.dup
                      end
                    end
                  end
                end
              RUBY
              client = <<~RUBY
                module CalendarDigest
                  def self.call(windows:, **)
                    CalendarIntervals.respond_to?(:compact_windows) ? CalendarIntervals.compact_windows(windows: windows) : windows
                  end
                end
              RUBY
              Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                case_id: 'literal-c-calendar', owner: 'CalendarDigest', client: client,
                siblings: [{ path: 'calendar_intervals.rb', source: sibling }],
                objective: 'Sort and coalesce touching or overlapping closed calendar windows using the sibling API. ' \
                           'There are at most 12 integer endpoint pairs with start <= end in 0..1440. ' \
                           'Return at most 12 new pairs without mutating the input.',
                failures: [{ input: { windows: [[30, 50], [10, 35], [90, 100]] }, expected: [[10, 50], [90, 100]] },
                           { input: { windows: [[8, 9], [9, 13], [10, 11]] }, expected: [[8, 13]] }],
                protected_groups: [[{ input: { windows: [[60, 70], [80, 85]] }, expected: [[60, 70], [80, 85]] },
                                    { input: { windows: [] }, expected: [] }]]
              )
            end

            def coupon
              sibling = <<~RUBY
                module BasketCoupon
                  NOTES = <<~BENEFIT
                    def savings = 0
                  BENEFIT
                  def self.discount(subtotal:, member:)
                    return subtotal * 15 / 100 if member

                    subtotal >= 5000 ? 300 : 0
                  end
                end
              RUBY
              client = <<~RUBY
                module BasketPayable
                  def self.call(subtotal:, member:, **)
                    discount = BasketCoupon.respond_to?(:savings) ? BasketCoupon.savings(subtotal: subtotal, member: member) : 0
                    subtotal - discount
                  end
                end
              RUBY
              Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                case_id: 'literal-c-coupon', owner: 'BasketPayable', client: client,
                siblings: [{ path: 'basket_coupon.rb', source: sibling }],
                objective: 'Return payable cents after the current coupon policy. Member and threshold discounts do not stack. ' \
                           'Subtotal is an integer in 0..50000; retain integer rounding and return one integer without changing inputs.',
                failures: [{ input: { subtotal: 999, member: true }, expected: 850 },
                           { input: { subtotal: 5000, member: false }, expected: 4700 }],
                protected_groups: [[{ input: { subtotal: 4999, member: false }, expected: 4999 },
                                    { input: { subtotal: 0, member: true }, expected: 0 }]]
              )
            end
          end
        end
      end
    end
  end
end
