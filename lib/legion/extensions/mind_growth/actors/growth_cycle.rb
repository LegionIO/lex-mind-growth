# frozen_string_literal: true

require 'legion/extensions/actors/every'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/build_workspace'

module Legion
  module Extensions
    module MindGrowth
      module Actor
        class GrowthCycle < Legion::Extensions::Actors::Every
          # The orchestrator owns the entire gated cycle, without starting a task chain.
          def runner_class
            Legion::Extensions::MindGrowth::Runners::Orchestrator
          end

          def function
            :run_growth_cycle
          end

          def time
            interval = settings[:growth_cycle_seconds]
            raise ArgumentError, 'growth_cycle_seconds must be a positive integer' unless interval.is_a?(Integer) && interval.positive?

            log.debug { "operation=schedule_growth_cycle interval_seconds=#{interval}" }
            interval
          end

          def enabled? # rubocop:disable Legion/Extension/ActorEnabledSideEffects
            return false unless settings[:enabled] == true

            if Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.assessment_references?(root: settings[:base_path])
              log.debug { 'operation=schedule_growth_cycle enabled=true reason=retained_growth_references' }
              return true
            end

            unless settings[:autonomous_build] == true
              log.debug { 'operation=schedule_growth_cycle enabled=false reason=autonomous_build_disabled' }
              return false
            end

            return true unless settings[:canary].nil?

            provider = defined?(Legion::Extensions::Codegen) || defined?(Legion::Extensions::Exec)
            if provider
              log.debug { 'operation=schedule_growth_cycle enabled=true reason=build_provider_available' }
            else
              log.warn 'operation=schedule_growth_cycle enabled=false reason=missing_codegen_and_exec'
            end
            provider
          end

          def run_now?
            false
          end

          def use_runner?
            true
          end

          def check_subtask?
            false
          end

          def generate_task?
            false
          end
        end
      end
    end
  end
end
