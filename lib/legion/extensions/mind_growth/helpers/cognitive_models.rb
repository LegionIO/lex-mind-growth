# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module CognitiveModels
          module_function

          MODELS = {
            global_workspace: {
              name:        'Global Workspace Theory (Baars)',
              required:    %i[attention global_workspace broadcasting working_memory consciousness],
              description: 'Conscious access via global broadcasting to specialized processors'
            },
            free_energy:      {
              name:        'Free Energy Principle (Friston)',
              required:    %i[prediction free_energy predictive_coding belief_revision active_inference error_monitoring],
              description: 'Minimize surprise through predictive models and active inference'
            },
            dual_process:     {
              name:        'Dual Process Theory (Kahneman)',
              required:    %i[intuition dual_process inhibition executive_function cognitive_control],
              description: 'System 1 (fast/automatic) vs System 2 (slow/deliberate) processing'
            },
            somatic_marker:   {
              name:        'Somatic Marker Hypothesis (Damasio)',
              required:    %i[emotion somatic_marker interoception appraisal embodied_simulation],
              description: 'Emotion-cognition integration for decision making'
            },
            working_memory:   {
              name:        'Working Memory Model (Baddeley)',
              required:    %i[working_memory episodic_buffer attention executive_function cognitive_load],
              description: 'Multi-component model with central executive and slave systems'
            }
          }.freeze

          # These capabilities are implemented as operations inside a larger
          # subsystem, not as standalone extensions. Match the complete set of
          # registered operations before considering the interface present.
          REGISTERED_OPERATIONS = {
            'Legion::Extensions::Agentic::Integration::GlobalWorkspace::Runners::GlobalWorkspace' => {
              broadcasting:  %i[submit_for_broadcast run_competition current_broadcast].freeze,
              consciousness: %i[query_consciousness].freeze
            }.freeze,
            'Legion::Extensions::Agentic::Inference::PredictiveCoding::Runners::PredictiveCoding' => {
              active_inference: %i[register_active_inference resolve_active_inference].freeze
            }.freeze
          }.freeze

          def profile(existing_extensions: nil, **)
            names = existing_extensions || subsystem_inventory
            return { total_extensions: 0, inventory_source: :unavailable, registered: {}, models: [] } unless names

            registered = existing_extensions.nil? ? registered_operations : {}
            models = gap_analysis(existing_extensions: names | registered.keys)
            if existing_extensions.nil?
              # A package may be intentionally absent from this node. Its missing
              # live handle is not evidence that a replacement should be built.
              unknown = REGISTERED_OPERATIONS.values.flat_map(&:keys) - registered.keys
              models.each do |model|
                model[:unverified] = model[:missing] & unknown
                model[:missing] -= model[:unverified]
              end
            end
            {
              total_extensions: names.size,
              inventory_source: existing_extensions.nil? ? :catalog : :supplied,
              registered:       registered,
              models:           models
            }
          end

          def subsystem_inventory
            # Self supplies the optional capability catalog. An incomplete
            # host scan alone cannot establish that an interface is missing.
            return unless defined?(Legion::Extensions::Agentic::Self::Metacognition::Helpers::Constants::SUBSYSTEMS)

            catalog = Legion::Extensions::Agentic::Self::Metacognition::Helpers::Constants::SUBSYSTEMS
            catalog unless catalog.empty?
          end
          private_class_method :subsystem_inventory

          # Positional callers include the existing standalone analyzer.
          def gap_analysis(entries = nil, existing_extensions: entries, **)
            existing_names = existing_extensions.filter_map { |entry| subsystem_name(entry: entry) }
            MODELS.map do |key, model|
              missing  = model[:required].reject { |name| existing_names.include?(name.to_s) }
              coverage = 1.0 - (missing.size.to_f / model[:required].size)
              {
                model:          key,
                name:           model[:name],
                coverage:       coverage.round(2),
                missing:        missing,
                total_required: model[:required].size
              }
            end
          end

          def recommend_from_gaps(entries = nil, gap_results: entries, **)
            gap_results.flat_map { |g| g[:missing] }.tally.sort_by { |_, count| -count }.map(&:first)
          end

          def subsystem_name(entry:)
            name = entry.is_a?(Hash) ? entry[:module_name] || entry[:name] || entry[:extension_name] : entry
            return unless name.is_a?(String) || name.is_a?(Symbol)

            name.to_s.split('::').last.to_s.delete_prefix('lex-').tr('-', '_').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
          end
          private_class_method :subsystem_name

          def registered_operations
            # Standalone analyzers and hosts before nested registration do not
            # supply runtime handles. Never infer availability from a loaded gem.
            return {} unless defined?(Legion::Extensions.extension_handle)

            Legion::Extensions.find_extensions.each_with_object({}) do |entry, found|
              next unless entry[:tool_components] && Legion::Extensions.extension_handle(entry[:gem_name])&.dispatchable?

              entry[:tool_components].each do |component|
                component.runners.each_value do |runner|
                  mapping = REGISTERED_OPERATIONS[runner[:runner_class]]
                  next unless mapping

                  mapping.each do |name, methods|
                    next unless methods.all? { |method| runner.fetch(:class_methods).key?(method) }

                    found[name] = { runner_class: runner[:runner_class], functions: methods }
                  end
                end
              end
            end
          end
          private_class_method :registered_operations
        end
      end
    end
  end
end
