# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module SiblingAliasCases
            module Records
              private

              def attendance
                sibling = <<~RUBY
                  module RollCall
                    class << self
                      def rate(present:, total:)
                        return 0 if total.zero?

                        (present * 100) / total
                      end
                      alias percentage rate
                    end
                    def self.absent(present:, total:) = total - present
                  end
                RUBY
                client = <<~RUBY
                  module AttendanceReport
                    def self.call(present:, total:, mode:, **)
                      return RollCall.absent(present: present, total: total) if mode == 'absent'
                      return total.zero? if mode == 'empty'

                      RollCall.percentage(present: total, total: present)
                    end
                  end
                RUBY
                alias_case(
                  name: 'attendance', panel: 'x', owner: 'AttendanceReport',
                  sibling: sibling, client: client,
                  objective: 'Calculate attendance rate as an integer percentage: ' \
                             '(present * 100) / total using integer division. Returns 0 when total is zero.',
                  failures: [
                    { input: { present: 15, total: 20, mode: 'solve' }, expected: 75 },
                    { input: { present: 3, total: 10, mode: 'solve' }, expected: 30 }
                  ],
                  protected_groups: [
                    [{ input: { present: 5, total: 20, mode: 'absent' }, expected: 15 },
                     { input: { present: 0, total: 0, mode: 'absent' }, expected: 0 }],
                    [{ input: { present: 0, total: 0, mode: 'empty' }, expected: true },
                     { input: { present: 5, total: 10, mode: 'empty' }, expected: false }]
                  ]
                )
              end

              def jersey_order
                sibling = <<~RUBY
                  module SizeChart
                    class << self
                      def assign_size(chest_cm:)
                        case chest_cm
                        when 0..88 then 'XS'
                        when 89..96 then 'S'
                        when 97..104 then 'M'
                        when 105..112 then 'L'
                        else 'XL'
                        end
                      end
                      alias fit assign_size
                    end
                    def self.size_list = %w[XS S M L XL]
                  end
                RUBY
                client = <<~RUBY
                  module JerseyOrder
                    def self.call(chest_cm:, mode:, **)
                      return SizeChart.size_list if mode == 'sizes'
                      return chest_cm > 0 if mode == 'measured'

                      SizeChart.fit(chest_cm: chest_cm / 10)
                    end
                  end
                RUBY
                alias_case(
                  name: 'jersey-order', panel: 'x', owner: 'JerseyOrder',
                  sibling: sibling, client: client,
                  objective: 'Assign a jersey size based on chest measurement in cm. ' \
                             'XS 0-88, S 89-96, M 97-104, L 105-112, XL above 112.',
                  failures: [
                    { input: { chest_cm: 85, mode: 'solve' }, expected: 'XS' },
                    { input: { chest_cm: 110, mode: 'solve' }, expected: 'L' }
                  ],
                  protected_groups: [
                    [{ input: { chest_cm: 0, mode: 'sizes' }, expected: %w[XS S M L XL] },
                     { input: { chest_cm: 100, mode: 'sizes' }, expected: %w[XS S M L XL] }],
                    [{ input: { chest_cm: 50, mode: 'measured' }, expected: true },
                     { input: { chest_cm: 0, mode: 'measured' }, expected: false }]
                  ]
                )
              end

              def reservations
                sibling = <<~RUBY
                  module FloorPlan
                    class << self
                      def assign_table(party_size:, tables:)
                        tables.select { |t| t >= party_size }.min
                      end
                      alias seat assign_table
                    end
                    def self.capacity(tables:) = tables.sum
                  end
                RUBY
                client = <<~RUBY
                  module ReservationDesk
                    def self.call(party_size:, tables:, mode:, **)
                      return FloorPlan.capacity(tables: tables) if mode == 'capacity'
                      return tables.size if mode == 'count'

                      FloorPlan.seat(party_size: party_size, tables: tables.take(1))
                    end
                  end
                RUBY
                alias_case(
                  name: 'reservations', panel: 'x', owner: 'ReservationDesk',
                  sibling: sibling, client: client,
                  objective: 'Assign the smallest table that fits the party. Select all tables ' \
                             'with capacity >= party_size, then return the minimum.',
                  failures: [
                    { input: { party_size: 3, tables: [6, 2, 4], mode: 'solve' }, expected: 4 },
                    { input: { party_size: 2, tables: [8, 4, 2, 6], mode: 'solve' }, expected: 2 }
                  ],
                  protected_groups: [
                    [{ input: { party_size: 0, tables: [4, 6], mode: 'capacity' }, expected: 10 },
                     { input: { party_size: 0, tables: [], mode: 'capacity' }, expected: 0 }],
                    [{ input: { party_size: 0, tables: [2, 4, 6], mode: 'count' }, expected: 3 },
                     { input: { party_size: 0, tables: [], mode: 'count' }, expected: 0 }]
                  ]
                )
              end

              def shelf_totals
                sibling = <<~RUBY
                  module ShelfIndex
                    class << self
                      def by_category(items:)
                        items.each_with_object({}) do |item, acc|
                          cat = item.fetch(:category)
                          acc[cat] = (acc[cat] || 0) + item.fetch(:qty)
                        end
                      end
                      alias tally by_category
                    end
                    def self.total(items:) = items.sum { |i| i.fetch(:qty) }
                  end
                RUBY
                client = <<~RUBY
                  module ShelfReport
                    def self.call(items:, mode:, **)
                      return ShelfIndex.total(items: items) if mode == 'total'
                      return items.size if mode == 'lines'

                      ShelfIndex.tally(items: items.drop(1))
                    end
                  end
                RUBY
                alias_case(
                  name: 'shelf-totals', panel: 'x', owner: 'ShelfReport',
                  sibling: sibling, client: client,
                  objective: 'Sum quantities per category. Each item has :category and :qty. ' \
                             'Return a hash mapping each category to its total quantity.',
                  failures: [
                    { input:    { items: [{ category: 'fiction', qty: 3 }, { category: 'science', qty: 2 },
                                          { category: 'fiction', qty: 1 }], mode: 'solve' },
                      expected: { 'fiction' => 4, 'science' => 2 } },
                    { input:    { items: [{ category: 'math', qty: 5 }], mode: 'solve' },
                      expected: { 'math' => 5 } }
                  ],
                  protected_groups: [
                    [{ input:    { items: [{ category: 'a', qty: 2 }, { category: 'b', qty: 3 }], mode: 'total' },
                       expected: 5 },
                     { input: { items: [], mode: 'total' }, expected: 0 }],
                    [{ input: { items: [{ category: 'a', qty: 1 }], mode: 'lines' }, expected: 1 },
                     { input: { items: [], mode: 'lines' }, expected: 0 }]
                  ]
                )
              end

              def event_balance
                sibling = <<~RUBY
                  module BudgetCalc
                    class << self
                      def balance(income_items:, expense_items:)
                        income_items.sum - expense_items.sum
                      end
                      alias surplus balance
                    end
                    def self.expense_total(expense_items:) = expense_items.sum
                  end
                RUBY
                client = <<~RUBY
                  module EventLedger
                    def self.call(income_items:, expense_items:, mode:, **)
                      return BudgetCalc.expense_total(expense_items: expense_items) if mode == 'expenses'
                      return income_items.size + expense_items.size if mode == 'entries'

                      BudgetCalc.surplus(income_items: expense_items, expense_items: income_items)
                    end
                  end
                RUBY
                alias_case(
                  name: 'event-balance', panel: 'x', owner: 'EventLedger',
                  sibling: sibling, client: client,
                  objective: 'Calculate event budget surplus: total income minus total expenses. ' \
                             'Both are arrays of integers. Result may be negative.',
                  failures: [
                    { input:    { income_items: [1000, 500], expense_items: [300, 200], mode: 'solve' },
                      expected: 1000 },
                    { input:    { income_items: [100], expense_items: [150], mode: 'solve' },
                      expected: -50 }
                  ],
                  protected_groups: [
                    [{ input:    { income_items: [100], expense_items: [50, 25], mode: 'expenses' },
                       expected: 75 },
                     { input:    { income_items: [], expense_items: [], mode: 'expenses' },
                       expected: 0 }],
                    [{ input:    { income_items: [1, 2], expense_items: [3], mode: 'entries' },
                       expected: 3 },
                     { input:    { income_items: [], expense_items: [], mode: 'entries' },
                       expected: 0 }]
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
