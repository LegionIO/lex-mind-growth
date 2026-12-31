# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module SiblingAliasCases
            module StockAndTime
              private

              def stock_rotation
                sibling = <<~RUBY
                  module RotationPolicy
                    class << self
                      def rotate(batches:, keep:)
                        sorted = batches.sort
                        sorted.last(keep)
                      end
                      alias cycle rotate
                    end
                    def self.total(batches:) = batches.sum
                  end
                RUBY
                client = <<~RUBY
                  module StockRotator
                    def self.call(batches:, keep:, mode:, **)
                      return RotationPolicy.total(batches: batches) if mode == 'total'
                      return batches.size if mode == 'count'

                      RotationPolicy.cycle(batches: batches.last(keep), keep: keep)
                    end
                  end
                RUBY
                alias_case(
                  name: 'stock-rotation', panel: 'x', owner: 'StockRotator',
                  sibling: sibling, client: client,
                  objective: 'Rotate inventory batches by keeping the largest values. ' \
                             'Sort ascending and return the last keep entries.',
                  failures: [
                    { input:    { batches: [30, 10, 50, 20], keep: 2, mode: 'solve' },
                      expected: [30, 50] },
                    { input:    { batches: [5, 1, 3], keep: 2, mode: 'solve' },
                      expected: [3, 5] }
                  ],
                  protected_groups: [
                    [{ input: { batches: [10, 20, 30], keep: 1, mode: 'total' }, expected: 60 },
                     { input: { batches: [], keep: 0, mode: 'total' }, expected: 0 }],
                    [{ input: { batches: [1, 2, 3], keep: 1, mode: 'count' }, expected: 3 },
                     { input: { batches: [5], keep: 1, mode: 'count' }, expected: 1 }]
                  ]
                )
              end

              def time_bands
                sibling = <<~RUBY
                  module TimeBand
                    class << self
                      def classify(hour:)
                        case hour
                        when 0..5 then 'night'
                        when 6..11 then 'morning'
                        when 12..17 then 'afternoon'
                        else 'evening'
                        end
                      end
                      alias categorize classify
                    end
                    def self.is_daylight(hour:) = (6..18).cover?(hour)
                  end
                RUBY
                client = <<~RUBY
                  module TimeFilter
                    def self.call(hour:, mode:, **)
                      return TimeBand.is_daylight(hour: hour) if mode == 'daylight'
                      return hour.between?(0, 23) if mode == 'valid'

                      TimeBand.categorize(hour: hour % 6)
                    end
                  end
                RUBY
                alias_case(
                  name: 'time-bands', panel: 'x', owner: 'TimeFilter',
                  sibling: sibling, client: client,
                  objective: 'Classify an hour (0-23) into a named time band: night 0-5, ' \
                             'morning 6-11, afternoon 12-17, evening 18-23.',
                  failures: [
                    { input: { hour: 8, mode: 'solve' }, expected: 'morning' },
                    { input: { hour: 15, mode: 'solve' }, expected: 'afternoon' }
                  ],
                  protected_groups: [
                    [{ input: { hour: 12, mode: 'daylight' }, expected: true },
                     { input: { hour: 22, mode: 'daylight' }, expected: false }],
                    [{ input: { hour: 10, mode: 'valid' }, expected: true },
                     { input: { hour: 25, mode: 'valid' }, expected: false }]
                  ]
                )
              end

              def working_days
                sibling = <<~RUBY
                  module BusinessCalendar
                    class << self
                      def count_days(from_dow:, span:)
                        return 0 if span <= 0

                        (0...span).count { |d| ((from_dow + d) % 7).between?(1, 5) }
                      end
                      alias business_days count_days
                    end
                    def self.is_weekend(dow:) = !dow.between?(1, 5)
                  end
                RUBY
                client = <<~RUBY
                  module WorkloadEstimator
                    def self.call(from_dow:, span:, mode:, **)
                      return BusinessCalendar.is_weekend(dow: from_dow) if mode == 'weekend'
                      return span if mode == 'raw'

                      BusinessCalendar.business_days(from_dow: from_dow, span: span - 3)
                    end
                  end
                RUBY
                alias_case(
                  name: 'working-days', panel: 'x', owner: 'WorkloadEstimator',
                  sibling: sibling, client: client,
                  objective: 'Count business days (Monday=1 through Friday=5) in a span starting ' \
                             'at the given day-of-week. Weekend days (0=Sunday, 6=Saturday) are excluded.',
                  failures: [
                    { input: { from_dow: 6, span: 7, mode: 'solve' }, expected: 5 },
                    { input: { from_dow: 4, span: 4, mode: 'solve' }, expected: 2 }
                  ],
                  protected_groups: [
                    [{ input: { from_dow: 0, span: 0, mode: 'weekend' }, expected: true },
                     { input: { from_dow: 3, span: 0, mode: 'weekend' }, expected: false }],
                    [{ input: { from_dow: 1, span: 10, mode: 'raw' }, expected: 10 },
                     { input: { from_dow: 0, span: 0, mode: 'raw' }, expected: 0 }]
                  ]
                )
              end

              def change_pouches
                sibling = <<~RUBY
                  module CoinBreaker
                    DENOMS = [100, 50, 25, 10, 5, 1].freeze
                    class << self
                      def break_amount(cents:)
                        result = []
                        remainder = cents
                        DENOMS.each do |d|
                          count = remainder / d
                          result << [d, count] if count.positive?
                          remainder %= d
                        end
                        result
                      end
                      alias make_change break_amount
                    end
                    def self.denomination_count = DENOMS.size
                  end
                RUBY
                client = <<~RUBY
                  module ChangePouchFiller
                    def self.call(cents:, mode:, **)
                      return CoinBreaker.denomination_count if mode == 'denoms'
                      return cents if mode == 'echo'

                      CoinBreaker.make_change(cents: cents / 100)
                    end
                  end
                RUBY
                alias_case(
                  name: 'change-pouches', panel: 'x', owner: 'ChangePouchFiller',
                  sibling: sibling, client: client,
                  objective: 'Break an integer cent amount into the fewest coins using denominations ' \
                             '100, 50, 25, 10, 5, 1. Return an array of [denomination, count] pairs ' \
                             'in descending order, omitting zero-count denominations.',
                  failures: [
                    { input:    { cents: 137, mode: 'solve' },
                      expected: [[100, 1], [25, 1], [10, 1], [1, 2]] },
                    { input:    { cents: 55, mode: 'solve' },
                      expected: [[50, 1], [5, 1]] }
                  ],
                  protected_groups: [
                    [{ input: { cents: 0, mode: 'denoms' }, expected: 6 },
                     { input: { cents: 100, mode: 'denoms' }, expected: 6 }],
                    [{ input: { cents: 42, mode: 'echo' }, expected: 42 },
                     { input: { cents: 0, mode: 'echo' }, expected: 0 }]
                  ]
                )
              end

              def tank_refill
                sibling = <<~RUBY
                  module TankSpec
                    class << self
                      def needed(capacity_litres:, gauge_pct:)
                        current = capacity_litres * gauge_pct / 100
                        capacity_litres - current
                      end
                      alias deficit needed
                    end
                    def self.full?(gauge_pct:) = gauge_pct >= 100
                  end
                RUBY
                client = <<~RUBY
                  module RefuelPlanner
                    def self.call(capacity_litres:, gauge_pct:, mode:, **)
                      return TankSpec.full?(gauge_pct: gauge_pct) if mode == 'check'
                      return capacity_litres if mode == 'cap'

                      TankSpec.deficit(capacity_litres: capacity_litres, gauge_pct: gauge_pct / 100)
                    end
                  end
                RUBY
                alias_case(
                  name: 'tank-refill', panel: 'x', owner: 'RefuelPlanner',
                  sibling: sibling, client: client,
                  objective: 'Calculate how many litres are needed to fill a tank. Current level is ' \
                             'capacity times gauge percentage divided by 100 using integer division.',
                  failures: [
                    { input: { capacity_litres: 60, gauge_pct: 75, mode: 'solve' }, expected: 15 },
                    { input: { capacity_litres: 40, gauge_pct: 50, mode: 'solve' }, expected: 20 }
                  ],
                  protected_groups: [
                    [{ input: { capacity_litres: 50, gauge_pct: 100, mode: 'check' }, expected: true },
                     { input: { capacity_litres: 50, gauge_pct: 50, mode: 'check' }, expected: false }],
                    [{ input: { capacity_litres: 80, gauge_pct: 0, mode: 'cap' }, expected: 80 },
                     { input: { capacity_litres: 0, gauge_pct: 0, mode: 'cap' }, expected: 0 }]
                  ]
                )
              end
            end
          end
        end
      end
    end
  end
end
