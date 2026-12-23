# frozen_string_literal: true

require 'concurrent'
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
            log.debug do
              "operation=analyze_fit extension=#{extension_name} category=#{category} phase=#{allocation[:phase]} " \
                "confidence=#{allocation[:confidence]} dream_phase=#{dream_allocation&.dig(:phase)}"
            end

            {
              success:        true,
              extension:      extension_name,
              active_phase:   allocation,
              dream_phase:    dream_allocation,
              recommendation: build_recommendation(allocation, dream_allocation)
            }
          end

          INITIAL_REGISTRIES = Concurrent::Map.new
          private_constant :INITIAL_REGISTRIES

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

            registry = wiring_registry
            entry = { target: target.freeze, wired_at: Time.now, enabled: true }.freeze
            installed = registry.compute(extension_name) do |current|
              current && current[:target][:revision] > target[:revision] ? current : entry
            end
            unless installed.equal?(entry) && Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.current?(revision: target[:revision])
              registry.delete_pair(extension_name, entry)
              return { success: false, reason: :stale_registration }
            end

            log.debug { "operation=wire_extension extension=#{extension_name} phase=#{phase} scope=verification revision=#{target[:revision]}" }
            { success: true, extension: extension_name, phase: phase, fn: fn, revision: target[:revision], scope: :verification }
          rescue IOError, SystemCallError, Timeout::Error => e
            handle_exception(e, level: :warn, operation: :wire_extension)
            { success: false, reason: :registration_unavailable }
          end

          # These operations change only this process's verification records.
          def unwire_extension(extension_name:, **)
            entry = wiring_registry.delete(extension_name)
            unless entry
              log.debug { "operation=unwire_extension extension=#{extension_name} decision=skip reason=not_wired" }
              return { success: false, reason: :not_wired }
            end

            log.info "operation=unwire_extension extension=#{extension_name} phase=#{entry[:target][:phase]} scope=verification"

            { success: true, extension: extension_name, unwired_phase: entry[:target][:phase], scope: :verification }
          end

          def disable_extension(extension_name:, **)
            disabled = wiring_registry.compute_if_present(extension_name) { |entry| entry.merge(enabled: false).freeze }
            unless disabled
              log.debug { "operation=disable_extension extension=#{extension_name} decision=skip reason=not_wired" }
              return { success: false, reason: :not_wired }
            end

            log.info "operation=disable_extension extension=#{extension_name} phase=#{disabled[:target][:phase]} scope=verification status=disabled"
            { success: true, extension: extension_name, status: :disabled, scope: :verification }
          end

          def enable_extension(extension_name:, **)
            registry = wiring_registry
            entry = registry[extension_name]
            unless entry
              log.debug { "operation=enable_extension extension=#{extension_name} decision=skip reason=not_wired" }
              return { success: false, reason: :not_wired }
            end
            unless registered?(entry: entry)
              log.warn "operation=enable_extension extension=#{extension_name} decision=reject reason=stale_registration"
              return { success: false, reason: :stale_registration }
            end

            enabled = entry.merge(enabled: true).freeze
            unless registry.replace_pair(extension_name, entry, enabled)
              log.debug { "operation=enable_extension extension=#{extension_name} decision=skip reason=registration_changed" }
              return { success: false, reason: :not_wired }
            end

            log.info "operation=enable_extension extension=#{extension_name} phase=#{enabled[:target][:phase]} scope=verification status=enabled"
            { success: true, extension: extension_name, status: :enabled, scope: :verification }
          end

          def wiring_status(**)
            entries = wiring_registry.each_pair.to_h
            live = entries.select { |_, entry| registered?(entry: entry) }
            log.debug { "operation=wiring_status scope=verification registered=#{entries.size} live=#{live.size} stale=#{entries.size - live.size}" }
            {
              success: true, scope: :verification, wired_count: live.size, enabled_count: live.count { |_, entry| entry[:enabled] },
              extensions: live.transform_values { |entry| entry[:target].slice(:phase, :fn).merge(entry.slice(:enabled, :wired_at)) }
            }
          end

          def rewire_all(**)
            unless Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.available?
              log.debug { 'operation=rewire_all scope=verification decision=skip reason=gaia_not_available' }
              return { success: false, reason: :gaia_not_available }
            end

            entries = wiring_registry.each_pair.to_h
            missing = entries.reject { |_, entry| registered?(entry: entry) }.keys
            if missing.empty?
              log.debug { "operation=rewire_all scope=verification checked=#{entries.size} unavailable=0" }
            else
              log.warn "operation=rewire_all scope=verification checked=#{entries.size} reason=stale_registration extensions=#{missing.join(',')}"
            end
            { success: missing.empty?, scope: :verification, checked: entries.size, unavailable: missing }
          end

          private

          # Constructors are optional. Concurrent first calls share one map
          # until it is published on this receiver, then drop the temporary key.
          def wiring_registry
            return @wiring_registry if @wiring_registry

            @wiring_registry = INITIAL_REGISTRIES.compute_if_absent(object_id) { @wiring_registry || Concurrent::Map.new }
            INITIAL_REGISTRIES.delete_pair(object_id, @wiring_registry)
            @wiring_registry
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
