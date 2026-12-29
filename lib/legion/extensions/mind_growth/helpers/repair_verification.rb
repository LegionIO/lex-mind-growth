# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/repair_proposal_custody'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Verification restores one actual model proposal by ID, never another
        # inference call or a fabricated legacy Canary proposal/admission.
        module RepairVerification
          def verify_repair(parent:, generation_id:, **)
            @repair_store_root = nil
            @comparison_binding = nil
            require 'legion/extensions/mind_growth/helpers/candidate_repair'

            restored = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.proposal(parent: parent, generation_id: generation_id)
            return restored unless restored[:status] == :revision_ready

            proof = self.class.new.execution_evidence(**parent)
            return refused(reason: :invalid_parent_verification) unless proof

            prepared = prepare_repair_verification(parent: parent, proof: proof, restored: restored)
            return prepared unless prepared[:success]

            verify_restored_repair(restored: restored)
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :verify_native_repair)
            refused(reason: :repair_verification_error)
          end

          # Inspect the original review lock. A live reviewer holds the lock
          # during assessment; an unlocked consumed marker without a result
          # is a spent slot. An existing result that is not a genuine enrolled
          # refusal becomes an uncertain scoped hold. Reuses the same prepared
          # binding that verify_restored_repair writes to the lock, so the
          # digest comparison authenticates generation+parent+request.
          def spent_review(parent:, generation_id:, **)
            @repair_store_root = nil
            @comparison_binding = nil
            require 'legion/extensions/mind_growth/helpers/candidate_repair'

            restored = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.proposal(parent: parent, generation_id: generation_id)
            return unless restored[:status] == :revision_ready

            proof = self.class.new.execution_evidence(**parent)
            return unless proof

            prepared = prepare_repair_verification(parent: parent, proof: proof, restored: restored)
            return unless prepared[:success]

            binding = repair_verification_binding
            expected_lock = digest(value: binding)

            result_path = File.join(@root, "repair-verification-#{generation_id}.json")
            lock_path = "#{result_path}.lock"
            return unless File.file?(lock_path)

            File.open(lock_path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |lock|
              next unless lock.stat.file? && lock.stat.nlink == 1 && lock.flock(File::LOCK_EX | File::LOCK_NB)
              next unless lock.size.positive?

              lock_bytes = lock.read(256)
              next unless lock_bytes == expected_lock

              if File.exist?(result_path)
                uncertain_review(path: result_path, binding: binding, lock_bytes: lock_bytes, generation_id: generation_id, parent: parent)
              else
                { kind: 'review_lock', id: generation_id,
                  lock_sha256: Digest::SHA256.hexdigest(lock_bytes),
                  parent: parent }
              end
            end
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :inspect_spent_review)
            nil
          end

          # Both frozen B candidates need independent review before either can
          # run on C. This receipt alone cannot pass comparison_chain?.
          def qualify_comparison(parent:, reference:, store:, candidate_sha256:, **)
            comparison = { reference: reference, candidate_sha256: candidate_sha256 }
            review_comparison(parent: parent, reference: reference, store: store, comparison: comparison)
          end

          # After scoring, consume the same review. A missing receipt must not
          # dispatch a second reviewer or turn a losing arm into a successor.
          def verify_comparison(parent:, reference:, store:, **)
            review_comparison(parent: parent, reference: reference, store: store, comparison: nil)
          end

          private

          def uncertain_review(path:, binding:, lock_bytes:, generation_id:, parent:)
            bytes = read(path: path, limit: @limits[:input_bytes] * 8)
            return unless bytes

            record = json_load(bytes)
            return unless record.is_a?(Hash) && digest(value: record.except(:verification_id)) == record[:verification_id]
            return unless digest(value: record[:binding]) == digest(value: binding)
            return if Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.rejected_record?(record: record)
            return if record[:qualified] == true && record[:approved] == true

            { kind: 'review_uncertain', id: generation_id, verification_id: record[:verification_id],
              lock_sha256: Digest::SHA256.hexdigest(lock_bytes), result_sha256: Digest::SHA256.hexdigest(bytes), parent: parent }
          end

          def review_comparison(parent:, reference:, store:, comparison:)
            @repair_store_root = nil
            @comparison_binding = nil
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            @limits = settings[:canary_limits].dup
            return refused(reason: workspace[:error]) unless workspace[:success]
            return refused(reason: :invalid_parent_verification) unless valid_comparison_parent?(parent: parent)

            proof = comparison_parent_proof(parent: parent)
            return refused(reason: :invalid_parent_verification) unless proof

            resolved = resolve_comparison(root: workspace[:path], comparison: comparison, reference: reference,
                                          parent: parent, proof: proof)
            return refused(reason: resolved[:reason]) unless resolved[:success]

            comparison = resolved[:comparison]
            arm_root = comparison_store(root: workspace[:path], comparison: comparison)
            return refused(reason: :invalid_comparison_store) unless private_store?(path: store, expected: arm_root)

            proposal, marker = admitted_proposal(admission: reference, root: arm_root)
            return refused(reason: :invalid_repair_custody) unless proposal && marker &&
                                                                   comparison_proposal?(proposal: proposal, marker: marker,
                                                                                        comparison: comparison, parent: parent, proof: proof)

            @comparison_binding = comparison.merge(store: arm_root)
            @repair_store_root = arm_root
            restored = { generation: proposal, artifact: "repair-#{parent[:id]}.json",
                         artifact_sha256: reference[:artifact_sha256] }
            prepared = prepare_repair_verification(parent: parent.slice(:kind, :id), proof: proof, restored: restored)
            return prepared unless prepared[:success]

            comparison_review_result(winner: resolved[:winner], restored: restored)
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :verify_comparison)
            refused(reason: :repair_verification_error)
          end

          def comparison_parent_proof(parent:)
            proof = self.class.new.execution_evidence(kind: 'evaluation', id: parent[:id])
            proof if proof && parent == proof.slice(:kind, :id, :record_sha256)
          end

          def resolve_comparison(root:, comparison:, reference:, parent:, proof:)
            if comparison
              return { success: false, reason: :invalid_comparison_proposal } unless comparison_reference?(
                reference: reference, parent: parent, proof: proof
              )

              return { success: true, comparison: comparison, winner: nil }
            end

            winner = winning_comparison(root: root, proof: proof)
            return { success: false, reason: :invalid_comparison_winner } unless winner && winner[:reference] == reference
            return { success: false, reason: :invalid_comparison_proposal } unless comparison_reference?(
              reference: reference, parent: parent, proof: proof
            )

            { success: true, comparison: winner.slice(:reference, :candidate_sha256), winner: winner }
          end

          def comparison_review_result(winner:, restored:)
            return verify_restored_repair(restored: restored) unless winner

            id = winner[:qualification_id]
            record = verified(verification_id: id)
            return refused(reason: :missing_comparison_approval) unless record && record.dig(:binding, :comparison) == @comparison_binding

            result(record: record, path: "verification-record-#{id}.json")
          end

          def valid_comparison_parent?(parent:)
            parent.is_a?(Hash) && parent.keys.sort == %i[id kind record_sha256] &&
              parent[:kind] == 'evaluation' && checksum?(value: parent[:id]) &&
              checksum?(value: parent[:record_sha256])
          end

          def winning_comparison(root:, proof:)
            require 'legion/extensions/mind_growth/helpers/successor_outcome'
            parent = proof.slice(:kind, :id, :record_sha256)
            winner = Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome.new(root: root).winner(parent: parent)
            return unless winner in { success: true, status: :win, promotable: true, reference: Hash => reference }
            return unless comparison_reference?(reference: reference, parent: parent, proof: proof) && checksum?(value: winner[:qualification_id])

            winner.slice(:plan_id, :scorecard_id, :decision_id, :candidate_sha256, :reference, :qualification_id).merge(
              store: comparison_store(root: root, comparison: { reference: reference })
            )
          end

          def comparison_reference?(reference:, parent:, proof:)
            require 'legion/extensions/mind_growth/helpers/check_comparison_execution_reader'
            require 'legion/extensions/mind_growth/helpers/local_adoption'
            request = proof[:request]
            return false unless canonical_baseline_request?(request: request) && request[:selected_baseline]

            feedback_path = authenticated_feedback_path(proof: proof)
            return false unless feedback_path && request[:path] == feedback_path

            return false unless reference.is_a?(Hash) && reference.keys.sort == CheckComparisonExecutionReader::GENERATION_FIELDS
            return false unless reference[:kind] == 'repair_generation' && reference[:parent] == parent
            return false unless reference[:arm_id].is_a?(String) && reference[:arm_id].match?(/\A[a-zA-Z0-9][\w.-]{0,127}\z/)

            %i[generation_id admission_sha256 artifact_sha256].all? { |key| checksum?(value: reference[key]) }
          end

          def comparison_store(root:, comparison:)
            File.join(root, 'comparison-arms', comparison[:reference][:arm_id])
          end

          def private_store?(path:, expected:)
            path.is_a?(String) && path == expected && File.directory?(path) && File.realpath(path) == path
          rescue SystemCallError => e
            handle_exception(e, level: :warn, operation: :verify_comparison_store)
            false
          end

          def comparison_proposal?(proposal:, marker:, comparison:, parent:, proof:)
            return false unless comparison_proposal_identity?(proposal: proposal, parent: parent)

            context = proposal[:binding][:comparison_execution]
            request = proposal[:binding][:request]
            return false unless comparison_context?(context: context, comparison: comparison, parent: parent)
            return false unless comparison_request?(request: request, proof: proof)
            return false unless comparison_candidate?(proposal: proposal, comparison: comparison)

            comparison_archive?(proposal: proposal, marker: marker, comparison: comparison)
          end

          def comparison_proposal_identity?(proposal:, parent:)
            proposal[:classification] == 'model_generated_repair' && proposal[:status] == 'proposed' &&
              proposal[:qualified] == false && proposal[:approved] == false &&
              proposal[:binding].is_a?(Hash) && proposal[:binding][:parent] == parent.slice(:kind, :id) &&
              proposal[:binding][:comparison_execution].is_a?(Hash)
          end

          def comparison_context?(context:, comparison:, parent:)
            context[:arm_id] == comparison[:reference][:arm_id] && context[:parent] == parent
          end

          def comparison_request?(request:, proof:)
            return false unless request.is_a?(Hash) && request[:mode] == 'baseline'

            feedback_path = authenticated_feedback_path(proof: proof)
            feedback_path && request[:path] == feedback_path
          end

          def comparison_candidate?(proposal:, comparison:)
            sources = proposal[:candidate_sources]
            return false unless sources.is_a?(Hash) && sources.size == 1

            path = sources.keys.first.to_s
            return false unless path == proposal.dig(:binding, :request, :path)

            Digest::SHA256.hexdigest(sources.values.fetch(0)) == comparison[:candidate_sha256]
          end

          def comparison_archive?(proposal:, marker:, comparison:)
            proposal[:generation_id] == comparison[:reference][:generation_id] &&
              proposal[:admission_sha256] == comparison[:reference][:admission_sha256] &&
              Digest::SHA256.hexdigest(json_dump(marker)) == comparison[:reference][:admission_sha256]
          end

          # Derive the feedback path from the proof's authenticated feature set.
          # Falls back to the v1 feedback target when the feature set is absent
          # (pre-enrollment proofs) or unregistered.
          def authenticated_feedback_path(proof:)
            baseline = proof[:selected_baseline]
            if baseline.is_a?(Hash) && baseline[:feature_set].is_a?(String)
              Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: baseline[:feature_set]).fetch('feedback')[:path]
            else
              Legion::Extensions::MindGrowth::Helpers::LocalAdoption::FEEDBACK_TARGET
            end
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :debug, operation: :authenticated_feedback_path)
            nil
          end

          def prepare_repair_verification(parent:, proof:, restored:)
            return refused(reason: :growth_disabled) unless enabled? && settings[:local_verification][:enabled] == true
            return refused(reason: :unapproved_verification_request) unless json_dump(proof[:request]) == json_dump(settings[:local_verification][:request])

            bind_request_state(proof: proof)
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return refused(reason: workspace[:error]) unless workspace[:success]

            @root = workspace[:path]
            @limits = settings[:canary_limits].dup
            @watched = {}
            prepared = prepare(canary: nil)
            return prepared unless prepared[:success]

            bind_repair_sources(proof: proof, restored: restored)
            @case_id = digest(value: [parent, @request[:scope_sha256]])
            @candidate_id = digest(value: [@case_id, @candidate])
            @admission = { generation_id: restored[:generation][:generation_id], parent: parent, artifact_sha256: restored[:artifact_sha256] }
            @policy = review_policy
            return refused(reason: :invalid_repair_custody) unless repair_chain_custody?(parent: parent, proof: proof, restored: restored)
            return refused(reason: :repair_policy_drift) unless repair_policy_join?(binding: repair_verification_binding, parent: proof)
            return refused(reason: :invalid_rejected_history) unless repair_history_join?(binding: repair_verification_binding, parent: proof)
            return refused(reason: :invalid_task_context) unless repair_task_context_join?(binding: repair_verification_binding, parent: proof)
            return refused(reason: :invalid_selected_baseline) unless selected_parent_custody?(binding: repair_verification_binding, parent: proof)

            @repair_candidate_digests = restored[:generation][:candidate_digests].transform_keys(&:to_s)

            { success: true }
          end

          def bind_request_state(proof:)
            @request = json_load(json_dump(proof[:request]))
            @runner_scope = json_dump(settings[:canary])
            @repair_policy = json_load(json_dump(settings[:local_verification][:repair]))
            @candidate = @case_id = @candidate_id = @admission = nil
          end

          def bind_repair_sources(proof:, restored:)
            @deployment_sources = @sources
            @sources = proof[:sources].transform_keys(&:to_s)
            @candidate = restored[:generation][:candidate_sources].transform_keys(&:to_s)
            @repair_parent_execution = proof
            @repair_rejected_history = restored[:generation].dig(:binding, :rejected_history)
            @repair_task_context = restored[:generation].dig(:binding, :task_context)
            @repair_selected_baseline = restored[:generation].dig(:binding, :selected_baseline)
          end

          def repair_chain_custody?(parent:, proof:, restored:)
            return false unless restored[:artifact] == "repair-#{parent[:id]}.json"

            root = @repair_store_root || @root
            artifact_path = File.join(root, restored[:artifact])
            marker_path = File.join(root, "repair-attempt-#{parent[:id]}.json")
            artifact = read(path: artifact_path, limit: @limits[:input_bytes] * 8)
            marker = read(path: marker_path, limit: @limits[:input_bytes] * 8)
            return false unless artifact && marker && Digest::SHA256.hexdigest(artifact) == restored[:artifact_sha256]

            valid = Legion::Extensions::MindGrowth::Helpers::RepairProposalCustody.new.valid?(
              proposal: json_load(artifact), admission: json_load(marker), parent: proof, sources: @candidate,
              rejected_history: repair_history_projection(parent: proof), task_context: repair_task_context_projection(parent: proof)
            )
            return false unless valid

            @watched[artifact_path] = restored[:artifact_sha256]
            @watched[marker_path] = Digest::SHA256.hexdigest(marker)
            @watched[File.join(@root, "#{parent[:kind]}-record-#{parent[:id]}.json")] = proof[:record_sha256]
            true
          end

          def verify_restored_repair(restored:)
            binding = repair_verification_binding
            path = File.join(@root, "repair-verification-#{restored[:generation][:generation_id]}.json")
            File.open("#{path}.lock", File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
              return refused(reason: :verification_busy) unless lock.stat.file? && lock.stat.nlink == 1 && lock.flock(File::LOCK_EX | File::LOCK_NB)

              refusal = restore_canonical_before_refusal(binding: binding)
              return refusal if refusal
              return restore_repair_result(path: path, binding: binding) if File.exist?(path)

              if fixture_repair?
                assess_fixture_repair(path: path, binding: binding)
              else
                enrollment = settings.dig(:local_verification, :enrollment)
                if enrollment
                  unless SuccessorEnrollment.review_pinned?(validation: @policy[:validation], route: enrollment[:route], limit: @limits[:output_tokens])
                    return refused(reason: :unpinned_independent_review)
                  end

                  # A crash after dispatch consumes the review slot even when
                  # the final receipt did not reach disk.
                  return refused(reason: :review_already_attempted) if lock.size.positive?

                  lock.write(digest(value: binding))
                  lock.flush
                  lock.fsync
                end
                assess(path: path, binding: binding, classification: 'model_generated_repair')
              end
            end
          end

          def fixture_repair?
            @scope.key?(:asset)
          end

          def repair_verification_binding
            value = binding_record.merge(source_digests: source_digests(sources: @deployment_sources), before_digests: source_digests(sources: @sources))
            path = Legion::Extensions::Eval::Helpers::SpecRunner.instance_method(:run).source_location.first
            checksum = Digest::SHA256.file(path).hexdigest
            @watched[path] = checksum
            api = fixture_repair? ? 'evaluate_behavior' : 'review_generated'
            value[:verifier] = { name: "Legion::Extensions::Eval::Client##{api}", source_sha256: Digest::SHA256.file(__FILE__).hexdigest,
                                 runner: { path: path, sha256: checksum } }
            value[:rejected_history] = @repair_rejected_history if @request.key?(:rejected_history)
            value[:task_context] = @repair_task_context if @request.key?(:task_context)
            value[:comparison] = @comparison_binding if @comparison_binding
            value[:selected_baseline] = @repair_selected_baseline if @request.key?(:selected_baseline)
            if canonical_baseline_request?(request: @request)
              helper = Legion::Extensions::Eval::Helpers::SourceSnapshot.instance_method(:stage).source_location.first
              @watched[helper] = Digest::SHA256.file(helper).hexdigest
              value[:verifier][:source_snapshot] = { path: helper, sha256: @watched[helper] }
              value[:source_snapshot] = @baseline_snapshot_metadata
              handoff = Legion::Extensions::MindGrowth::Helpers::CanonicalEvalHandoff.instance_method(:build).source_location.first
              @watched[handoff] = Digest::SHA256.file(handoff).hexdigest
            end
            value
          end

          def assess_fixture_repair(path:, binding:)
            return refused(reason: :stale_verification) unless current?

            reviews = fixture_repair_reviews(binding: binding)
            return reviews unless reviews[:success]

            before, candidate = reviews.values_at(:baseline, :candidate)

            qualification = repair_qualification(before: before, candidate: candidate)
            record = { binding: binding, classification: 'behavioral_revision', before_sources: @sources, candidate_sources: @candidate,
                       baseline: before, candidate: candidate, qualification: qualification,
                       qualified: qualification[:passed], approved: false }
            valid = native_execution_custody?(record: record, kind: 'verification')
            record[:qualified] = record[:qualification][:passed] = (record[:qualified] == true && valid)
            record[:verification_id] = digest(value: record)
            File.open(path, 'wx', 0o600) { |file| file.write(json_dump(record)) }
            publish_record(record: record)
            repair_behavior_result(record: record, path: path)
          end

          def evaluate_repair_behavior(evaluator:, sources:)
            evaluator.evaluate_behavior(code: "#{@prelude}\n#{sources.fetch(@request[:path])}", spec_code: @spec)
          end

          def fixture_repair_reviews(binding:)
            return canonical_reviews(binding: binding, review_candidate: false) if canonical_baseline_request?(request: @request)

            evaluator = spec_evaluator
            before = evaluate_repair_behavior(evaluator: evaluator, sources: @sources)
            return refused(reason: :stale_verification) unless current?

            candidate = evaluate_repair_behavior(evaluator: evaluator, sources: @candidate)
            return refused(reason: :stale_verification) unless current?

            { success: true, baseline: before, candidate: candidate }
          end

          def repair_qualification(before:, candidate:)
            original = before.dig(:stages, :specs)
            proposed = candidate.dig(:stages, :specs)
            original_counts = suite_counts(stage: original)
            proposed_counts = suite_counts(stage: proposed)
            passed = failed_examples?(stage: original) && proposed.is_a?(Hash) && proposed[:passed] == true &&
                     proposed[:exit_code].zero? && original_counts && proposed_counts && proposed_counts[:failures].zero? &&
                     original_counts.values_at(:examples, :pending) == proposed_counts.values_at(:examples, :pending) &&
                     repair_suite_ids(stage: original).any? && repair_suite_ids(stage: original) == repair_suite_ids(stage: proposed)
            { passed: passed == true, baseline: original, candidate: proposed,
              baseline_counts: original_counts, candidate_counts: proposed_counts }
          end

          def repair_suite_ids(stage:)
            Array(stage&.dig(:evidence, :examples)).map { |row| row[:id] }.sort
          end

          def restore_repair_result(path:, binding:)
            bytes = read(path: path, limit: @limits[:input_bytes] * 8)
            return refused(reason: :invalid_verification_record) unless bytes

            record = json_load(bytes)
            unless record.is_a?(Hash) && record[:verification_id] == digest(value: record.except(:verification_id))
              return refused(reason: :invalid_verification_record)
            end
            return refused(reason: :invalid_verification_record) unless digest(value: record[:binding]) == digest(value: binding)
            return refused(reason: :invalid_verification_record) unless digest(value: record[:candidate_sources]) == digest(value: @candidate) && current?

            publish_record(record: record)
            record[:classification] == 'behavioral_revision' ? repair_behavior_result(record: record, path: path) : result(record: record, path: path)
          end

          def repair_behavior_result(record:, path:)
            valid = native_execution_custody?(record: record, kind: 'verification')
            stage = record.dig(:candidate, :stages, :specs)
            { success: valid, status: :revision_evaluated, qualified: valid && record[:qualified] == true, approved: false,
              assessment_status: if valid
                                   stage[:passed] ? :passed : :failed
                                 else
                                   :unassessed
                                 end,
              verification_id: record[:verification_id], generation_id: record.dig(:binding, :admission, :generation_id),
              parent: record.dig(:binding, :admission, :parent), artifact: File.basename(path),
              reason: valid ? :independent_behavioral_regrade : :invalid_execution_custody }
          end

          def consumed_repair_chain?(record:)
            return false unless consumed_repair_sources?(record: record)

            admission = record.dig(:binding, :admission)
            return false unless repair_admission?(admission: admission)

            parent = admission[:parent]
            proof = self.class.new.execution_evidence(**parent)
            return false unless consumed_repair_parent?(record: record, proof: proof)

            comparison = record.dig(:binding, :comparison)
            if comparison && !comparison_chain?(comparison: comparison, admission: admission, parent: parent, verification_id: record[:verification_id])
              return false
            end

            proposal, marker = admitted_proposal(admission: admission, root: comparison&.[](:store))
            return false unless proposal && marker

            consumed_repair_proposal?(record: record, parent: proof, proposal: proposal, marker: marker)
          end

          def consumed_repair_sources?(record:)
            record[:before_sources].is_a?(Hash) && record[:before_sources].values.all?(String)
          end

          def consumed_repair_parent?(record:, proof:)
            proof && !%w[behavioral_revision model_generated_repair].include?(proof[:classification]) &&
              repair_policy_join?(binding: record[:binding], parent: proof) &&
              repair_history_join?(binding: record[:binding], parent: proof) &&
              repair_task_context_join?(binding: record[:binding], parent: proof) &&
              selected_parent_custody?(binding: record[:binding], parent: proof) &&
              digest(value: record[:before_sources]) == digest(value: proof[:sources]) &&
              digest(value: source_digests(sources: record[:before_sources])) == digest(value: record[:binding][:before_digests])
          end

          def consumed_repair_proposal?(record:, parent:, proposal:, marker:)
            Legion::Extensions::MindGrowth::Helpers::RepairProposalCustody.new.valid?(
              proposal: proposal, admission: marker, parent: parent, sources: record[:candidate_sources],
              rejected_history: repair_history_projection(parent: parent), task_context: repair_task_context_projection(parent: parent)
            )
          end

          def comparison_chain?(comparison:, admission:, parent:, verification_id:)
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return false unless workspace[:success]

            proof = self.class.new.execution_evidence(kind: parent[:kind], id: parent[:id])
            return false unless proof

            expected = winning_comparison(root: workspace[:path], proof: proof)
            return false unless expected && expected[:qualification_id] == verification_id &&
                                expected.slice(:reference, :candidate_sha256, :store) == comparison

            reference = comparison[:reference]
            admission[:generation_id] == reference[:generation_id] &&
              admission[:artifact_sha256] == reference[:artifact_sha256] &&
              reference[:parent].slice(:kind, :id) == parent &&
              private_store?(path: comparison[:store], expected: comparison_store(root: workspace[:path], comparison: comparison))
          end

          def repair_history_projection(parent:)
            reference = parent.dig(:request, :rejected_history)
            return unless reference

            require 'legion/extensions/mind_growth/helpers/rejected_repair_history'
            Legion::Extensions::MindGrowth::Helpers::RejectedRepairHistory.new.read(reference: reference, parent: parent.slice(:kind, :id))
          end

          def repair_history_join?(binding:, parent:)
            Legion::Extensions::MindGrowth::Helpers::RejectedHistoryCustody.new.valid?(
              binding: binding, parent: parent, projection: repair_history_projection(parent: parent), require_mechanism: false
            )
          end

          def repair_task_context_projection(parent:)
            grant = parent.dig(:request, :task_context)
            return unless grant

            require 'legion/extensions/mind_growth/helpers/task_method_context'
            Legion::Extensions::MindGrowth::Helpers::TaskMethodContext.new.build(
              sources: parent[:sources].transform_keys(&:to_s), scope: parent.dig(:repair, :scope), grant: grant
            )
          end

          def repair_task_context_join?(binding:, parent:)
            Legion::Extensions::MindGrowth::Helpers::TaskContextCustody.new.valid?(
              binding: binding, parent: parent, projection: repair_task_context_projection(parent: parent), require_mechanism: false
            )
          end

          def repair_policy_join?(binding:, parent:)
            canonical = binding.dig(:request, :source_layout) == 'canonical' || parent.dig(:request, :source_layout) == 'canonical'
            return true unless canonical
            return false unless parent.dig(:execution, :stages, :specs) in { passed: false, exit_code: 1 }
            return false unless parent.dig(:counts, :failures).is_a?(Integer) && parent[:counts][:failures].positive?
            return false unless parent[:review_policy].is_a?(Hash) && !parent[:review_policy].empty?

            mismatches = []
            mismatches << :limits unless binding[:limits] == parent[:limits]
            %i[request repair].each do |key|
              mismatches << key unless digest(value: binding[key]) == digest(value: parent[key])
            end
            mismatches << :review_policy unless digest(value: binding[:policy]) == digest(value: parent[:review_policy])
            log.warn "operation=repair_policy_join mismatched_fields=#{mismatches.join(',')}" unless mismatches.empty?
            mismatches.empty?
          end

          def repair_admission?(admission:)
            return false unless admission.is_a?(Hash) && admission.keys.sort == %i[artifact_sha256 generation_id parent]
            return false unless checksum?(value: admission[:generation_id]) && checksum?(value: admission[:artifact_sha256])

            parent = admission[:parent]
            parent.is_a?(Hash) && parent.keys.sort == %i[id kind] && %w[evaluation verification].include?(parent[:kind]) && checksum?(value: parent[:id])
          end

          def admitted_proposal(admission:, root: nil)
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return unless workspace[:success]

            parent = admission[:parent]
            base = root || workspace[:path]
            artifact = read(path: File.join(base, "repair-#{parent[:id]}.json"), limit: @limits[:input_bytes] * 8)
            marker = read(path: File.join(base, "repair-attempt-#{parent[:id]}.json"), limit: @limits[:input_bytes] * 8)
            return unless artifact && marker && Digest::SHA256.hexdigest(artifact) == admission[:artifact_sha256]

            proposal = json_load(artifact)
            [proposal, json_load(marker)] if proposal.is_a?(Hash) && proposal[:generation_id] == admission[:generation_id]
          end
        end
      end
    end
  end
end
