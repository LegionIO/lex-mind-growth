# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module DemandAssessment
          def inventory_for_request(request:, **)
            @assessment_request = request
            @assessment_references = {}
            @assessment_limits = assessment_limits(request: request)
            validate_assessment_request(request: request)
            domain = assessment_reference(reference: request[:search][:domain_ref])
            unless assessment_bound_record?(record: domain) && domain.dig(:payload, :catalog_scope).is_a?(Hash) && defined?(Legion::Extensions::Catalog::Registry)
              return { success: false, reason: :evidence_unavailable }
            end

            { success: true, inventory: Legion::Extensions::Catalog::Registry.operation_snapshot(scope: domain[:payload][:catalog_scope]) }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected => e
            handle_exception(e, level: :warn, operation: :read_assessment_inventory)
            { success: false, reason: :evidence_unavailable }
          end

          def assessment_records(**)
            root = File.join(@root, 'contract-preparation')
            return { success: true, count: 0, records: [] } unless File.directory?(root)

            limits = settings[:assessment_limits]
            paths = []
            Dir.each_child(root) do |name|
              next unless name.match?(/\A[0-9a-f]{16}-[0-9a-f]{64}\.json\z/)
              return { success: false, reason: :resource_limit, count: nil, records: [] } if paths.size >= limits[:evidence_rows] + limits[:proof_refs]

              paths << File.join(root, name)
            end
            records = paths.sort.filter_map do |path|
              record = read_record(path: path, max_bytes: limits[:result_bytes], max_depth: limits[:json_depth])
              return { success: false, reason: :evidence_unavailable, count: nil, records: [] } unless record
              next unless record[:record_kind] == 'demand_assessment'

              name = File.basename(path, '.json').split('-', 2)
              { assessment: record[:assessment], evidence_revision: record[:evidence_revision],
                original_request: managed_original_request(record: record),
                reference: { reference: "preparation:#{name[0]}:#{name[1]}", sha256: record[:record_sha256] }, result: nil, used: nil }
            end
            { success: true, count: records.size, records: records }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected => e
            handle_exception(e, level: :warn, operation: :read_growth_assessments)
            { success: false, reason: :evidence_unavailable, count: nil, records: [] }
          end

          private

          def managed_original_request(record:, **)
            original = record[:original_request]
            return unless original.is_a?(Hash)

            original.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref, :operation_id,
                           :material_ref, :material_digest, :custody)
          end

          def assessment_reference(reference:, **)
            return unless assessment_reference_shape?(value: reference)

            key = reference[:reference]
            saved = @assessment_references[key]
            return saved[:record] if saved && saved[:sha256] == reference[:sha256]
            return if saved

            if @assessment_references.size >= @assessment_limits[:proof_refs]
              assessment_reject(message: 'Assessment proof limit exceeded', reason: :resource_limit)
            end
            match = REFERENCE.match(key)
            path = File.join(@root, 'contract-preparation', "#{match[1]}-#{match[2]}.json")
            record = read_record(path: path, max_bytes: @assessment_limits[:request_bytes], max_depth: @assessment_limits[:json_depth], immutable: true)
            return unless record && record[:record_sha256] == reference[:sha256]

            @assessment_references[key] = { sha256: reference[:sha256], record: record }
            record
          end

          def assessment_bound_record?(record:, **)
            return false unless record.is_a?(Hash)
            return false unless %i[need_ref need_revision scope_ref scope_revision].all? { |key| record[key] == @assessment_request[key] }

            source = record[:source]
            return false unless source.is_a?(Hash) && assessment_text?(value: source[:owner], limit: 256) &&
                                assessment_text?(value: source[:reference], limit: 256) &&
                                %w[human external_evaluator operation_owner scoped_search requester local_owner].include?(source[:kind])

            record[:payload].is_a?(Hash) && record[:proof_sha256] == digest(value: record[:payload]) && source[:sha256] == record[:proof_sha256]
          end

          def assessment_origin_current?(original:, **)
            if assessment_reference_shape?(value: original)
              record = assessment_reference(reference: original)
              return assessment_bound_record?(record: record) && record[:payload] == @assessment_request &&
                     %w[human requester local_owner].include?(record.dig(:source, :kind))
            end
            original && native_assessment_origin_current?(original: original)
          end

          def native_assessment_origin_current?(original:, **)
            return false unless original.is_a?(Hash) && defined?(Legion::Extensions::Developer::Helpers::ProjectRequest)

            custody = resolve_project_custody(project_ref: original[:project_ref], request_ref: original[:request_ref])
            return false unless custody[:success]
            return false if original.key?(:custody) && original[:custody] != project_custody_identity(custody: custody)

            owner = custody[:owner]
            current = custody[:original]
            return false unless current[:success] && %i[project_ref request_ref request_revision request_digest scope_ref].all? do |key|
              current[key] == original[key]
            end
            return false unless current[:scope_ref] == @assessment_request[:scope_ref]

            return false unless native_assessment_material_declared?(current: current, original: original)

            material = owner.read_material(scope_ref: current[:scope_ref], operation_id: original[:operation_id], reference: original[:material_ref],
                                           digest: original[:material_digest], role: 'technical_need', task_context: custody[:task_context])
            return false unless material[:success] && material[:material].is_a?(String) && material[:material] == original[:material_bytes]

            decoded = Legion::Extensions::MindGrowth::Helpers::AssessmentInput.decode(bytes:     material[:material],
                                                                                      max_bytes: @assessment_limits[:request_bytes],
                                                                                      max_depth: @assessment_limits[:json_depth])
            decoded == @assessment_request && Digest::SHA256.hexdigest(material[:material]) == original[:material_digest]
          end

          def native_assessment_material_declared?(current:, original:, **)
            operation = current.dig(:request, :operations, original[:operation_id]&.to_sym)
            return false unless operation.is_a?(Hash)

            declared = current[:request].fetch(:materials, []).select do |item|
              item[:role] == 'technical_need' && item[:reference] == original[:material_ref] && item[:sha256] == original[:material_digest]
            end
            return false unless declared.one?

            allowed = [operation[:input_ref], *operation.fetch(:materials, []), *operation.fetch(:outputs, {}).values.map { |row| row[:reference] }]
            allowed.include?(original[:material_ref])
          end

          def assessment_inventory_current?
            return true if assessment_terminal?
            return false unless defined?(Legion::Extensions::Catalog::Registry)

            current = Legion::Extensions::Catalog::Registry.operation_snapshot(scope: @assessment_scope)
            validate_assessment_inventory(inventory: current)
            digest(value: current) == digest(value: @assessment_inventory)
          end

          def assessment_references_current?(**)
            @assessment_references.all? do |reference, expected|
              match = REFERENCE.match(reference)
              path = File.join(@root, 'contract-preparation', "#{match[1]}-#{match[2]}.json")
              record = read_record(path: path, max_bytes: @assessment_limits[:request_bytes], max_depth: @assessment_limits[:json_depth], immutable: true)
              record && record[:record_sha256] == expected[:sha256]
            end
          end

          def assessment_subjects
            operations = @assessment_inventory[:operations].to_h do |operation|
              source = operation[:source] || {}
              key = digest(value: [operation[:extension], operation[:runner], operation[:function], source[:gem], source[:revision], source[:digest]])
              [key, operation]
            end
            workflows = @assessment_inventory[:workflows].to_h { |workflow| [digest(value: workflow), workflow] }
            [operations, workflows]
          end
        end
      end
    end
  end
end
