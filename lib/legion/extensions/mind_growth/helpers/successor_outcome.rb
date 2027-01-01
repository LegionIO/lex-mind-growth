# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/eval/helpers/comparison_codec'
require 'legion/extensions/eval/helpers/comparison_store'
require 'legion/extensions/mind_growth/lineage'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/recovery_lineage'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Consumes one immutable native comparison. It never scores, reveals,
        # selects, loads or rolls back a candidate.
        class SuccessorOutcome
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          CODEC = Legion::Extensions::Eval::Helpers::ComparisonCodec
          PROPOSAL_FIELDS = %i[candidate_sha256 reference request_id input_sha256].freeze
          ID_FIELDS = %i[plan_id scorecard_id decision_id].freeze
          CONTROL_FIELDS = %i[spec_file prelude_file mapping_file control_file].freeze
          QUALIFICATION_RESULT_FIELDS = %i[status qualified approved verification_id reason].freeze

          STATUSES = %w[win tie loss invalid missing].freeze
          ACTOR = 'growth-outcome-handler'
          class InvalidEvidence < StandardError; end

          def initialize(root:, **)
            @root = File.realpath(root)
          end

          def record(comparison:, proposals:, parent:, **)
            return unavailable(reason: :invalid_parent) unless parent_reference?(parent)

            path = outcome_path(parent: parent)
            locked(path: path) do
              input = comparison_input(comparison: comparison, proposals: proposals, parent: parent)
              if File.exist?(path)
                stored = read_outcome(path: path, parent: parent)
                return response(record: stored, path: path) unless stored[:status] == 'win'
                return unavailable(reason: :comparison_changed) unless input == stored[:input]

                return response(record: stored, path: path)
              end

              record = persistable_outcome(input: input)
              publish(path: path, record: record)
              response(record: record, path: path)
            end
          rescue InvalidEvidence, IOError, SystemCallError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :persist_successor_outcome)
            unavailable(reason: :outcome_unavailable)
          end

          def record_activation(loaded:, invocation:, **)
            return unavailable(reason: :invalid_loaded_generation) unless valid_loaded?(loaded: loaded)
            return unavailable(reason: :invalid_invocation) unless valid_artifact_path?(path: invocation)

            proposal = read_json(path: invocation)
            status = activation_evidence_status(proposal: proposal, loaded: loaded)
            return unavailable(reason: status) unless status == true

            rollback_target = activation_rollback_target(loaded: loaded)
            return unavailable(reason: :rollback_target_missing) unless rollback_target

            append_activation(loaded: loaded, invocation: invocation, rollback_target: rollback_target)
          rescue Legion::Extensions::MindGrowth::Lineage::Record::RecordError, InvalidEvidence, IOError, SystemCallError,
                 Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :record_successor_activation)
            unavailable(reason: :activation_unavailable)
          end

          private

          def activation_evidence_status(proposal:, loaded:)
            return binding_activation_status(proposal: proposal, loaded: loaded) if proposal[:binding].is_a?(Hash)

            probe_activation_status(probe: proposal, loaded: loaded)
          end

          def binding_activation_status(proposal:, loaded:)
            reference = proposal.dig(:binding, :comparison_execution, :parent) ||
                        proposal.dig(:binding, :parent) ||
                        proposal.dig(:reference, :parent)
            reference = normalize_parent_reference(reference: reference)
            return :activation_without_parent unless reference

            outcome = comparison_outcome(parent: reference)
            if loaded[:parent_generation_id]
              selection = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.pending_selection
              unless selection[:success] && selection[:reference] == loaded[:reference] &&
                     selection[:source_set_sha256] == loaded[:source_set_sha256]
                return :activation_mismatch
              end
              # A later episode's A has ancestry but no B comparison yet. Its
              # role comes from the authenticated transition, never a caller flag.
              return :comparison_not_promotable if selection[:transition_role] != 'context' && outcome&.fetch(:status) != 'win'
            end

            activation_binding?(proposal: proposal, loaded: loaded, stored: outcome) || :activation_mismatch
          end

          def probe_activation_status(probe:, loaded:)
            return :comparison_not_promotable unless loaded[:parent_generation_id]

            verification = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verified(
              verification_id: loaded[:verification_id]
            )
            reference = normalize_parent_reference(reference: verification&.dig(:binding, :admission, :parent))
            return :activation_without_parent unless reference

            outcome = comparison_outcome(parent: reference)
            return :comparison_not_promotable unless outcome&.fetch(:status) == 'win'

            probe_binding?(probe: probe, loaded: loaded) || :activation_mismatch
          end

          def comparison_outcome(parent:)
            path = outcome_path(parent: parent)
            return unless File.exist?(path)

            read_outcome(path: path, parent: parent)
          end

          def activation_rollback_target(loaded:)
            target = loaded[:rollback_target]
            return target if target.is_a?(String) && !target.empty?

            baseline = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.baseline_snapshot
            target = baseline && baseline[:source_set_sha256]
            target if target.is_a?(String) && !target.empty?
          end

          def append_activation(loaded:, invocation:, rollback_target:)
            lineage_path = Legion::Extensions::MindGrowth::Helpers::RecoveryLineage.ledger_path(root: @root)
            ledger = Legion::Extensions::MindGrowth::Lineage::Ledger.new(path: lineage_path)
            generation = loaded[:generation_id]
            existing = ledger.read.find { |row| row[:generation_id] == generation }
            return activation_response(record: existing, artifact: lineage_path) if existing

            record_hash = ledger.append_record(
              generation_id:        generation,
              parent_generation_id: loaded[:parent_generation_id],
              base_snapshot_digest: loaded[:source_set_sha256],
              selection_ref:        loaded[:selected_manifest_path],
              approval_ref:         loaded[:verification_id],
              restart_proof_ref:    invocation,
              rollback_target:      rollback_target,
              actor:                ACTOR
            )
            activation_response(record: ledger.read.find { |row| row[:record_hash] == record_hash }, artifact: lineage_path)
          end

          def probe_binding?(probe:, loaded:)
            probe_feature_set = probe[:feature_set] || 'mind_growth_context_v1'
            loaded_feature_set = loaded[:feature_set] || 'mind_growth_context_v1'
            probe[:pid] == loaded[:pid] && probe[:reference] == loaded[:reference] &&
              probe[:source_set_sha256] == loaded[:source_set_sha256] && checksum?(probe[:input_sha256]) &&
              probe[:mechanism].is_a?(Hash) && probe_feature_set == loaded_feature_set &&
              loaded_mechanisms_match?(loaded: loaded, mechanism: probe[:mechanism], input_sha256: probe[:input_sha256])
          end

          def parent_reference?(value)
            value.is_a?(Hash) && value.keys.sort == %i[id kind record_sha256] && value[:kind] == 'evaluation' &&
              checksum?(value[:id]) && checksum?(value[:record_sha256])
          end

          def normalize_parent_reference(reference:)
            return reference if parent_reference?(reference)
            return unless reference.is_a?(Hash) && reference.keys.sort == %i[id kind] && reference[:kind] == 'evaluation' &&
                          checksum?(reference[:id])

            proof = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.execution_evidence(
              kind: reference[:kind], id: reference[:id]
            )
            return unless proof.is_a?(Hash) && checksum?(proof[:record_sha256])

            reference.merge(record_sha256: proof[:record_sha256])
          end

          def persistable_outcome(input:)
            status, reason = comparison_status(input: input)
            { input: input, status: status, reason: reason }
          end

          public

          def winner(parent:, **)
            return unavailable(reason: :invalid_parent) unless parent_reference?(parent)

            path = outcome_path(parent: parent)
            stored = read_outcome(path: path, parent: parent)
            return unavailable(reason: :not_a_win) unless stored[:status] == 'win'

            validate_comparison!(input: stored[:input])
            response(record: stored, path: path)
          rescue InvalidEvidence, IOError, SystemCallError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :restore_successor_winner)
            unavailable(reason: :outcome_unavailable)
          end

          # Re-read a completed non-winning comparison without scoring,
          # reviewing, or publishing anything. A terminal flag is not evidence.
          def terminal(parent:, **)
            return unavailable(reason: :invalid_parent) unless parent_reference?(parent)

            path = outcome_path(parent: parent)
            stored = read_outcome(path: path, parent: parent)
            return unavailable(reason: :not_a_terminal_comparison) unless %w[tie loss].include?(stored[:status])

            status, reason = comparison_status(input: stored[:input])
            return unavailable(reason: :comparison_changed) unless status == stored[:status] && reason.to_s == stored[:reason].to_s

            result = response(record: stored, path: path).merge(
              parent: parent, proposals: stored[:input][:proposals], outcome_sha256: CODEC.digest(value: stored)
            )
            result[:qualification_results] = stored[:input][:qualification_results] if stored[:input].key?(:qualification_results)
            result
          rescue InvalidEvidence, IOError, SystemCallError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :restore_successor_terminal)
            unavailable(reason: :outcome_unavailable)
          end

          private

          def comparison_status(input:)
            early = early_comparison_status(input: input)
            return early if early

            validate_comparison!(input: input)
            comparison_decision_status(input: input)
          rescue InvalidEvidence => e
            handle_exception(e, level: :warn, operation: :validate_successor_comparison)
            ['invalid', :invalid_comparison]
          end

          def early_comparison_status(input:)
            return identical_proposal_tie(input: input) if input[:status] == 'tie' && input[:reason] == 'identical_proposals'
            return ['invalid', input[:reason]] if input[:status] == 'unassessed' && input[:reason]
            return ['missing', :missing_evidence] unless input[:evidence_path]

            ['invalid', :invalid_comparison] unless input[:decision].is_a?(Hash) && input[:scorecard].is_a?(Hash)
          end

          def identical_proposal_tie(input:)
            first, second = input[:proposals].values_at(:g0, :g1)
            if proposal_input(row: first) && proposal_input(row: second) &&
               first[:candidate_sha256] == second[:candidate_sha256] &&
               first[:request_id] != second[:request_id] && first[:input_sha256] != second[:input_sha256]
              return ['tie', :identical_proposals]
            end

            ['invalid', :invalid_proposal_tie]
          end

          def comparison_decision_status(input:)
            status = input[:decision][:status].to_s
            return [status, input[:decision][:reason]] if %w[tie loss].include?(status)
            return ['invalid', :invalid_decision] unless status == 'win'

            ['win', nil]
          end

          def validate_comparison!(input:)
            descriptor = read_json(path: input[:evidence_path])
            store_root = File.join(File.dirname(input[:evidence_path]), 'comparison')
            store = Legion::Extensions::Eval::Helpers::ComparisonStore.read_only(root: store_root, bytes: 4_194_304)
            plan = store.read(name: 'plan.json')
            scorecard = store.read(name: 'scorecard.json')
            decision = store.read(name: 'decision.json')
            validate_descriptor!(descriptor: descriptor, input: input, plan: plan, scorecard: scorecard, decision: decision)
            validate_plan_controls!(plan: plan)
            executions = validate_executions!(store: store, plan: plan, descriptor: descriptor)
            validate_proposals!(input: input, descriptor: descriptor, executions: executions)
            validate_qualifications!(input: input, descriptor: descriptor)
            validate_decision!(decision: decision, scorecard: scorecard, descriptor: descriptor)
          rescue Legion::Extensions::Eval::Helpers::CheckComparisonError, Errno::ENOENT, Errno::EACCES => e
            raise InvalidEvidence, e.message
          end

          def validate_qualifications!(input:, descriptor:)
            ids = descriptor[:qualifications]
            unless ids.is_a?(Hash) && ids == input[:qualifications] && ids.keys.sort == %i[g0 g1] &&
                   ids.values.uniq.size == 2 && ids.values.all? { |id| checksum?(id) }
              raise InvalidEvidence, 'comparison approvals missing'
            end

            store = Legion::Extensions::Eval::Helpers::ComparisonStore.read_only(root: File.join(@root, 'comparison-private'))
            digest = CODEC.digest(value: input[:proposals])
            ids.each do |role, id|
              arm = input.dig(:proposals, role, :reference, :arm_id)
              saved = store.read(name: "qualification-#{arm}.json")
              next if saved && saved[:payload] == { proposals_digest: digest, verification_id: id }

              raise InvalidEvidence, 'comparison approval changed'
            end
          end

          def validate_descriptor!(descriptor:, input:, plan:, scorecard:, decision:)
            raise InvalidEvidence, 'invalid comparison descriptor' unless descriptor_binding_valid?(
              descriptor: descriptor, input: input, plan: plan, scorecard: scorecard, decision: decision
            )
            raise InvalidEvidence, 'comparison result identity mismatch' unless result_binding_valid?(
              input: input, plan: plan, scorecard: scorecard, decision: decision
            )
          end

          def descriptor_binding_valid?(descriptor:, input:, plan:, scorecard:, decision:)
            descriptor.is_a?(Hash) && descriptor[:plan_id] == plan[:id] &&
              descriptor[:scorecard_id] == scorecard[:id] && descriptor[:decision_id] == decision[:id] &&
              descriptor.dig(:base, :parent) == input[:parent] && checksum?(descriptor.dig(:base, :source_sha256))
          end

          def result_binding_valid?(input:, plan:, scorecard:, decision:)
            given_decision = input[:decision]
            given_scorecard = input[:scorecard]
            given_decision.is_a?(Hash) && given_scorecard.is_a?(Hash) &&
              checksum?(given_decision[:record_sha256]) && checksum?(given_scorecard[:record_sha256]) &&
              given_decision[:record_sha256] == decision[:record_sha256] &&
              given_scorecard[:record_sha256] == scorecard[:record_sha256] &&
              given_decision[:plan_id] == plan[:id] && given_decision[:decision_id] == decision[:id] &&
              input[:status].to_s == decision.dig(:payload, :status).to_s &&
              given_decision[:status].to_s == decision.dig(:payload, :status).to_s &&
              given_decision[:reason] == decision.dig(:payload, :reason) &&
              given_scorecard[:plan_id] == plan[:id] && given_scorecard[:scorecard_id] == scorecard[:id] &&
              given_scorecard[:status].to_s == scorecard.dig(:payload, :status).to_s
          end

          def validate_plan_controls!(plan:)
            cases = plan.dig(:payload, :definition, :cases)
            unless cases.is_a?(Array) && !cases.empty? && cases.all? do |row|
                     row.is_a?(Hash) && CONTROL_FIELDS.all? { |key| control_file?(row[key]) }
                   end
              raise InvalidEvidence, 'comparison controls missing'
            end
          end

          def control_file?(reference)
            return false unless reference.is_a?(Hash) && checksum?(reference[:sha256]) && reference[:path].is_a?(String)
            return false unless File.file?(reference[:path]) && File.realpath(reference[:path]) == reference[:path]

            Digest::SHA256.file(reference[:path]).hexdigest == reference[:sha256]
          rescue SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_comparison_control)
            false
          end

          def validate_executions!(store:, plan:, descriptor:)
            definition = plan.fetch(:payload).fetch(:definition)
            roles = comparison_roles(descriptor: descriptor, arms: definition.fetch(:arms))
            { roles: roles, digests: execution_digests(store: store, definition: definition) }
          end

          def comparison_roles(descriptor:, arms:)
            roles = descriptor[:comparison_arm_roles]
            valid = roles.is_a?(Hash) && roles.keys.map(&:to_s).sort == arms.map(&:to_s).sort &&
                    roles.values.map(&:to_s).sort == %w[g0 subject unchanged]
            raise InvalidEvidence, 'comparison arm roles missing' unless valid

            roles.transform_keys(&:to_s).transform_values(&:to_s)
          end

          def execution_digests(store:, definition:)
            definition.fetch(:arms).to_h do |arm|
              [arm.to_s, definition[:cases].map { |row| execution_digest(store: store, arm: arm, row: row) }]
            end
          end

          def execution_digest(store:, arm:, row:)
            slot = { arm_id: arm.to_s, case_id: row.fetch(:case_id) }
            execution = store.read(name: "execution-#{CODEC.digest(value: slot)}.json")
            proof = execution&.dig(:payload, :proof)
            valid = proof.is_a?(Hash) && proof[:arm_id] == arm.to_s && proof[:case_id] == row[:case_id] &&
                    checksum?(proof[:implementation_sha256])
            raise InvalidEvidence, 'comparison execution missing' unless valid

            proof[:implementation_sha256]
          end

          def validate_proposals!(input:, descriptor:, executions:)
            expected = descriptor[:second_proposals]
            raise InvalidEvidence, 'successor proposals missing' unless expected.is_a?(Hash) && expected[:g0].is_a?(Hash) && expected[:g1].is_a?(Hash)

            %i[g0 g1].each do |role|
              supplied = input.dig(:proposals, role)
              declared = expected[role]
              unless supplied.is_a?(Hash) && declared.is_a?(Hash) &&
                     supplied == declared.slice(*PROPOSAL_FIELDS) && proposal_input(row: supplied)
                raise InvalidEvidence, 'successor proposal mismatch'
              end

              reference = declared[:reference]
              raise InvalidEvidence, 'successor parent mismatch' unless reference[:parent] == input[:parent]

              arm = executions[:roles].key(role.to_s == 'g1' ? 'subject' : 'g0')
              raise InvalidEvidence, 'successor arm missing' unless arm
              raise InvalidEvidence, 'successor candidate mismatch' unless executions[:digests][arm].uniq == [declared[:candidate_sha256]]
            end

            unchanged = executions[:roles].key('unchanged')
            raise InvalidEvidence, 'unchanged arm missing' unless unchanged
            return if executions[:digests][unchanged].uniq == [descriptor.dig(:base, :source_sha256)]

            raise InvalidEvidence, 'unchanged candidate mismatch'
          end

          def validate_decision!(decision:, scorecard:, descriptor:)
            payload = decision.fetch(:payload)
            score = scorecard.fetch(:payload)
            subject = payload[:subject_arm_id]
            roles = descriptor[:comparison_arm_roles].transform_keys(&:to_s)
            raise InvalidEvidence, 'decision subject mismatch' unless payload[:plan_id] == score[:plan_id] && roles[subject.to_s] == 'subject'
            return if %w[tie loss].include?(payload[:status].to_s)

            losses = score[:lost_prior_positives]
            unless payload[:status] == 'win' && payload[:reason].nil? && losses.is_a?(Hash) &&
                   (losses[subject] || losses[subject.to_sym]) == []
              raise InvalidEvidence, 'decision is not a clean win'
            end
          end

          def comparison_input(comparison:, proposals:, parent:)
            comparison = {} unless comparison.is_a?(Hash)
            proposals = {} unless proposals.is_a?(Hash)
            input = comparison.slice(:success, :status, :reason, :evidence_path, :qualifications).merge(parent: parent)
            input[:decision] = comparison[:decision].slice(*ID_FIELDS, :record_sha256, :status, :reason, :subject_arm_id) if comparison[:decision].is_a?(Hash)
            if comparison[:scorecard].is_a?(Hash)
              input[:scorecard] =
                comparison[:scorecard].slice(*ID_FIELDS, :record_sha256, :status, :scores, :lost_prior_positives)
            end
            input[:qualification_results] = bounded_qualification_results(comparison[:qualification_results]) if comparison.key?(:qualification_results)
            input[:proposals] = %i[g0 g1].to_h do |role|
              row = proposals[role] || proposals[role.to_s]
              [role, row.is_a?(Hash) ? row.slice(*PROPOSAL_FIELDS) : row]
            end
            json_load(json_dump(input))
          end

          def proposal_input(row:)
            unless row.is_a?(Hash) && PROPOSAL_FIELDS.all? { |key| row.key?(key) } && checksum?(row[:candidate_sha256]) &&
                   generation_reference?(row[:reference]) && row[:request_id].is_a?(String) && row[:input_sha256].is_a?(String)
              raise InvalidEvidence, 'proposal evidence missing'
            end

            row.slice(*PROPOSAL_FIELDS)
          end

          def bounded_qualification_results(results)
            return unless results.is_a?(Hash)

            %i[g0 g1].to_h do |role|
              entry = results[role]
              [role, entry.is_a?(Hash) ? entry.slice(*QUALIFICATION_RESULT_FIELDS) : entry]
            end
          end

          def generation_reference?(reference)
            reference.is_a?(Hash) && reference[:kind] == 'repair_generation' && parent_reference?(reference[:parent]) &&
              checksum?(reference[:generation_id]) && checksum?(reference[:artifact_sha256]) &&
              checksum?(reference[:admission_sha256]) && reference[:arm_id].is_a?(String)
          end

          def activation_binding?(proposal:, loaded:, stored:)
            binding = proposal[:binding]
            context = binding.is_a?(Hash) && binding[:comparison_execution]
            mechanism = binding.is_a?(Hash) && binding[:input_mechanism]
            if stored
              g1 = stored.dig(:input, :proposals, :g1)
              return false unless proposal[:generation_id] == g1.dig(:reference, :generation_id) &&
                                  proposal[:candidate_digests].value?(g1[:candidate_sha256])
            end
            return false unless context.is_a?(Hash) && mechanism.is_a?(Hash) && binding[:input_sha256].is_a?(String)
            return false unless context[:producer_pid] == loaded[:pid] && context.dig(:loaded, :reference) == loaded[:reference] &&
                                context.dig(:loaded, :source_set_sha256) == loaded[:source_set_sha256]
            return false unless loaded_mechanisms_match?(loaded: loaded, mechanism: mechanism, input_sha256: binding[:input_sha256])

            true
          end

          def loaded_mechanisms_match?(loaded:, mechanism:, input_sha256:)
            sources = loaded[:loaded_sources]
            return false unless sources.is_a?(Hash) && mechanism_request_valid?(mechanism: mechanism, input_sha256: input_sha256)
            return false unless schema2_mechanism_sources_valid?(loaded: loaded, sources: sources)

            sources.values.all? do |loaded_row|
              next false unless loaded_row.is_a?(Hash)

              mechanism.values.any? { |entry| entry.is_a?(Hash) && loaded_source_matches?(loaded_row: loaded_row, row: entry) }
            end
          end

          # Schema 2: explicit feature_set requires source_digests present and matching each feature.
          def schema2_mechanism_sources_valid?(loaded:, sources:)
            feature_set = loaded[:feature_set]
            return true unless feature_set

            digests = loaded[:source_digests]
            return false unless digests.is_a?(Hash)

            str_sources = sources.transform_keys(&:to_s)
            str_digests = digests.transform_keys(&:to_s)
            features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: feature_set)
            features.each_value.all? do |feature|
              row = str_sources[feature[:path]]
              row.is_a?(Hash) && row.slice(:owner, :method) == feature.slice(:owner, :method) &&
                row[:sha256] == str_digests[feature[:path]]
            end
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :schema2_mechanism_sources)
            false
          end

          def mechanism_request_valid?(mechanism:, input_sha256:)
            request = mechanism[:request_input]
            request.is_a?(Hash) && checksum?(request[:sha256]) && request[:path].is_a?(String) &&
              checksum?(request[:input_sha256]) && checksum?(request[:output_sha256]) &&
              request[:output_sha256] == input_sha256
          end

          def loaded_source_matches?(loaded_row:, row:)
            loaded_row.is_a?(Hash) && loaded_row[:path] == row[:path] && loaded_row[:sha256] == row[:sha256] &&
              loaded_row[:owner] == row[:owner] && loaded_row[:method].to_s == row[:method].to_s
          end

          def valid_loaded?(loaded:)
            loaded.is_a?(Hash) && loaded[:loaded] == true && loaded[:pid].is_a?(Integer) && loaded[:pid].positive? &&
              checksum?(loaded[:generation_id]) && loaded[:reference].is_a?(Hash) && checksum?(loaded[:source_set_sha256]) &&
              loaded[:loaded_sources].is_a?(Hash) &&
              (loaded[:parent_generation_id].nil? || checksum?(loaded[:parent_generation_id])) &&
              loaded[:selection_path].is_a?(String) && loaded[:selected_manifest_path].is_a?(String) &&
              loaded[:verification_id].is_a?(String)
          end

          def activation_response(record:, artifact:)
            { success: true, status: :activated, promotable: true, reason: :post_restart_invocation, artifact: artifact,
              generation_id: record[:generation_id], record_hash: record[:record_hash] }
          end

          def response(record:, path:)
            status = record.fetch(:status).to_sym
            result = { success: %i[win tie loss].include?(status), status: status, promotable: status == :win,
                       reason: record[:reason]&.to_sym, artifact: path }
            return result unless status == :win

            input = record.fetch(:input)
            result.merge(
              plan_id:          input.dig(:decision, :plan_id),
              scorecard_id:     input.dig(:decision, :scorecard_id),
              decision_id:      input.dig(:decision, :decision_id),
              qualification_id: input.dig(:qualifications, :g1),
              reference:        input.dig(:proposals, :g1, :reference),
              candidate_sha256: input.dig(:proposals, :g1, :candidate_sha256)
            )
          end

          def unavailable(reason:)
            { success: false, status: :invalid, reason: reason, promotable: false, artifact: nil }
          end

          def read_outcome(path:, parent:)
            envelope = read_json(path: path)
            record = envelope[:record]
            unless record.is_a?(Hash) && record[:input].is_a?(Hash) && record[:input][:parent] == parent &&
                   STATUSES.include?(record[:status]) && envelope[:id] == CODEC.digest(value: record)
              raise InvalidEvidence, 'invalid stored comparison outcome'
            end

            record
          end

          def publish(path:, record:)
            bytes = json_dump({ id: CODEC.digest(value: record), record: record })
            File.open(path, 'wx', 0o400) do |file|
              file.write(bytes)
              file.flush
              file.fsync
            end
            File.open(@root, File::RDONLY, &:fsync)
          end

          def locked(path:)
            File.open("#{path}.lock", File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
              raise InvalidEvidence, 'invalid outcome lock' unless lock.stat.file? && lock.stat.nlink == 1 && lock.flock(File::LOCK_EX)

              yield
            end
          end

          def read_json(path:)
            raise InvalidEvidence, 'invalid artifact location' unless valid_artifact_path?(path: path)

            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              raise InvalidEvidence, 'invalid evidence file' unless file.stat.file? && file.stat.nlink == 1

              value = json_load(file.binmode.read)
              raise InvalidEvidence, 'invalid evidence document' unless value.is_a?(Hash)

              value
            end
          end

          def valid_artifact_path?(path:)
            path.is_a?(String) && path.start_with?('/') && !path.include?("\0") && File.file?(path) && File.realpath(path) == path
          rescue SystemCallError => e
            handle_exception(e, level: :warn, operation: :validate_successor_artifact_path)
            false
          end

          def outcome_path(parent:) = File.join(@root, "successor-outcome-#{parent[:id]}.json")
          def checksum?(value) = CODEC.checksum?(value: value)
        end
      end
    end
  end
end
