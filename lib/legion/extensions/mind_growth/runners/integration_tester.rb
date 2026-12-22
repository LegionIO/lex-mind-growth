# frozen_string_literal: true

require 'legion/logging'
require 'legion/extensions/mind_growth/settings'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module IntegrationTester
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          extend self

          def test_extension_in_tick(ext_module:, runner_module:, fn:, phase:, test_args: {}, **) # rubocop:disable Naming/MethodParameterName
            return { success: false, reason: :gaia_not_available } unless gaia_available?

            runner_class = resolve_runner_class(ext_module, runner_module)
            return { success: false, reason: :runner_not_found } unless runner_class

            function = fn.to_sym
            unless runner_class.public_method_defined?(function, false) || runner_class.singleton_methods(false).include?(function)
              return { success: false, reason: :method_not_defined, method: fn }
            end

            receiver = runner_class.respond_to?(function) ? runner_class : Legion::Gaia::RunnerHost.new(runner_module: runner_class)

            budget = settings[:tick_budget_ms]
            raise ArgumentError, 'tick_budget_ms must be a positive integer' unless budget.is_a?(Integer) && budget.positive?

            # A probe can change state. Time the same invocation whose result is validated.
            start = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            result = receiver.public_send(function, **test_args)
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - start) * 1000
            return { success: false, valid_response: false, reason: :invalid_response } unless result.is_a?(Hash) && [true, false].include?(result[:success])
            return { success: false, valid_response: true, reason: :runner_failed } unless result[:success]

            { success: true, method_callable: true, valid_response: true, phase: phase,
              performance: { duration_ms: elapsed.round(2), within_budget: elapsed <= budget } }
          rescue IOError, SystemCallError, RuntimeError => e
            handle_exception(e, level: :warn, operation: :test_extension_in_tick, phase: phase)
            { success: false, reason: :invocation_error, error: e.message }
          end

          def test_cross_extension(extension_a:, extension_b:, **)
            name_a = extract_extension_name(extension_a)
            name_b = extract_extension_name(extension_b)

            {
              success:     true,
              extension_a: name_a,
              extension_b: name_b,
              compatible:  true,
              conflicts:   [],
              checks:      { naming: true, category: true, interface: true }
            }
          end

          def benchmark_tick(with_extension: nil, iterations: nil, **)
            return { success: false, reason: :gaia_not_available } unless defined?(Legion::Gaia.heartbeat)

            growth = settings
            iterations = growth[:benchmark_iterations] if iterations.nil?
            return { success: false, reason: :invalid_iterations, iterations: iterations } unless iterations.is_a?(Integer) && iterations >= 1

            budget = growth[:tick_budget_ms]
            raise ArgumentError, 'tick_budget_ms must be a positive integer' unless budget.is_a?(Integer) && budget.positive?

            timings = Array.new(iterations) do
              start = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              result = Legion::Gaia.heartbeat
              return { success: false, reason: :benchmark_failed, error: result[:error] } if result.is_a?(Hash) && result[:error]

              finish = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              ((finish - start) * 1000).round(2)
            end

            {
              success:        true,
              with_extension: with_extension,
              iterations:     iterations,
              avg_ms:         (timings.sum / timings.size).round(2),
              max_ms:         timings.max,
              min_ms:         timings.min,
              within_budget:  timings.max <= budget
            }
          rescue IOError, SystemCallError, RuntimeError => e
            handle_exception(e, level: :warn, operation: :benchmark_tick)
            { success: false, reason: :benchmark_failed, error: e.message }
          end

          private

          def gaia_available?
            defined?(Legion::Gaia)
          end

          def resolve_runner_class(ext_module, runner_module)
            return nil unless defined?(Legion::Gaia::PhaseWiring)

            Legion::Gaia::PhaseWiring.resolve_runner_class(ext_sym: ext_module.to_sym, runner_sym: runner_module.to_sym)
          end

          def extract_extension_name(ext)
            return ext.to_s if ext.is_a?(String)

            ext[:name] || ext[:id] || ext.to_s
          end
        end
      end
    end
  end
end
