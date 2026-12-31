# frozen_string_literal: true

require 'legion/extensions/mind_growth/contract/templates/sibling_transfer_cases'
require 'legion/extensions/mind_growth/contract/templates/sibling_alias_cases/transfer'
require 'legion/extensions/mind_growth/contract/templates/sibling_alias_cases/stock_and_time'
require 'legion/extensions/mind_growth/contract/templates/sibling_alias_cases/text_and_layout'
require 'legion/extensions/mind_growth/contract/templates/sibling_alias_cases/measurements'
require 'legion/extensions/mind_growth/contract/templates/sibling_alias_cases/records'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          # Independently authored behavioral controls for the public singleton
          # alias failure episode. Every editable caller uses a genuine public
          # singleton alias declared in class << self; sealed expectations are
          # fixed data, never a generated reference repair or model-facing answer.
          module SiblingAliasCases
            include Transfer
            include StockAndTime
            include TextAndLayout
            include Measurements
            include Records
            extend self

            def cases
              [restock, dispatch_order, cart_markup].freeze
            end

            def confirmation_cases
              [stock_rotation, time_bands, working_days, change_pouches, tank_refill,
               wrapping, initials, quoted_words, cell_padding, path_navigation,
               pressure, dilution, triangular_distance, compass_turn, sample_bins,
               attendance, jersey_order, reservations, shelf_totals, event_balance].freeze
            end

            private

            def alias_case(name:, panel:, owner:, sibling:, client:, objective:, failures:, protected_groups:)
              # The native validator identifies a receiver from its sibling's
              # basename, not the task ID. A mismatched path suppresses the call.
              receiver = sibling[/\Amodule ([A-Z]\w*)\n/, 1]
              binding = sibling[/^ +alias ([a-z_]\w*[?!]?) /, 1]
              raise ArgumentError, 'missing public alias call' unless receiver && binding && client.include?("#{receiver}.#{binding}(")

              filename = receiver.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
              Legion::Extensions::MindGrowth::Contract::Templates::SiblingTransferCases.build_case(
                case_id: "alias-#{panel}-#{name}", owner: owner, client: client,
                siblings: [{ path: "lib/#{filename}.rb", source: sibling }],
                objective: "#{objective} Preserve caller inputs and all already-working behavior. " \
                           'Use the supplied sibling API.',
                failures: failures, protected_groups: protected_groups
              )
            end
          end
        end
      end
    end
  end
end
