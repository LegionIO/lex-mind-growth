# frozen_string_literal: true

require 'legion/extensions/mind_growth/settings'
require 'legion/settings/helper'
require 'legion/logging'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module PhaseAllocator
          extend Legion::Settings::Helper
          extend Legion::Logging::Helper

          @probe_lock = Mutex.new
          @revision = 0

          # The proposal store returns a mutable process-local object. Admit
          # only one explicit activation for that ID at a time.
          def self.claim!(proposal_id:, **)
            @probe_lock.synchronize do
              @activations ||= {}
              return false if @activations.key?(proposal_id)

              @activations[proposal_id] = true
            end
          end

          def self.release!(proposal_id:, **)
            @probe_lock.synchronize { @activations&.delete(proposal_id) }
          end

          # Only a co-located host supplies this operation. It owns the
          # registered phase and the isolated fixture used to measure it.
          def self.probe=(operation)
            raise ArgumentError, 'phase probe must be a Proc or nil' unless operation.nil? || operation.is_a?(Proc)

            revision = @probe_lock.synchronize do
              @probe = operation
              @revision += 1
            end
            log.info "operation=phase_probe status=#{operation ? :registered : :detached} revision=#{revision}"
            revision
          end

          def self.registration(phase:, run: false, expected_revision: nil, **)
            return { success: false, reason: :invalid_phase } unless valid_phase?(phase)
            return { success: false, reason: :disabled } unless settings[:enabled] == true

            operation, revision = @probe_lock.synchronize { [@probe, @revision] }
            return { success: false, reason: :stale_registration } if expected_revision && expected_revision != revision

            unless operation
              log.debug { "operation=phase_registration phase=#{phase} revision=#{revision} reason=gaia_not_available" }
              return { success: false, reason: :gaia_not_available }
            end

            value = operation.call(phase: phase, run: run)
            unless current?(revision: revision)
              log.warn "operation=phase_registration phase=#{phase} revision=#{revision} decision=reject reason=stale_registration"
              return { success: false, reason: :stale_registration }
            end
            return { success: false, reason: :phase_not_registered } unless registered?(value: value, phase: phase)
            return { success: false, reason: :invalid_response } if !run && value.key?(:result)

            record = value.slice(:phase, :ext, :runner, :fn, :extension_name)
            record[:extension_name] = record[:extension_name].dup.freeze
            record[:result] = value[:result] if run
            log.debug do
              "operation=phase_registration phase=#{phase} revision=#{revision} extension=#{record[:extension_name]} " \
                "runner=#{record[:runner]} function=#{record[:fn]} run=#{run}"
            end
            record.merge(success: true, revision: revision)
          end

          def self.current?(revision:, **)
            settings[:enabled] == true && @probe_lock.synchronize { !@probe.nil? && @revision == revision }
          end

          def self.available?(**)
            settings[:enabled] == true && @probe_lock.synchronize { !@probe.nil? }
          end

          def self.target(phase:, ext_module:, runner_module:, function:, extension_name: nil, **)
            record = registration(phase: phase)
            return record unless record[:success]
            return { success: false, reason: :phase_not_registered } if extension_name && record[:extension_name] != extension_name
            return { success: false, reason: :runner_not_found } unless record[:ext].to_s == ext_module.to_s && record[:runner].to_s == runner_module.to_s
            return { success: false, reason: :method_not_found, method: function } unless record[:fn].to_s == function.to_s

            record
          end

          def self.measure(target:, **)
            started_at = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            measured = registration(phase: target[:phase], run: true, expected_revision: target[:revision])
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started_at) * 1000
            return measured unless measured[:success]
            return { success: false, reason: :stale_registration } unless measured.except(:result) == target

            result = measured[:result]
            return { success: false, valid_response: true, reason: :runner_failed } if result == { success: false }
            return { success: false, valid_response: false, reason: :invalid_response } unless result == { success: true }

            { success: true, duration_ms: elapsed }
          end

          def self.registered?(value:, phase:, **)
            return false unless value.is_a?(Hash) && value[:phase] == phase
            return false unless (value.keys - %i[phase ext runner fn extension_name result]).empty?
            return false unless value[:extension_name].is_a?(String) && !value[:extension_name].strip.empty?

            value.values_at(:ext, :runner, :fn).all? { |name| name.is_a?(Symbol) && !name.to_s.empty? }
          end
          private_class_method :registered?

          # Maps cognitive categories to GAIA tick phases
          CATEGORY_PHASE_MAP = {
            perception:    :sensory_processing,
            attention:     :sensory_processing,
            emotion:       :emotional_evaluation,
            affect:        :emotional_evaluation,
            memory:        :memory_retrieval,
            knowledge:     :knowledge_retrieval,
            identity:      :identity_entropy_check,
            cognition:     :working_memory_integration,
            reasoning:     :working_memory_integration,
            safety:        :procedural_check,
            defense:       :procedural_check,
            prediction:    :prediction_engine,
            inference:     :prediction_engine,
            communication: :mesh_interface,
            social:        :mesh_interface,
            coordination:  :mesh_interface,
            motivation:    :action_selection,
            executive:     :action_selection,
            learning:      :memory_consolidation,
            consolidation: :memory_consolidation,
            introspection: :post_tick_reflection,
            self:          :post_tick_reflection,
            reflection:    :post_tick_reflection
          }.freeze

          # Dream cycle phase mappings
          DREAM_PHASE_MAP = {
            memory:        :memory_audit,
            association:   :association_walk,
            conflict:      :contradiction_resolution,
            curiosity:     :agenda_formation,
            consolidation: :consolidation_commit,
            knowledge:     :knowledge_promotion,
            reflection:    :dream_reflection,
            narrative:     :dream_narration
          }.freeze

          # Maps method name substrings to inferred GAIA phases for unknown categories
          METHOD_INFERENCE_MAP = [
            [%w[filter sense detect], :sensory_processing],
            [%w[predict forecast estimate],      :prediction_engine],
            [%w[reflect evaluate assess],        :post_tick_reflection],
            [%w[store retrieve recall],          :memory_retrieval],
            [%w[decide select choose],           :action_selection]
          ].freeze

          module_function

          def allocate_phase(category:, runner_methods: [])
            category_sym = category.to_s.downcase.to_sym

            # Check active phases first
            phase = CATEGORY_PHASE_MAP[category_sym]
            return { phase: phase, cycle: :active, confidence: :high } if phase

            # Try to infer from runner method names
            inferred = infer_from_methods(runner_methods)
            return inferred if inferred

            # Default to working_memory_integration (safest catch-all)
            { phase: :working_memory_integration, cycle: :active, confidence: :low }
          end

          def allocate_dream_phase(category:)
            category_sym = category.to_s.downcase.to_sym
            phase = DREAM_PHASE_MAP[category_sym]
            return { phase: phase, cycle: :dream, confidence: :high } if phase

            nil
          end

          def infer_from_methods(methods)
            method_names = methods.map(&:to_s)
            match = METHOD_INFERENCE_MAP.find do |keywords, _phase|
              method_names.any? { |m| keywords.any? { |kw| m.include?(kw) } }
            end
            return nil unless match

            { phase: match[1], cycle: :active, confidence: :medium }
          end

          def valid_phase?(phase)
            CATEGORY_PHASE_MAP.value?(phase) || DREAM_PHASE_MAP.value?(phase)
          end

          def phases_for_category(category)
            category_sym = category.to_s.downcase.to_sym
            results = []
            results << CATEGORY_PHASE_MAP[category_sym] if CATEGORY_PHASE_MAP.key?(category_sym)
            results << DREAM_PHASE_MAP[category_sym] if DREAM_PHASE_MAP.key?(category_sym)
            results.compact
          end
        end
      end
    end
  end
end
