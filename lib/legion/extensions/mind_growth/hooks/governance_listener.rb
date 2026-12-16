# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Hooks
        module GovernanceListener
          module_function

          def register
            return unless defined?(Legion::Events)

            Legion::Events.on('governance.quorum_reached') do |event|
              next unless %i[approved rejected].include?(event[:verdict])

              GovernanceListener.log.info "[governance_listener] resolving #{event[:verdict]} quorum for #{event[:proposal_id]}"
              Legion::Extensions::MindGrowth::Runners::Governance.governance_resolved(
                proposal_id: event[:proposal_id], base_path: event[:base_path]
              )
            end
          end

          def log
            Legion::Logging
          end
        end
      end
    end
  end
end
