# frozen_string_literal: true

require 'legion/extensions/actors/every'
require 'legion/extensions/mind_growth/settings'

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
            unless settings[:enabled] == true && settings[:autonomous_build] == true
              log.debug { 'operation=schedule_growth_cycle enabled=false reason=autonomous_build_disabled' }
              return false
            end

            return true unless settings[:canary].nil?

            provider = codegen_loaded? || exec_loaded?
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

          private

          def codegen_loaded?
            defined?(Legion::Extensions::Codegen)
          end

          def exec_loaded?
            defined?(Legion::Extensions::Exec)
          end
        end
      end
    end
  end
end
