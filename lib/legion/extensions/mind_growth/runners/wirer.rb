# frozen_string_literal: true

require 'legion/logging'
require 'timeout'
require 'legion/extensions/mind_growth/helpers/phase_allocator'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Wirer
          include Legion::Logging::Helper

          extend self

          def analyze_fit(extension_name:, category:, runner_methods: [], **)
            allocation = Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.allocate_phase(
              category:       category,
              runner_methods: runner_methods
            )

            dream_allocation = Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.allocate_dream_phase(category: category)

            {
              success:        true,
              extension:      extension_name,
              active_phase:   allocation,
              dream_phase:    dream_allocation,
              recommendation: build_recommendation(allocation, dream_allocation)
            }
          end

          WIRING_LOCK = Mutex.new
          private_constant :WIRING_LOCK

          # A proposal can recognize a phase the host already runs. It cannot
          # add a route, install an extension, or trigger global rediscovery.
          def wire_extension(extension_name:, ext_module:, runner_module:, fn:, phase:, **) # rubocop:disable Naming/MethodParameterName
            return { success: false, reason: :invalid_extension } unless extension_name.is_a?(String) && !extension_name.strip.empty?

            target = Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.target(
              phase: phase, extension_name: extension_name, ext_module: ext_module, runner_module: runner_module, function: fn
            )
            unless target[:success]
              log.debug { "operation=wire_extension extension=#{extension_name} phase=#{phase} decision=skip reason=#{target[:reason]}" }
              return target
            end

            WIRING_LOCK.synchronize do
              unless Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.current?(revision: target[:revision])
                return { success: false, reason: :stale_registration }
              end

              wiring_registry[extension_name] = { target: target.freeze, wired_at: Time.now, enabled: true }.freeze
            end
            log.debug { "operation=wire_extension extension=#{extension_name} phase=#{phase} scope=verification revision=#{target[:revision]}" }
            { success: true, extension: extension_name, phase: phase, fn: fn, revision: target[:revision], scope: :verification }
          rescue IOError, SystemCallError, Timeout::Error => e
            handle_exception(e, level: :warn, operation: :wire_extension)
            { success: false, reason: :registration_unavailable }
          end

          # These operations change only this process's verification records.
          def unwire_extension(extension_name:, **)
            entry = WIRING_LOCK.synchronize { wiring_registry.delete(extension_name) }
            return { success: false, reason: :not_wired } unless entry

            log.debug { "operation=unwire_extension extension=#{extension_name} phase=#{entry[:target][:phase]} scope=verification" }

            { success: true, extension: extension_name, unwired_phase: entry[:target][:phase], scope: :verification }
          end

          def disable_extension(extension_name:, **)
            WIRING_LOCK.synchronize do
              entry = wiring_registry[extension_name]
              return { success: false, reason: :not_wired } unless entry

              wiring_registry[extension_name] = entry.merge(enabled: false).freeze
            end
            { success: true, extension: extension_name, status: :disabled, scope: :verification }
          end

          def enable_extension(extension_name:, **)
            entry = WIRING_LOCK.synchronize { wiring_registry[extension_name] }
            return { success: false, reason: :not_wired } unless entry
            return { success: false, reason: :stale_registration } unless registered?(entry: entry)

            WIRING_LOCK.synchronize do
              return { success: false, reason: :not_wired } unless entry.equal?(wiring_registry[extension_name])

              wiring_registry[extension_name] = entry.merge(enabled: true).freeze
            end
            { success: true, extension: extension_name, status: :enabled, scope: :verification }
          end

          def wiring_status(**)
            entries = WIRING_LOCK.synchronize { wiring_registry.dup }
            live = entries.select { |_, entry| registered?(entry: entry) }
            {
              success: true, scope: :verification, wired_count: live.size, enabled_count: live.count { |_, entry| entry[:enabled] },
              extensions: live.transform_values { |entry| entry[:target].slice(:phase, :fn).merge(entry.slice(:enabled, :wired_at)) }
            }
          end

          def rewire_all(**)
            return { success: false, reason: :gaia_not_available } unless Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.available?

            entries = WIRING_LOCK.synchronize { wiring_registry.dup }
            missing = entries.reject { |_, entry| registered?(entry: entry) }.keys
            { success: missing.empty?, scope: :verification, checked: entries.size, unavailable: missing }
          end

          private

          # Each native runner receiver owns its verification records.
          # Call only while holding WIRING_LOCK, including initialization.
          def wiring_registry
            @wiring_registry ||= {}
          end

          def registered?(entry:, **)
            target = entry[:target]
            Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.registration(phase: target[:phase]) == target
          end

          def build_recommendation(active_alloc, dream_alloc)
            parts = []
            parts << case active_alloc[:confidence]
                     when :high
                       "Wire to #{active_alloc[:phase]} (high confidence)"
                     when :medium
                       "Suggest #{active_alloc[:phase]} (medium confidence, verify manually)"
                     else
                       "Default to #{active_alloc[:phase]} (low confidence, manual review recommended)"
                     end
            parts << "Also wire dream phase: #{dream_alloc[:phase]}" if dream_alloc
            parts.join('. ')
          end
        end
      end
    end
  end
end
