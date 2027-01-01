# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module DemandAssessment
          private

          def calculate_assessment(domain:, **)
            request = @assessment_request
            return assessment_result(reason: 'stale_inventory') unless @assessment_inventory[:catalog_revision] == request[:search][:catalog_revision]

            operations, workflows = assessment_subjects
            domain_data = domain.dig(:payload, :domain)
            return assessment_result(reason: 'evidence_unavailable') unless domain_data.is_a?(Hash)

            %i[considered_operations considered_workflows excluded].each do |key|
              return assessment_result(reason: 'evidence_unavailable') unless domain_data[key] == request[:search][key]
            end
            return assessment_result(reason: 'stale_inventory') unless (request[:search][:considered_operations] - operations.keys).empty? &&
                                                                       (request[:search][:considered_workflows] - workflows.keys).empty?

            subjects = operations.merge(workflows)
            tally = collect_assessment_rows(domain: domain, subjects: subjects)
            fitting, incompatible, unresolved, evidence_refs = tally.values_at(:fitting, :incompatible, :unresolved, :evidence_refs)
            commissioned = commissioned_assessment(domain: domain, options: fitting, unresolved: unresolved)
            return commissioned if commissioned
            if fitting.size > 1
              return assessment_result(reason: 'candidate_choice_required', options: fitting, evidence_refs: evidence_refs,
                                       unresolved: unresolved)
            end

            if fitting.one?
              option = fitting.first
              return assessment_result(reason: option[:disposition] == 'compose' ? 'composition_fit' : 'direct_fit', disposition: option[:disposition],
                                       options: fitting, evidence_refs: evidence_refs, unresolved: unresolved, basis: option[:basis])
            end
            constructive_assessment(domain: domain, incompatible: incompatible, unresolved: unresolved)
          end

          def collect_assessment_rows(domain:, subjects:, **)
            tally = { fitting: [], incompatible: [], unresolved: [], evidence_refs: [] }
            @assessment_request[:evidence].each do |row|
              observe_assessment_row(row: row, domain: domain, subjects: subjects, tally: tally) unless UNCHECKED_KINDS.include?(row[:kind])
            end
            considered = @assessment_request[:search][:considered_operations] + @assessment_request[:search][:considered_workflows]
            represented = @assessment_request[:evidence].map { |row| row[:subject_key] }
            (considered - represented).each do |key|
              tally[:unresolved] << { subject_key: key, clause_ids: @assessment_request[:obligation][:clauses].map { |clause| clause[:id] },
                                      reason: 'semantic_evidence_required' }
            end
            tally
          end

          def observe_assessment_row(row:, domain:, subjects:, tally:, **)
            reason = assessment_row_reason(row: row, domain: domain, subjects: subjects)
            if reason
              tally[:unresolved] << { subject_key: row[:subject_key], clause_ids: row[:checks].map { |check| check[:clause_id] }, reason: reason }
            elsif row[:checks].any? { |check| check[:result] == 'fail' }
              tally[:incompatible] << row[:subject_key]
            elsif row[:checks].any? { |check| check[:result] == 'unknown' }
              ids = row[:checks].filter_map { |check| check[:clause_id] if check[:result] == 'unknown' }
              tally[:unresolved] << { subject_key: row[:subject_key], clause_ids: ids, reason: 'semantic_evidence_required' }
            else
              tally[:fitting] << { disposition: row[:kind] == 'composition_fit' ? 'compose' : 'reuse', subject_key: row[:subject_key],
                                   basis: row[:basis], evidence_refs: row[:proof_refs] }
              tally[:evidence_refs].concat(row[:proof_refs])
            end
          end

          def assessment_row_reason(row:, domain:, subjects:, **)
            digests = domain.dig(:payload, :evidence_digests)
            committed = digests.is_a?(Hash) && digests.find { |key, _| key.to_s == row[:id] }&.last
            return 'evidence_unavailable' unless committed == digest(value: row)
            return 'source_unavailable' if row[:kind] == 'workflow_fit' && !assessment_workflow?(row: row, subjects: subjects)
            return 'source_unavailable' unless assessment_vector_current?(vector: row[:source_vector], subjects: subjects)
            return 'composition_evidence_required' if row[:kind] == 'composition_fit' && !assessment_composition?(row: row)

            references = row[:proof_refs] + row[:checks].filter_map { |check| check[:proof_ref] }
            return 'evidence_unavailable' unless references.all? { |reference| assessment_row_proof?(reference: reference, vector: row[:source_vector]) }
            return 'evidence_unavailable' unless row[:checks].all? { |check| assessment_check_matches?(check: check) }

            nil
          end

          def assessment_vector_current?(vector:, subjects:, **)
            vector.all? do |member|
              subject = subjects[member[:subject_key]]
              subject && (subject.dig(:source, :digest) || digest(value: subject)) == member[:source_digest] &&
                (!subject.key?(:availability) || subject.dig(:availability, :dispatchable) == true)
            end
          end

          def assessment_row_proof?(reference:, vector:, **)
            record = assessment_reference(reference: reference)
            assessment_bound_record?(record: record) && CHECK_RECORD_KINDS.include?(record[:record_kind]) &&
              record.dig(:source, :kind) != 'local_owner' && record[:source_vector] == vector
          end

          def assessment_check_matches?(check:, **)
            return true if check[:result] == 'unknown'

            payload = assessment_reference(reference: check[:proof_ref])[:payload]
            payload[:clause_id] == check[:clause_id] && payload[:result] == check[:result]
          end

          def commissioned_assessment(domain:, options:, unresolved:, **)
            rows = @assessment_request[:evidence].select do |row|
              next false unless row[:kind] == 'commission'

              digests = domain.dig(:payload, :evidence_digests)
              committed = digests.is_a?(Hash) && digests.find { |key, _| key.to_s == row[:id] }&.last
              committed == digest(value: row) && row[:proof_refs].all? do |ref|
                record = assessment_reference(reference: ref)
                assessment_bound_record?(record: record) && record[:record_kind] == 'commission' && record.dig(:source, :kind) == 'requester' &&
                  record.dig(:payload, :selected_subject_key) == row[:subject_key] && assessment_text?(value: record.dig(:payload, :purpose), limit: 4096)
              end
            end
            return unless rows.one?

            reason = assessment_construction_reason
            return assessment_result(reason: reason, options: options, unresolved: unresolved) if reason
            return assessment_result(reason: 'parent_unknown', options: options, unresolved: unresolved) unless @assessment_request[:parent][:state] == 'absent'

            row = rows.first
            selected = { disposition: 'create', subject_key: row[:subject_key], basis: 'commissioned_alternative', evidence_refs: row[:proof_refs] }
            assessment_result(reason: 'commissioned_alternative', disposition: 'create', basis: 'commissioned_alternative',
                              options: options + [selected], selected_subject_key: row[:subject_key], evidence_refs: row[:proof_refs], unresolved: unresolved)
          end

          def assessment_workflow?(row:, subjects:, **)
            workflow = subjects[row[:subject_key]]
            return false unless workflow.is_a?(Hash) && workflow.dig(:chain, :active) == true && workflow[:relationships].is_a?(Array)

            ids = workflow[:relationships].flat_map { |relationship| relationship.values_at(:trigger_id, :action_id) }.uniq
            members = ids.map do |id|
              matches = subjects.select { |_key, subject| subject[:function_id] == id && subject[:source].is_a?(Hash) }
              return false unless matches.one?

              key, subject = matches.first
              { subject_key: key, source_digest: subject[:source][:digest] }
            end
            members.sort_by { |member| member[:subject_key] } == row[:source_vector]
          end

          def assessment_composition?(row:, **)
            members = row[:source_vector].map { |member| member[:subject_key] }
            return false unless members.size.between?(2, @assessment_limits[:composition_members]) &&
                                row[:links].size.between?(1, @assessment_limits[:composition_links])
            return false unless row[:links].uniq.size == row[:links].size && row[:links].all? do |link|
              assessment_link?(link: link, vector: row[:source_vector])
            end

            remaining = members.dup
            members.size.times do
              roots = remaining.reject { |member| row[:links].any? { |link| link[:to] == member && remaining.include?(link[:from]) } }
              return false if roots.empty? && remaining.any?

              remaining -= roots
            end
            row[:subject_key] == digest(value: { members: members, links: row[:links], source_vector: row[:source_vector] })
          end

          def assessment_link?(link:, vector:, **)
            members = vector.map { |member| member[:subject_key] }
            return false unless assessment_keys?(value: link, keys: %i[from to mapping_ref condition_ref]) &&
                                members.include?(link[:from]) && members.include?(link[:to]) && link[:from] != link[:to]
            return false unless assessment_reference_shape?(value: link[:mapping_ref])

            mapping = assessment_reference(reference: link[:mapping_ref])
            return false unless assessment_edge_record?(record: mapping, link: link, vector: vector, kind: 'assessment_mapping')
            return false unless assessment_edge_checks?(mapping: mapping, vector: vector)
            return mapping.dig(:payload, :admitted_results) == 'all' if link[:condition_ref].nil?

            condition = assessment_reference(reference: link[:condition_ref])
            assessment_edge_record?(record: condition, link: link, vector: vector, kind: 'assessment_condition') && condition.dig(:payload, :result) == 'pass'
          end

          def assessment_edge_record?(record:, link:, vector:, kind:, **)
            assessment_bound_record?(record: record) && record[:record_kind] == kind && record[:source_vector] == vector &&
              record.dig(:source, :kind) != 'local_owner' && record.dig(:payload, :from) == link[:from] && record.dig(:payload, :to) == link[:to]
          end

          def assessment_edge_checks?(mapping:, vector:, **)
            checks = mapping.dig(:payload, :checks)
            omitted = mapping.dig(:payload, :inapplicable)
            return false unless checks.is_a?(Array) && omitted.is_a?(Hash)

            %w[input_shape input_meaning units state_order effects disclosure resources].all? do |dimension|
              reason = omitted.find { |key, _| key.to_s == dimension }&.last
              next true if assessment_text?(value: reason, limit: 512)

              matching = checks.select { |check| check.is_a?(Hash) && check[:dimension] == dimension }
              next false unless matching.one? && matching.first[:result] == 'pass'

              proof = assessment_reference(reference: matching.first[:proof_ref])
              assessment_bound_record?(record: proof) && proof[:source_vector] == vector && proof.dig(:source, :kind) != 'local_owner' &&
                proof.dig(:payload, :dimension) == dimension && proof.dig(:payload, :result) == 'pass'
            end
          end

          def constructive_assessment(domain:, incompatible:, unresolved:, **)
            request = @assessment_request
            return assessment_result(reason: 'incomplete_inventory', unresolved: unresolved) unless @assessment_inventory[:complete] == true
            return assessment_result(reason: 'semantic_evidence_required', unresolved: unresolved) if unresolved.any?

            reason = assessment_construction_reason
            return assessment_result(reason: reason) if reason

            repair = assessment_repair(incompatible: incompatible)
            return repair if repair

            coverage = request[:evidence].select { |row| row[:kind] == 'coverage' }
            considered = request[:search][:considered_operations] + request[:search][:considered_workflows]
            combinations = domain.dig(:payload, :domain, :compositions)
            if assessment_finite_domain?(domain: domain) && combinations.is_a?(Array) &&
               (considered + combinations - incompatible).empty? && assessment_coverage?(coverage: coverage, domain: domain)
              return assessment_result(reason: 'scoped_no_fit', disposition: 'create', basis: 'scoped_search', evidence_refs: coverage.first[:proof_refs])
            end

            assessment_result(reason: 'scoped_search_unresolved', unresolved: unresolved)
          end

          def assessment_repair(incompatible:, **)
            defects = @assessment_request[:evidence].select { |row| row[:kind] == 'defect' && incompatible.include?(row[:subject_key]) }
            return unless defects.one? && @assessment_request[:parent][:state] == 'present'

            parent = assessment_reference(reference: @assessment_request[:parent][:reference])
            return assessment_result(reason: 'parent_unknown') unless parent[:source_vector] == defects.first[:source_vector]

            option = { disposition: 'repair', subject_key: defects.first[:subject_key], basis: 'measured', evidence_refs: defects.first[:proof_refs] }
            assessment_result(reason: 'verified_defect', disposition: 'repair', basis: 'measured', options: [option], evidence_refs: defects.first[:proof_refs])
          end

          def assessment_finite_domain?(domain:, **)
            request = @assessment_request
            return false unless request[:parent][:state] == 'absent' && domain.dig(:payload, :domain, :complete) == true

            operations, workflows = assessment_subjects
            present = operations.keys + workflows.keys
            accounted = request[:search][:considered_operations] + request[:search][:considered_workflows] +
                        request[:search][:excluded].map { |row| row[:subject_key] }
            accounted.uniq.size == accounted.size && accounted.sort == present.sort &&
              domain.dig(:payload, :domain, :catalog_revision) == @assessment_inventory[:catalog_revision]
          end

          def assessment_coverage?(coverage:, domain:, **)
            coverage.one? && coverage.first[:proof_refs].all? do |ref|
              record = assessment_reference(reference: ref)
              assessment_bound_record?(record: record) && record.dig(:source, :kind) == 'scoped_search' &&
                record.dig(:payload, :domain_sha256) == digest(value: domain[:payload][:domain])
            end
          end

          def assessment_construction_reason(**)
            request = @assessment_request
            criteria = assessment_reference(reference: request[:obligation][:check_ref])
            return 'independent_criteria_required' unless assessment_bound_record?(record: criteria) && criteria[:record_kind] == 'assessment_criteria' &&
                                                          criteria.dig(:payload,
                                                                       :clauses) == request[:obligation][:clauses] && criteria.dig(:source,
                                                                                                                                   :kind) != 'local_owner'

            source = assessment_reference(reference: request[:source_manifest_ref])
            return 'source_manifest_required' unless assessment_bound_record?(record: source) && source[:record_kind] == 'source_manifest'

            area = assessment_reference(reference: request[:output_area_ref])
            return 'output_area_required' unless assessment_bound_record?(record: area) && area[:record_kind] == 'output_area'

            parent = assessment_reference(reference: request[:parent][:reference])
            expected_kind = request[:parent][:state] == 'present' ? 'parent_source_set' : 'parent_absence'
            return 'parent_unknown' unless assessment_bound_record?(record: parent) && parent[:record_kind] == expected_kind &&
                                           parent.dig(:payload, :state) == request[:parent][:state] && parent.dig(:source, :kind) != 'local_owner'

            nil
          end

          def publish_assessment(result:, **)
            return assessment_result(reason: 'resource_limit', refused: true) if json_dump(result).bytesize > @assessment_limits[:result_bytes]

            request = @assessment_request
            id = digest(value: [request[:scope_ref], request[:need_ref], request[:need_revision]])[0, 16]
            fingerprint = digest(value: { request: request, original_request: assessment_original_binding, inventory: @assessment_inventory,
                                          references: @assessment_references.transform_values do |entry|
                                            entry[:sha256]
                                          end })
            value = { schema_version: 1, record_kind: 'demand_assessment', weakness_id: id,
                      need_ref: request[:need_ref], need_revision: request[:need_revision], scope_ref: request[:scope_ref],
                      scope_revision: request[:scope_revision], evidence_revision: assessment_evidence_revision,
                      request_digest: @assessment_request_digest, original_request: assessment_original_binding, assessment: result }
            return assessment_result(reason: 'resource_limit', refused: true) if json_dump(value).bytesize + 128 > @assessment_limits[:result_bytes]

            directory = private_directory(name: 'contract-preparation')
            path = File.join(directory, "#{id}-#{fingerprint}.json")
            previous = read_record(path: path, max_bytes: @assessment_limits[:result_bytes], max_depth: @assessment_limits[:json_depth], immutable: true)
            return assessment_result(reason: 'evidence_unavailable') if previous && previous.except(:created_at, :record_sha256) != value

            denial = assessment_history_denial unless previous
            return assessment_history_result(reason: denial) if denial
            return assessment_result(reason: 'stale_inventory') unless assessment_inventory_current?
            return assessment_result(reason: 'evidence_unavailable') unless assessment_origin_current?(original: @assessment_original_request) &&
                                                                            assessment_references_current?

            @assessment_record = previous || persist_record(directory: directory, value: value, fingerprint: fingerprint)
            result
          end

          def assessment_original_binding(**)
            original = @assessment_original_request
            return original if assessment_reference_shape?(value: original)

            original.slice(*NATIVE_BINDING_KEYS, :operation_id, :material_ref, :material_digest)
          end

          def assessment_history_denial(**)
            return if assessment_terminal?

            history = assessment_records
            return 'evidence_unavailable' unless history[:success]

            request = @assessment_request
            related = history[:records].filter_map do |row|
              saved = row[:assessment]
              saved.merge(evidence_revision: row[:evidence_revision]) if saved[:need_ref] == request[:need_ref] && saved[:scope_ref] == request[:scope_ref]
            end
            closed = related.select { |saved| CLOSED_STATES.include?(saved.dig(:reconsideration, :state)) || saved.dig(:reconsideration, :welcome) == false }
            return 'withdrawn' if closed.any? && !assessment_reopened?(closed: closed)
            return 'scoped_search_unresolved' if related.any? && request[:reconsideration][:events].any? && !assessment_changed_event?(related: related)

            nil
          end

          def assessment_history_result(reason:, **)
            result = assessment_result(reason: reason)
            return result unless reason == 'withdrawn'

            result.merge(reconsideration: @assessment_request[:reconsideration].merge(welcome: false, events: []))
          end

          def assessment_reopened?(closed:, **)
            @assessment_request[:reconsideration][:events].any? do |event|
              event[:kind] == 'owner_reopened' && event[:subject_ref] == @assessment_request[:need_ref] &&
                closed.any? { |saved| saved[:need_revision] == event[:after_revision] }
            end
          end

          def assessment_changed_event?(related:, **)
            request = @assessment_request
            request[:reconsideration][:events].any? do |event|
              next true if event[:kind] == 'owner_reopened' && event[:subject_ref] == request[:need_ref]

              expected_subject = event[:kind] == 'inventory_changed' ? request[:scope_ref] : request[:need_ref]
              current_revision = event[:kind] == 'inventory_changed' ? @assessment_inventory[:catalog_revision] : assessment_evidence_revision
              event[:subject_ref] == expected_subject && event[:after_revision] != current_revision && related.any? do |saved|
                previous = event[:kind] == 'inventory_changed' ? saved[:inventory_revision] : saved[:evidence_revision]
                previous == event[:after_revision]
              end
            end
          end
        end
      end
    end
  end
end
