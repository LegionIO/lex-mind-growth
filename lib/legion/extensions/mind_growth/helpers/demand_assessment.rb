# frozen_string_literal: true

require 'legion/settings/helper'
require 'legion/extensions/mind_growth/helpers/assessment_input'
require 'legion/extensions/mind_growth/helpers/project_custody'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Deterministic advice over original receipts. This path does not
        # reserve a trial, import qualification, construct, or select code.
        module DemandAssessment
          include Legion::Extensions::MindGrowth::Helpers::ProjectCustody

          CHECK_RESULTS = %w[pass fail unknown].freeze
          CHECK_KEYS = %i[clause_id result proof_ref].freeze
          UNCHECKED_KINDS = %w[coverage commission].freeze
          DIRECT_KINDS = %w[operation_fit defect].freeze
          DEFAULT_BASIS = %w[measured declared_contract].freeze
          BASIS_BY_KIND = { 'defect' => ['measured'].freeze, 'coverage' => ['scoped_search'].freeze,
                            'commission' => ['commissioned_alternative'].freeze }.freeze
          OPERATION_KEYS = %i[extension runner function].freeze
          CHECK_RECORD_KINDS = %w[assessment_check assessment_evidence].freeze
          NATIVE_BINDING_KEYS = %i[project_ref request_ref request_revision request_digest scope_ref custody].freeze
          CLOSED_STATES = %w[closed withdrawn].freeze
          REQUEST_KEYS = %i[schema_version kind need_ref need_revision scope_ref scope_revision obligation source_manifest_ref output_area_ref
                            parent search evidence reconsideration limits].freeze
          DIMENSIONS = %w[input_shape input_meaning output_shape output_meaning effects units state_order disclosure resources].freeze
          EVIDENCE_KINDS = %w[operation_fit workflow_fit composition_fit defect coverage commission].freeze
          EVENTS = %w[inventory_changed availability_changed behavior_evidence_changed cost_evidence_changed criteria_supplied parent_verified
                      owner_reopened].freeze
          HEX = /\A[0-9a-f]{64}\z/
          REFERENCE = /\Apreparation:([0-9a-f]{16}):([0-9a-f]{64})\z/

          def assess_request(request:, inventory:, original_request: nil, **)
            @assessment_record = nil
            @assessment_request_digest = nil
            @assessment_original_request = original_request
            @assessment_scope = nil
            @assessment_request = request
            @assessment_inventory = inventory
            @assessment_references = {}
            @assessment_limits = assessment_limits(request: request)
            validate_assessment_request(request: request)
            @assessment_request_digest = digest(value: request)
            terminal = terminal_assessment
            return terminal if terminal

            return assessment_result(reason: 'evidence_unavailable') unless assessment_origin_current?(original: original_request)

            validate_assessment_inventory(inventory: inventory)
            domain = assessment_reference(reference: request[:search][:domain_ref])
            unless assessment_bound_record?(record: domain) && domain[:record_kind] == 'assessment_domain'
              return assessment_result(reason: 'evidence_unavailable')
            end

            @assessment_scope = domain.dig(:payload, :catalog_scope)
            return assessment_result(reason: 'evidence_unavailable') unless @assessment_scope.is_a?(Hash)

            calculated = if request[:obligation][:clauses].empty?
                           assessment_result(reason: 'independent_criteria_required')
                         else
                           calculate_assessment(domain: domain)
                         end
            return assessment_result(reason: 'stale_inventory') unless assessment_inventory_current?
            return assessment_result(reason: 'evidence_unavailable') unless assessment_origin_current?(original: original_request)
            return assessment_result(reason: 'evidence_unavailable') unless assessment_references_current?

            publish_assessment(result: calculated)
          rescue Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected => e
            handle_exception(e, level: :warn, operation: :assess_growth_demand)
            assessment_result(reason: e.reason.to_s, refused: true)
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :assess_growth_demand)
            assessment_result(reason: 'evidence_unavailable')
          end

          private

          def terminal_assessment(**)
            return unless assessment_terminal?

            @assessment_inventory = nil
            reason = @assessment_request[:reconsideration][:state] == 'paused' ? 'paused' : 'withdrawn'
            result = assessment_result(reason: reason)
            return result unless assessment_origin_current?(original: @assessment_original_request)

            publish_assessment(result: result)
          end

          def assessment_terminal?(**)
            state = @assessment_request.dig(:reconsideration, :state)
            CLOSED_STATES.include?(state) || state == 'paused'
          end

          def assessment_reject(message:, reason: :invalid_request, **)
            raise Legion::Extensions::MindGrowth::Helpers::AssessmentInput::Rejected.new(message: message, reason: reason)
          end

          def assessment_limits(request:, **)
            defaults = settings[:assessment_limits]
            overrides = request.is_a?(Hash) && request[:limits].is_a?(Hash) ? request[:limits] : {}
            assessment_reject(message: 'Invalid assessment limits') unless defaults.is_a?(Hash) && (overrides.keys - defaults.keys).empty?
            defaults.to_h do |key, installed|
              value = overrides.fetch(key, installed)
              zero = %i[model_requests model_output_bytes].include?(key)
              valid = installed.is_a?(Integer) && value.is_a?(Integer) && value <= installed && (zero ? installed.zero? && value.zero? : value.positive?)
              assessment_reject(message: 'Invalid assessment limit') unless valid
              [key, value]
            end
          end

          def bounded_assessment_value(value:, portable: false, **)
            Legion::Extensions::MindGrowth::Helpers::AssessmentInput.validate(value: value,
                                                                              max_bytes: @assessment_limits[portable ? :result_bytes : :request_bytes],
                                                                              max_depth: @assessment_limits[:json_depth],
                                                                              symbol_keys: !portable, symbol_values: portable)
          end

          def assessment_keys?(value:, keys:, **)
            value.is_a?(Hash) && value.keys.all?(Symbol) && value.keys.sort == keys.sort
          end

          def assessment_text?(value:, limit:, empty: false, **)
            value.is_a?(String) && (empty || !value.empty?) && value.bytesize <= limit
          end

          def assessment_reference_shape?(value:, **)
            assessment_keys?(value: value, keys: %i[reference sha256]) && value[:reference].is_a?(String) &&
              REFERENCE.match?(value[:reference]) && value[:sha256].is_a?(String) && HEX.match?(value[:sha256])
          end

          def validate_assessment_request(request:, **)
            assessment_reject(message: 'Assessment request must be a Hash') unless request.is_a?(Hash)
            assessment_reject(message: 'Unsupported assessment schema', reason: :unsupported_schema) unless request[:schema_version] == 1
            bounded_assessment_value(value: request)
            if json_dump(request).bytesize > @assessment_limits[:request_bytes]
              assessment_reject(message: 'Assessment byte limit exceeded', reason: :resource_limit)
            end
            assessment_reject(message: 'Invalid assessment request identity') unless valid_assessment_identity?(request: request)
            validate_assessment_obligation(obligation: request[:obligation])
            validate_assessment_parent(request: request)
            validate_assessment_search(search: request[:search])
            validate_assessment_events(value: request[:reconsideration])
            validate_assessment_evidence_collection(evidence: request[:evidence], clauses: request[:obligation][:clauses])
          end

          def valid_assessment_identity?(request:, **)
            assessment_keys?(value: request, keys: REQUEST_KEYS) && request[:kind] == 'technical_need' &&
              %i[need_ref scope_ref].all? { |key| assessment_text?(value: request[key], limit: 256) } &&
              %i[need_revision scope_revision].all? { |key| request[key].is_a?(Integer) && request[key].positive? }
          end

          def validate_assessment_obligation(obligation:, **)
            valid = assessment_keys?(value: obligation, keys: %i[description clauses check_ref behavior_ref]) &&
                    assessment_text?(value: obligation[:description], limit: 4096, empty: true) && obligation[:clauses].is_a?(Array) &&
                    (obligation[:check_ref].nil? || assessment_reference_shape?(value: obligation[:check_ref])) &&
                    (obligation[:behavior_ref].nil? || assessment_text?(value: obligation[:behavior_ref], limit: 256))
            assessment_reject(message: 'Invalid independent obligation') unless valid
            clauses = obligation[:clauses]
            assessment_reject(message: 'Assessment clause limit exceeded', reason: :resource_limit) if clauses.size > @assessment_limits[:clauses]
            valid = clauses.all? { |clause| valid_assessment_clause?(clause: clause) }
            assessment_reject(message: 'Invalid independent clauses') unless valid && clauses.map { |clause| clause[:id] }.uniq.size == clauses.size
          end

          def valid_assessment_clause?(clause:, **)
            assessment_keys?(value: clause, keys: %i[id dimension requirement]) && assessment_text?(value: clause[:id], limit: 64) &&
              DIMENSIONS.include?(clause[:dimension]) && assessment_text?(value: clause[:requirement], limit: 512)
          end

          def validate_assessment_parent(request:, **)
            %i[source_manifest_ref output_area_ref].each do |key|
              assessment_reject(message: 'Invalid immutable reference') unless request[key].nil? || assessment_reference_shape?(value: request[key])
            end
            parent = request[:parent]
            valid = assessment_keys?(value: parent, keys: %i[state reference]) && %w[present absent unknown].include?(parent[:state]) &&
                    (parent[:state] == 'unknown' ? parent[:reference].nil? : assessment_reference_shape?(value: parent[:reference]))
            assessment_reject(message: 'Invalid assessment parent') unless valid
          end

          def validate_assessment_evidence_collection(evidence:, clauses:, **)
            assessment_reject(message: 'Invalid assessment evidence') unless evidence.is_a?(Array)
            assessment_reject(message: 'Assessment evidence limit exceeded', reason: :resource_limit) if evidence.size > @assessment_limits[:evidence_rows]
            evidence.each { |row| validate_assessment_evidence(row: row, clauses: clauses) }
            assessment_reject(message: 'Duplicate assessment evidence') unless evidence.map { |row| row[:id] }.uniq.size == evidence.size
          end

          def validate_assessment_search(search:, **)
            valid = assessment_keys?(value: search, keys: %i[catalog_revision domain_ref considered_operations considered_workflows excluded]) &&
                    assessment_text?(value: search[:catalog_revision], limit: 256) && assessment_reference_shape?(value: search[:domain_ref])
            assessment_reject(message: 'Invalid finite search domain') unless valid
            %i[considered_operations considered_workflows].each do |key|
              rows = search[key]
              unless rows.is_a?(Array) && rows.uniq.size == rows.size && rows.all? { |item| item.is_a?(String) && HEX.match?(item) }
                assessment_reject(message: 'Invalid considered subjects')
              end
            end
            valid = search[:excluded].is_a?(Array) && search[:excluded].all? { |row| valid_assessment_exclusion?(row: row) }
            assessment_reject(message: 'Invalid search exclusions') unless valid
          end

          def valid_assessment_exclusion?(row:, **)
            assessment_keys?(value: row, keys: %i[subject_key reason]) && row[:subject_key].is_a?(String) && HEX.match?(row[:subject_key]) &&
              assessment_text?(value: row[:reason], limit: 512)
          end

          def validate_assessment_events(value:, **)
            valid = assessment_keys?(value: value, keys: %i[state welcome events]) && %w[open paused closed withdrawn].include?(value[:state]) &&
                    [true, false].include?(value[:welcome]) && value[:events].is_a?(Array)
            assessment_reject(message: 'Invalid reconsideration state') unless valid
            if value[:events].size > @assessment_limits[:reconsideration_events]
              assessment_reject(message: 'Assessment event limit exceeded', reason: :resource_limit)
            end
            valid = value[:events].all? { |event| valid_assessment_event?(event: event) }
            assessment_reject(message: 'Invalid reconsideration event') unless valid
          end

          def valid_assessment_event?(event:, **)
            return false unless assessment_keys?(value: event, keys: %i[kind subject_ref after_revision]) && EVENTS.include?(event[:kind]) &&
                                assessment_text?(value: event[:subject_ref], limit: 256)

            revision = event[:after_revision]
            revision.nil? || revision.is_a?(String) || (revision.is_a?(Integer) && revision.positive?)
          end

          def validate_assessment_evidence(row:, clauses:, **)
            assessment_reject(message: 'Invalid independent evidence row') unless valid_assessment_evidence_header?(row: row)
            vector = row[:source_vector]
            validate_assessment_vector(vector: vector)
            assessment_reject(message: 'Invalid independent evidence basis') unless BASIS_BY_KIND.fetch(row[:kind], DEFAULT_BASIS).include?(row[:basis])
            if UNCHECKED_KINDS.include?(row[:kind])
              assessment_reject(message: 'Invalid coverage or commission checks') unless row[:checks].empty? && row[:links].empty?
              return
            end
            valid = row[:checks].all? { |check| valid_assessment_check?(check: check) } &&
                    row[:checks].map { |check| check[:clause_id] }.sort == clauses.map { |clause| clause[:id] }.sort
            assessment_reject(message: 'Invalid independently checked clauses') unless valid
            return unless DIRECT_KINDS.include?(row[:kind]) && (vector.size != 1 || vector.first[:subject_key] != row[:subject_key] || row[:links].any?)

            assessment_reject(message: 'Invalid direct evidence membership')
          end

          def valid_assessment_evidence_header?(row:, **)
            assessment_keys?(value: row, keys: %i[id kind subject_key source_vector checks links proof_refs basis]) &&
              assessment_text?(value: row[:id], limit: 128) && EVIDENCE_KINDS.include?(row[:kind]) && assessment_hex?(value: row[:subject_key]) &&
              row[:source_vector].is_a?(Array) && row[:checks].is_a?(Array) && row[:links].is_a?(Array) &&
              valid_assessment_proof_refs?(references: row[:proof_refs])
          end

          def assessment_hex?(value:, **)
            value.is_a?(String) && HEX.match?(value)
          end

          def valid_assessment_proof_refs?(references:, **)
            references.is_a?(Array) && references.any? && references.uniq.size == references.size &&
              references.all? { |ref| assessment_reference_shape?(value: ref) }
          end

          def validate_assessment_vector(vector:, **)
            valid = vector.all? do |member|
              assessment_keys?(value: member, keys: %i[subject_key source_digest]) && member.values.all? { |value| assessment_hex?(value: value) }
            end
            valid &&= vector.uniq.size == vector.size && vector == vector.sort_by { |member| member[:subject_key] }
            assessment_reject(message: 'Invalid evidence source vector') unless valid
          end

          def valid_assessment_check?(check:, **)
            return false unless assessment_keys?(value: check, keys: CHECK_KEYS) && check[:clause_id].is_a?(String) && CHECK_RESULTS.include?(check[:result])

            (check[:result] == 'unknown' && check[:proof_ref].nil?) || assessment_reference_shape?(value: check[:proof_ref])
          end

          def validate_assessment_inventory(inventory:, **)
            assessment_reject(message: 'Unsupported inventory schema', reason: :unsupported_schema) unless inventory.is_a?(Hash) && inventory[:version] == 1
            bounded_assessment_value(value: inventory, portable: true)
            unless %i[operations offers workflows unavailable reasons].all? { |key| inventory[key].is_a?(Array) }
              assessment_reject(message: 'Invalid native inventory')
            end
            unless inventory[:operations].all? { |row| valid_assessment_operation?(row: row) } &&
                   inventory[:workflows].all? { |row| valid_assessment_workflow?(row: row) }
              assessment_reject(message: 'Invalid native inventory subjects')
            end
            if inventory[:operations].size > @assessment_limits[:inventory_operations] || inventory[:workflows].size > @assessment_limits[:inventory_workflows]
              assessment_reject(message: 'Assessment inventory limit exceeded', reason: :resource_limit)
            end
          end

          def valid_assessment_operation?(row:, **)
            row.is_a?(Hash) && OPERATION_KEYS.all? { |key| row[key].is_a?(String) } && row[:source].is_a?(Hash)
          end

          def valid_assessment_workflow?(row:, **)
            row.is_a?(Hash) && row[:chain].is_a?(Hash) && row[:relationships].is_a?(Array) && row[:relationships].all?(Hash)
          end

          def assessment_result(reason:, refused: false, **details)
            request = @assessment_request.is_a?(Hash) ? @assessment_request : {}
            disposition = details.fetch(:disposition, 'wait')
            identity = assessment_result_identity(request: request, refused: refused)
            result = { schema_version: 1, success: !refused, status: assessment_result_status(disposition: disposition, refused: refused),
                       disposition: disposition,
              options: details.fetch(:options, []), need_ref: identity[:need_ref], need_revision: identity[:need_revision], scope_ref: identity[:scope_ref],
              scope_revision: identity[:scope_revision], request_digest: @assessment_request_digest, inventory_revision: assessment_inventory_revision,
              basis: details[:basis], selected_subject_key: details[:selected_subject_key], evidence_refs: details.fetch(:evidence_refs, []).uniq,
              unresolved: details.fetch(:unresolved, []), reason: reason, reconsideration: assessment_result_events(request: request, refused: refused) }
            refused ? result : assessment_reconsideration(result: result)
          end

          def assessment_result_identity(request:, refused:, **)
            identity = request.slice(:need_ref, :need_revision, :scope_ref, :scope_revision)
            return identity unless refused

            identity.transform_values { |value| value if assessment_small_identity?(value: value) }
          end

          def assessment_small_identity?(value:, **)
            return value.positive? && value.bit_length <= 4096 if value.is_a?(Integer)

            value.is_a?(String) && value.bytesize <= 256 && value.dup.force_encoding(Encoding::UTF_8).valid_encoding?
          end

          def assessment_inventory_revision(**)
            revision = @assessment_inventory.is_a?(Hash) && @assessment_inventory[:catalog_revision]
            revision if revision.is_a?(String) && revision.bytesize <= 256 && revision.dup.force_encoding(Encoding::UTF_8).valid_encoding?
          end

          def assessment_result_status(disposition:, refused:, **)
            return 'refused' if refused

            %w[reuse compose repair create].include?(disposition) ? 'assessed' : 'held'
          end

          def assessment_result_events(request:, refused:, **)
            return { state: 'paused', welcome: false, events: [] } if refused

            request[:reconsideration] || { state: 'paused', welcome: false, events: [] }
          end

          def assessment_reconsideration(result:, **)
            return result unless result[:status] == 'held'
            return result if CLOSED_STATES.include?(@assessment_request.dig(:reconsideration,
                                                                            :state)) || @assessment_request.dig(:reconsideration, :state) == 'paused'
            return result unless @assessment_request.dig(:reconsideration, :welcome) == true

            kind = case result[:reason]
                   when 'stale_inventory', 'incomplete_inventory' then 'inventory_changed'
                   when 'semantic_evidence_required', 'composition_evidence_required' then 'behavior_evidence_changed'
                   when 'parent_unknown' then 'parent_verified'
                   when 'resource_limit' then 'cost_evidence_changed'
                   when 'evidence_unavailable', 'source_unavailable' then 'availability_changed'
                   else 'criteria_supplied'
                   end
            request = @assessment_request
            inventory_event = kind == 'inventory_changed'
            event = { kind: kind, subject_ref: inventory_event ? request[:scope_ref] : request[:need_ref],
                      after_revision: inventory_event ? result[:inventory_revision] : assessment_evidence_revision }
            events = (request[:reconsideration][:events] + [event]).uniq
            assessment_reject(message: 'Assessment event limit exceeded', reason: :resource_limit) if events.size > @assessment_limits[:reconsideration_events]
            result.merge(reconsideration: request[:reconsideration].merge(events: events))
          end

          def assessment_evidence_revision(**)
            request = @assessment_request
            value = request.slice(:need_revision, :scope_revision, :obligation, :evidence, :parent, :source_manifest_ref, :output_area_ref, :limits)
            value[:references] = @assessment_references.transform_values { |entry| entry[:sha256] }
            value[:effective_limits] = @assessment_limits
            digest(value: value)
          end
        end
      end
    end
  end
end

require 'legion/extensions/mind_growth/helpers/demand_assessment_receipts'
require 'legion/extensions/mind_growth/helpers/demand_assessment_calculation'
