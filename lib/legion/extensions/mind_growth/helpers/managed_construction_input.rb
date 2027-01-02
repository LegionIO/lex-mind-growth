# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/project_custody'
require 'legion/extensions/mind_growth/helpers/assessment_input'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Prepare neutral source/input material for the original owner's
        # explicit request creation/revision. This method admits no operation.
        module ManagedConstructionInput
          include Legion::Extensions::MindGrowth::Helpers::ProjectCustody

          def construction_input(project_ref:, request_ref:, **)
            custody = resolve_project_custody(project_ref: project_ref, request_ref: request_ref)
            return held(custody[:reason]) unless custody[:success]

            adoption = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new
            selection = adoption.pending_selection
            return held(selection[:reason] || :selected_source_unavailable) unless selection[:success]
            return held(:managed_execution_descriptor_required) unless selection[:classification] == 'managed_assessment'

            ready = construction_selected_descriptor(adoption: adoption, selection: selection, project_ref: project_ref, request_ref: request_ref)
            return held(ready[:reason]) unless ready[:success]

            assignment = custody[:owner].initial_assignment(project_ref: project_ref, request_ref: request_ref, task_context: custody[:task_context])
            return held(assignment[:reason] || :observation_assignment_required) unless assignment[:success]
            return held(:observation_assignment_required) unless assignment.dig(:assignment, :action) == 'observe'

            construction_material_projection(custody: custody, selection: selection, descriptor: ready[:execution_descriptor],
                                             assignment: assignment[:assignment])
          rescue Legion::JSON::ParseError, Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected, IOError, SystemCallError, SecurityError => e
            handle_exception(e, level: :warn, operation: :prepare_selected_construction_input)
            held(:selected_material_unavailable)
          end

          private

          def construction_selected_descriptor(adoption:, selection:, project_ref:, request_ref:, **)
            snapshot = adoption.snapshot(reference: selection[:reference], current: true)
            return held(:selected_source_changed) unless snapshot && snapshot[:reference] == selection[:reference]

            producers = adoption.producer_requests(reference: selection[:reference])
            return held(:selected_producer_unavailable) unless producers.is_a?(Array)
            if producers.any? { |producer| producer[:project_ref] == project_ref && producer[:request_ref] == request_ref }
              return held(:selected_producer_request_completed)
            end

            ready = adoption.load_selected
            unless ready[:success] && ready[:descriptor_ready] == true && ready[:reference] == snapshot[:reference]
              return held(ready[:reason] || :selected_source_unavailable)
            end

            ready
          end

          def construction_material_projection(custody:, selection:, descriptor:, assignment:, **)
            manifest = descriptor[:manifest]
            declared = assignment[:exec_manifest]
            unless declared.is_a?(Hash) && %i[entry receiver method calling_convention].all? { |key| declared[key] == manifest[key] } &&
                   assignment[:runtime] == descriptor[:runtime]
              return held(:selected_invocation_mismatch)
            end

            rows = construction_source_materials(manifest: manifest, declared: declared)
            return held(:selected_source_contract_unavailable) unless rows

            material = custody[:owner].read_material(scope_ref: custody[:original][:scope_ref], operation_id: assignment[:operation_id],
                                                     reference: assignment[:public_input_ref], digest: assignment[:public_input_digest],
                                                     role: 'public_input', task_context: custody[:task_context])
            return held(material[:reason] || :public_input_unavailable) unless material[:success]

            bytes = material[:material]
            return held(:public_input_changed) unless bytes.is_a?(String) && Digest::SHA256.hexdigest(bytes) == assignment[:public_input_digest]

            value = Legion::Extensions::MindGrowth::Helpers::AssessmentInput.decode(
              bytes: bytes, max_bytes: settings[:canary_limits][:input_bytes], max_depth: settings[:assessment_limits][:json_depth]
            )
            return held(:public_input_invalid) unless value.is_a?(Hash)

            entries, initial = rows
            initial << { reference: assignment[:public_input_ref], role: 'public_input', bytes: bytes }
            custody[:original].slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref).merge(
              success: true, status: :prepared, selection: selection[:reference], source_set_sha256: selection[:source_set_sha256],
              execution_source_set_digest: descriptor[:source_set_digest], exec_manifest: manifest.except(:entries).merge(entries: entries),
              runtime: descriptor[:runtime], public_input: bytes, input_digest: assignment[:public_input_digest], material_updates: initial,
              use_state: :unknown
            )
          end

          def construction_source_materials(manifest:, declared:, **)
            return unless manifest[:entries].is_a?(Array) && declared[:entries].is_a?(Array)

            initial = []
            entries = manifest[:entries].map do |entry|
              slots = declared[:entries].select { |slot| slot[:path] == entry[:path] && slot[:role] == entry[:role] }
              next unless slots.one? && slots.first[:material_ref].is_a?(String)

              initial << { reference: slots.first[:material_ref], role: entry[:role], bytes: entry[:bytes] }
              entry.except(:bytes).merge(material_ref: slots.first[:material_ref])
            end
            [entries, initial] if entries.all? && entries.size == declared[:entries].size
          end
        end
      end
    end
  end
end
