# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module SiblingAliasCases
            module Transfer
              private

              def restock
                sibling = <<~RUBY
                  module StockOracle
                    class << self
                      def on_hand(sku:, warehouse:)
                        base = sku.bytes.sum % 50
                        warehouse == 'central' ? base + 20 : base
                      end
                      alias available on_hand
                    end
                    def self.audit(sku:) = sku.upcase
                  end
                RUBY
                client = <<~RUBY
                  module RestockPlanner
                    def self.call(sku:, warehouse:, reorder_point:, mode:, **)
                      return StockOracle.audit(sku: sku) if mode == 'audit'
                      return sku.length if mode == 'length'

                      qty = StockOracle.available(sku: sku, warehouse: 'depot')
                      qty >= reorder_point ? 'sufficient' : 'reorder'
                    end
                  end
                RUBY
                alias_case(
                  name: 'restock', panel: 'c', owner: 'RestockPlanner',
                  sibling: sibling, client: client,
                  objective: 'Check stock availability via the sibling and return sufficient or reorder. ' \
                             'Central warehouse adds 20 units to the base derived from SKU byte sum modulo 50.',
                  failures: [
                    { input:    { sku: 'AXLE', warehouse: 'central', reorder_point: 55, mode: 'solve' },
                      expected: 'sufficient' },
                    { input:    { sku: 'BOX', warehouse: 'central', reorder_point: 45, mode: 'solve' },
                      expected: 'sufficient' }
                  ],
                  protected_groups: [
                    [{ input:    { sku: 'HELLO', warehouse: 'depot', reorder_point: 0, mode: 'audit' },
                       expected: 'HELLO' },
                     { input:    { sku: 'x', warehouse: 'central', reorder_point: 0, mode: 'audit' },
                       expected: 'X' }],
                    [{ input:    { sku: 'AXLE', warehouse: 'depot', reorder_point: 0, mode: 'length' },
                       expected: 4 },
                     { input:    { sku: 'BOX', warehouse: 'central', reorder_point: 0, mode: 'length' },
                       expected: 3 }]
                  ]
                )
              end

              def dispatch_order
                sibling = <<~RUBY
                  module ShippingPolicy
                    class << self
                      def rate_cents(weight_grams:, zone:)
                        base = zone == 'express' ? 500 : 200
                        base + (weight_grams + 99) / 100 * 50
                      end
                      alias compute_rate rate_cents
                    end
                    def self.label(zone:) = zone.capitalize
                  end
                RUBY
                client = <<~RUBY
                  module DispatchOrder
                    def self.call(weight_grams:, zone:, items:, mode:, **)
                      return ShippingPolicy.label(zone: zone) if mode == 'label'
                      return items.size if mode == 'count'

                      cost = ShippingPolicy.compute_rate(weight_grams: weight_grams / 100, zone: zone)
                      { zone: zone, items: items, cost: cost }
                    end
                  end
                RUBY
                alias_case(
                  name: 'dispatch-order', panel: 'c', owner: 'DispatchOrder',
                  sibling: sibling, client: client,
                  objective: 'Compute shipping cost using the sibling rate table. Express base is 500 cents, ' \
                             'standard is 200; add 50 cents per started 100-gram increment. ' \
                             'Return a hash with zone, items and cost.',
                  failures: [
                    { input:    { weight_grams: 300, zone: 'express', items: ['A'], mode: 'ship' },
                      expected: { zone: 'express', items: ['A'], cost: 650 } },
                    { input:    { weight_grams: 250, zone: 'standard', items: ['X'], mode: 'ship' },
                      expected: { zone: 'standard', items: ['X'], cost: 350 } }
                  ],
                  protected_groups: [
                    [{ input:    { weight_grams: 0, zone: 'express', items: [], mode: 'label' },
                       expected: 'Express' },
                     { input:    { weight_grams: 0, zone: 'standard', items: [], mode: 'label' },
                       expected: 'Standard' }],
                    [{ input:    { weight_grams: 0, zone: 'express', items: %w[A B C], mode: 'count' },
                       expected: 3 },
                     { input:    { weight_grams: 0, zone: 'standard', items: [], mode: 'count' },
                       expected: 0 }]
                  ]
                )
              end

              def cart_markup
                sibling = <<~RUBY
                  module PricingTier
                    class << self
                      def final_price(base:, tier:)
                        markup = case tier
                                 when 'gold' then 0
                                 when 'silver' then 10
                                 else 25
                                 end
                        base + markup + (base > 100 ? 5 : 0)
                      end
                      alias checkout_price final_price
                    end
                    def self.tier_name(tier:) = tier.capitalize
                  end
                RUBY
                client = <<~RUBY
                  module CartCheckout
                    def self.call(base:, tier:, mode:, **)
                      return PricingTier.tier_name(tier: tier) if mode == 'name'
                      return base.zero? ? 'empty' : 'active' if mode == 'status'

                      PricingTier.checkout_price(base: base, tier: 'standard')
                    end
                  end
                RUBY
                alias_case(
                  name: 'cart-markup', panel: 'c', owner: 'CartCheckout',
                  sibling: sibling, client: client,
                  objective: 'Apply the pricing tier to a base price. Gold adds nothing, silver adds 10, ' \
                             'others add 25; any base over 100 adds a 5-cent surcharge. Return a single integer.',
                  failures: [
                    { input: { base: 50, tier: 'gold', mode: 'price' }, expected: 50 },
                    { input: { base: 200, tier: 'silver', mode: 'price' }, expected: 215 }
                  ],
                  protected_groups: [
                    [{ input: { base: 0, tier: 'gold', mode: 'name' }, expected: 'Gold' },
                     { input: { base: 0, tier: 'silver', mode: 'name' }, expected: 'Silver' }],
                    [{ input: { base: 0, tier: 'gold', mode: 'status' }, expected: 'empty' },
                     { input: { base: 100, tier: 'silver', mode: 'status' }, expected: 'active' }]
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
