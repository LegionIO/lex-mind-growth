# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/repair_proposal_custody'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Verification restores one actual model proposal by ID, never another
        # inference call or a fabricated legacy Canary proposal/admission.
        module RepairVerification
          def verify_repair(parent:, generation_id:, **)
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

          private

          def prepare_repair_verification(parent:, proof:, restored:)
            return refused(reason: :growth_disabled) unless enabled? && settings[:local_verification][:enabled] == true
            return refused(reason: :unapproved_verification_request) unless json_dump(proof[:request]) == json_dump(settings[:local_verification][:request])

            @request = json_load(json_dump(proof[:request]))
            @runner_scope = json_dump(settings[:canary])
            @repair_policy = json_load(json_dump(settings[:local_verification][:repair]))
            @candidate = @case_id = @candidate_id = @admission = nil
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return refused(reason: workspace[:error]) unless workspace[:success]

            @root = workspace[:path]
            @limits = settings[:canary_limits].dup
            @watched = {}
            prepared = prepare(canary: nil)
            return prepared unless prepared[:success]

            @deployment_sources = @sources
            @sources = proof[:sources].transform_keys(&:to_s)
            @candidate = restored[:generation][:candidate_sources].transform_keys(&:to_s)
            @case_id = digest(value: [parent, @request[:scope_sha256]])
            @candidate_id = digest(value: [@case_id, @candidate])
            @admission = { generation_id: restored[:generation][:generation_id], parent: parent, artifact_sha256: restored[:artifact_sha256] }
            @policy = review_policy
            return refused(reason: :invalid_repair_custody) unless repair_chain_custody?(parent: parent, proof: proof, restored: restored)

            { success: true }
          end

          def repair_chain_custody?(parent:, proof:, restored:)
            return false unless restored[:artifact] == "repair-#{parent[:id]}.json"

            artifact_path = File.join(@root, restored[:artifact])
            marker_path = File.join(@root, "repair-attempt-#{parent[:id]}.json")
            artifact = read(path: artifact_path, limit: @limits[:input_bytes] * 8)
            marker = read(path: marker_path, limit: @limits[:input_bytes] * 8)
            return false unless artifact && marker && Digest::SHA256.hexdigest(artifact) == restored[:artifact_sha256]

            valid = Legion::Extensions::MindGrowth::Helpers::RepairProposalCustody.new.valid?(
              proposal: json_load(artifact), admission: json_load(marker), parent: proof, sources: @candidate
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
              return restore_repair_result(path: path, binding: binding) if File.exist?(path)

              if fixture_repair?
                assess_fixture_repair(path: path, binding: binding)
              else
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
            value
          end

          def assess_fixture_repair(path:, binding:)
            return refused(reason: :stale_verification) unless current?

            evaluator = Legion::Extensions::Eval::Client.new(trusted_specs: true, spec_evidence: true)
            before = evaluate_repair_behavior(evaluator: evaluator, sources: @sources)
            return refused(reason: :stale_verification) unless current?

            candidate = evaluate_repair_behavior(evaluator: evaluator, sources: @candidate)
            return refused(reason: :stale_verification) unless current?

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
            return false unless record[:before_sources].is_a?(Hash) && record[:before_sources].values.all?(String)

            admission = record.dig(:binding, :admission)
            return false unless repair_admission?(admission: admission)

            parent = admission[:parent]

            proof = self.class.new.execution_evidence(**parent)
            return false unless proof && !%w[behavioral_revision model_generated_repair].include?(proof[:classification])
            return false unless digest(value: record[:before_sources]) == digest(value: proof[:sources])
            return false unless digest(value: source_digests(sources: record[:before_sources])) == digest(value: record[:binding][:before_digests])

            proposal, marker = admitted_proposal(admission: admission)
            return false unless proposal

            Legion::Extensions::MindGrowth::Helpers::RepairProposalCustody.new.valid?(
              proposal: proposal, admission: marker, parent: proof, sources: record[:candidate_sources]
            )
          end

          def repair_admission?(admission:)
            return false unless admission.is_a?(Hash) && admission.keys.sort == %i[artifact_sha256 generation_id parent]
            return false unless checksum?(value: admission[:generation_id]) && checksum?(value: admission[:artifact_sha256])

            parent = admission[:parent]
            parent.is_a?(Hash) && parent.keys.sort == %i[id kind] && %w[evaluation verification].include?(parent[:kind]) && checksum?(value: parent[:id])
          end

          def admitted_proposal(admission:)
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return unless workspace[:success]

            parent = admission[:parent]
            artifact = read(path: File.join(workspace[:path], "repair-#{parent[:id]}.json"), limit: @limits[:input_bytes] * 8)
            marker = read(path: File.join(workspace[:path], "repair-attempt-#{parent[:id]}.json"), limit: @limits[:input_bytes] * 8)
            return unless artifact && marker && Digest::SHA256.hexdigest(artifact) == admission[:artifact_sha256]

            proposal = json_load(artifact)
            [proposal, json_load(marker)] if proposal.is_a?(Hash) && proposal[:generation_id] == admission[:generation_id]
          end
        end
      end
    end
  end
end
