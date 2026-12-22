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

          def runner_function
            'run_growth_cycle'
          end

          def time
            interval = settings[:growth_cycle_seconds]
            raise ArgumentError, 'growth_cycle_seconds must be a positive integer' unless interval.is_a?(Integer) && interval.positive?

            interval
          end

          def enabled? # rubocop:disable Legion/Extension/ActorEnabledSideEffects
            settings[:autonomous_build] == true && (codegen_loaded? || exec_loaded?)
          end

          def run_now?
            false
          end

          def use_runner?
            false
          end

          def check_subtask?
            true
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
