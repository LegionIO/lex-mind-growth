# frozen_string_literal: true

require 'legion/logging'

module Legion
  module Extensions
    module MindGrowth
      module Hooks
        module GovernanceListener
          extend Legion::Logging::Helper

          module_function

          def register(**)
            unless defined?(Legion::Events)
              log.debug { 'operation=register_governance_listener decision=skip reason=event_bus_unavailable' }
              return
            end

            log.debug { 'operation=register_governance_listener event=governance.quorum_reached' }
            Legion::Events.on('governance.quorum_reached') do |event|
              next unless %i[approved rejected].include?(event[:verdict])

              log.info "[governance_listener] resolving #{event[:verdict]} quorum for #{event[:proposal_id]}"
              Legion::Extensions::MindGrowth::Runners::Governance.governance_resolved(
                proposal_id: event[:proposal_id], base_path: event[:base_path]
              )
            end
          end
        end
      end
    end
  end
end
