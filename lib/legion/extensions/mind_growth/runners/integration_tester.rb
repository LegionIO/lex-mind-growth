# frozen_string_literal: true

require 'legion/logging'
require 'timeout'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/constants'
require 'legion/extensions/mind_growth/helpers/phase_allocator'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module IntegrationTester
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          extend self

          def test_extension_in_tick(ext_module:, runner_module:, fn:, phase:, test_args: {}, revision: nil, **) # rubocop:disable Naming/MethodParameterName
            return { success: false, reason: :unsupported_test_args } unless test_args == {}

            target = Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.target(
              phase: phase, ext_module: ext_module, runner_module: runner_module, function: fn
            )
            return target.merge(reason: :method_not_defined) if target[:reason] == :method_not_found
            return target unless target[:success]
            return { success: false, reason: :stale_registration } if revision && target[:revision] != revision

            budget = settings[:tick_budget_ms]
            raise ArgumentError, 'tick_budget_ms must be a positive integer' unless budget.is_a?(Integer) && budget.positive?

            result = Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.measure(target: target)
            unless result[:success]
              log.warn "operation=test_extension_in_tick phase=#{phase} runner=#{runner_module} function=#{fn} reason=#{result[:reason]}"
              return result
            end

            elapsed = result[:duration_ms]
            if elapsed > budget
              log.warn "operation=test_extension_in_tick phase=#{phase} runner=#{runner_module} function=#{fn} reason=over_budget " \
                       "duration_ms=#{elapsed.round(2)} budget_ms=#{budget}"
            else
              log.debug do
                "operation=test_extension_in_tick phase=#{phase} runner=#{runner_module} function=#{fn} revision=#{target[:revision]} " \
                  "duration_ms=#{elapsed.round(2)} budget_ms=#{budget}"
              end
            end
            { success: true, method_callable: true, valid_response: true, phase: phase, revision: target[:revision],
              performance: { duration_ms: elapsed.round(2), within_budget: elapsed <= budget } }
          rescue IOError, SystemCallError, Timeout::Error => e
            handle_exception(e, level: :warn, operation: :test_extension_in_tick, phase: phase)
            { success: false, reason: :invocation_error, error: e.message }
          end

          def test_cross_extension(extension_a:, extension_b:, **)
            name_a = extract_extension_name(extension_a)
            name_b = extract_extension_name(extension_b)
            pair = [extension_a, extension_b].map { |entry| entry.is_a?(Hash) ? entry : {} }
            modules = pair.filter_map { |entry| entry[:module_name] }
            checks = {
              naming:    !name_a.empty? && !name_b.empty? && name_a != name_b && modules.uniq.size == modules.size,
              category:  pair.all? { |entry| valid_category?(entry: entry) },
              interface: pair.all? { |entry| valid_interface?(entry: entry) }
            }
            conflicts = checks.reject { |_, valid| valid }.keys
            unverified = []
            unverified << :category if pair.any? { |entry| !entry.key?(:category) }
            unverified << :interface if pair.any? { |entry| !entry.key?(:runner_methods) || entry[:runner_methods] == [] }
            log.debug do
              "operation=test_cross_extension extension_a=#{name_a} extension_b=#{name_b} scope=static runner_invoked=false " \
                "conflicts=#{conflicts} unverified=#{unverified}"
            end

            {
              success:        true,
              extension_a:    name_a,
              extension_b:    name_b,
              compatible:     conflicts.empty?,
              conflicts:      conflicts,
              checks:         checks,
              unverified:     unverified,
              scope:          :static,
              runner_invoked: false
            }
          end

          # Timings cover an isolated phase on a fresh receiver. A live
          # heartbeat would consume real signals and submit unrelated work.
          def benchmark_tick(with_extension: nil, iterations: nil, phase: :sensory_processing, **)
            growth = settings
            iterations = growth[:benchmark_iterations] if iterations.nil?
            return { success: false, reason: :invalid_iterations, iterations: iterations } unless iterations.is_a?(Integer) && iterations.positive?

            budget = growth[:tick_budget_ms]
            raise ArgumentError, 'tick_budget_ms must be a positive integer' unless budget.is_a?(Integer) && budget.positive?

            target = Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.registration(phase: phase)
            return target unless target[:success]
            return { success: false, reason: :phase_not_registered } unless with_extension.nil? || with_extension == target[:extension_name]

            total = 0.0
            shortest = Float::INFINITY
            longest = 0.0
            iterations.times do
              result = Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.measure(target: target)
              unless result[:success]
                log.warn "operation=benchmark_tick phase=#{phase} revision=#{target[:revision]} reason=#{result[:reason]}"
                return result
              end

              elapsed = result[:duration_ms]
              total += elapsed
              shortest = elapsed if elapsed < shortest
              longest = elapsed if elapsed > longest
            end

            log.info "operation=benchmark_tick phase=#{phase} scope=isolated_phase iterations=#{iterations} max_ms=#{longest.round(2)} " \
                     "avg_ms=#{(total / iterations).round(2)} budget_ms=#{budget} within_budget=#{longest <= budget}"
            { success: true, scope: :isolated_phase, phase: phase, extension: target[:extension_name], with_extension: with_extension,
              iterations: iterations, avg_ms: (total / iterations).round(2), max_ms: longest.round(2), min_ms: shortest.round(2),
              within_budget: longest <= budget }
          rescue IOError, SystemCallError, Timeout::Error => e
            handle_exception(e, level: :warn, operation: :benchmark_tick)
            { success: false, reason: :benchmark_failed, error: e.message }
          end

          private

          def extract_extension_name(ext)
            return ext.strip if ext.is_a?(String)
            return '' unless ext.is_a?(Hash)

            (ext[:name] || ext[:id]).to_s.strip
          end

          def valid_category?(entry:)
            return true unless entry.key?(:category)

            Legion::Extensions::MindGrowth::Helpers::Constants::CATEGORIES.any? { |category| category.to_s == entry[:category].to_s }
          end

          def valid_interface?(entry:)
            return true unless entry.key?(:runner_methods)

            methods = entry[:runner_methods]
            return false unless methods.is_a?(Array) && methods.all?(Hash)

            names = methods.map { |method| method[:name].to_s }
            names.uniq.size == names.size && names.all? { |name| name.match?(/\A[a-z_]\w*[!?]?\z/) }
          end
        end
      end
    end
  end
end
