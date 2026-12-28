# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'legion/json/helper'
require 'legion/extensions/eval'
require 'legion/extensions/eval/helpers/comparison_store'
require 'legion/extensions/eval/helpers/comparison_codec'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
require 'legion/extensions/mind_growth/helpers/check_comparison_attempt'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/lineage'

module Legion
  module Extensions
    module MindGrowth
      module SpecSupport
        class ColdHandoffFixture
          include Legion::JSON::Helper

          CANARY = Legion::Extensions::MindGrowth::Helpers::LocalAdoption::TARGET
          FEEDBACK = Legion::Extensions::MindGrowth::Helpers::LocalAdoption::FEEDBACK_TARGET
          BEFORE_CANARY = 'input = feedback_input(context: context)'
          AFTER_CANARY = "input = feedback_input(context: context.merge(context_variant: 'b0'))"
          BEFORE_FEEDBACK = 'data = context.merge(counterexample: @feedback)'
          AFTER_FEEDBACK = "data = context.merge(counterexample: @feedback, revision_mark: 's1')"
          G0_FEEDBACK = "data = context.merge(counterexample: @feedback, baseline_mark: 'g0')"
          OBJECTIVE = 'Preserve the approved feedback contract and repair the rejected counterexample.'
          CONTEXT_OBJECTIVE = 'Refine the approved context projection for the successor trial.'
          FEATURE_SET = 'mind_growth_context_v1'
          BASE_REVISION = 'c' * 40

          attr_reader :root, :gem_root, :worker_id, :v_b_id, :v_s_id, :e_id, :trial_scope, :repair_scope,
                      :repair, :limits, :template_request, :trial_request, :trial_policy, :canary_source,
                      :feedback_source, :successor_source, :g0_source, :context_scope_sha256, :trial_scope_sha256,
                      :baseline_state, :parent, :subject_arm, :old_input_sha256, :new_input_sha256

          def self.build(root:, worker_id:, review_receipt: nil)
            new(root: root, worker_id: worker_id, review_receipt: review_receipt).prepare
          end

          def initialize(root:, worker_id:, review_receipt: nil)
            @root = File.realpath(root)
            @review_receipt = review_receipt
            @worker_id = worker_id
            @gem_root = File.realpath(File.expand_path('../../..', __dir__))
            @canary_source = File.read(File.join(@gem_root, CANARY))
            @feedback_source = File.read(File.join(@gem_root, FEEDBACK))
            @successor_source = replace_once(@feedback_source, BEFORE_FEEDBACK, AFTER_FEEDBACK)
            @g0_source = replace_once(@feedback_source, BEFORE_FEEDBACK, G0_FEEDBACK)
            @b0_canary = replace_once(@canary_source, BEFORE_CANARY, AFTER_CANARY)
            @limits = { max_files: 6, max_edits: 16, input_bytes: 131_072, output_bytes: 65_536,
                        output_tokens: 2048, max_revisions: 1, max_recovery_attempts: 1 }
          end

          def prepare
            write_inputs
            self
          end

          def manager_settings
            {
              enabled: true, autonomous_build: true, base_path: @root, canary: @trial_scope,
              canary_limits: @limits, local_adoption: {
                                        enabled: true, worker_id: @worker_id, mode: 'verified_scope', verification_id: nil,
                scope_sha256: nil, feature_set: FEATURE_SET,
                source_scopes: { context: @context_scope_sha256, feedback: @trial_scope_sha256 },
                rollback: { enabled: false, expected_generation_id: nil }
                                      },
              local_verification: { enabled: true, input_action: 'dispatch', request: @template_request,
                                   repair: @repair, successor: @trial_policy },
              build: { max_fix_attempts: 3, timeout_ms: 120_000 }
            }
          end

          def record_baseline!(selection:)
            @baseline_state = selection.slice(:reference, :feature_set, :source_set_sha256, :source_digests, :authorities)
            Legion::Extensions::MindGrowth::Lineage::Ledger.new(path: path('lineage.jsonl')).append_record(
              generation_id: selection.fetch(:generation_id), parent_generation_id: nil,
              base_snapshot_digest: selection.fetch(:source_set_sha256), selection_ref: selection.fetch(:selected_manifest_path),
              approval_ref: @v_b_id, restart_proof_ref: selection.fetch(:selected_manifest_path),
              rollback_target: selection.fetch(:generation_id),
              actor: 'cold-handoff-fixture'
            )
            @trial_request = @template_request.merge(selected_baseline: selection.fetch(:reference))
            @parent = { kind: 'evaluation', id: '0' * 64 }
            write_evaluation
            @parent[:id] = @e_id
            @parent[:record_sha256] = Digest::SHA256.file(evaluation_path).hexdigest
            @proof = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.execution_evidence(**@parent)
            @case_id = digest([@parent.slice(:kind, :id), @trial_request[:scope_sha256]])
            @subject_arm = digest('cold-handoff-subject')[0, 32]
            @g0_arm = digest('cold-handoff-g0')[0, 32]
            @unchanged_arm = digest('cold-handoff-unchanged')[0, 32]
            @subject_reference = nil
            @parent
          end

          def complete_successor!(baseline:)
            @baseline_pid = baseline.fetch(:pid)
            @baseline_receipt = baseline.fetch(:receipt)
            @original_sha256 = baseline.fetch(:probe).fetch(:invocation)
            original = json_load(File.read(@original_sha256))
            @old_input_sha256 = original.fetch(:input_sha256)
            @mechanism = original.fetch(:mechanism)
            @baseline_loaded_sources = @baseline_receipt.fetch(:loaded_sources)
            @common_pins = Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new.common_pins(parent: @proof)
            @reset_sha256 = Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new.reset_sha256(parent: @proof)
            write_artifact_and_marker
            write_verification
            write_comparison
            write_descriptor_and_outcome
            self
          end

          def probe_job
            { canary:             @trial_scope,
              local_verification: { enabled: true, input_action: 'dispatch', request: @trial_request, repair: @repair } }
          end

          def probe_parent = @parent

          def baseline_manifest_path
            File.join(@root, 'local-adoption', @worker_id, "generation-#{@baseline_state.fetch(:reference).fetch(:generation_id)}.json")
          end

          def baseline_selection_path
            File.join(@root, 'local-adoption', @worker_id, "selection-#{@baseline_state.fetch(:reference).fetch(:selection_id)}.json")
          end

          def evaluation_path = File.join(@root, "evaluation-record-#{@e_id}.json")

          def current_generation_id
            row = json_load(File.read(File.join(@root, 'local-adoption', @worker_id, 'selected.json')))
            row[:generation_id]
          end

          private

          def write_inputs
            @prelude = "# frozen_string_literal: true\n"
            @checks = "RSpec.describe('cold handoff fixture') { it('has deterministic controls') { expect(true).to eq(true) } }\n"
            write_bytes(path('prelude.rb'), @prelude)
            write_bytes(path('checks.rb'), @checks)
            @context_scope = scope(objective: CONTEXT_OBJECTIVE, path: CANARY, source: @canary_source)
            @trial_scope = scope(objective: OBJECTIVE, path: FEEDBACK, source: @feedback_source)
            write('context-scope.json', @context_scope)
            write('trial-scope.json', @trial_scope)
            @context_scope_sha256 = Digest::SHA256.file(path('context-scope.json')).hexdigest
            @trial_scope_sha256 = Digest::SHA256.file(path('trial-scope.json')).hexdigest
            @repair_scope = repair_scope_for_feedback
            @repair = { enabled: true, scope: @repair_scope, provider: nil, instance: nil, model: nil, seed: nil,
                        temperature: 0.0, top_p: 1.0 }
            write_suite
            @template_request = baseline_request(selected_baseline: nil)
            @trial_policy = { canary: @trial_scope, cases: [{ case_id:     'cold-handoff-case',
                                                              source_file: { path:   FEEDBACK,
                                                                             sha256: sha(@feedback_source) } }], repair: @repair, request: @template_request }
            build_generated_record
          end

          def scope(objective:, path:, source:)
            source.lines.index { |row| row.include?(path == FEEDBACK ? BEFORE_FEEDBACK : BEFORE_CANARY) }
            { source: 'operator', repository: 'LegionIO/lex-mind-growth', base_revision: BASE_REVISION,
              objective: objective, files: [{ path: path, sha256: sha(source) }],
              asset: nil }.compact
          end

          def repair_scope_for_feedback
            line = @feedback_source.lines.index { |row| row.strip == BEFORE_FEEDBACK } + 1
            { path: FEEDBACK, source_sha256: sha(@feedback_source), task: OBJECTIVE,
              statements: [{ method: 'feedback_input', line: line, sha256: sha(BEFORE_FEEDBACK) }] }
          end

          def baseline_request(selected_baseline:)
            { mode: 'baseline', source_layout: 'canonical', trial_id: 'cold-handoff', run_id: 'cold-handoff-evaluation',
              scope_path: path('trial-scope.json'), scope_sha256: @trial_scope_sha256, source_root: @gem_root,
              path: FEEDBACK, spec_path: path('checks.rb'), spec_sha256: sha(@checks),
              prelude_path: path('prelude.rb'), prelude_sha256: sha(@prelude), suite_path: path('suite.json'),
              suite_sha256: File.file?(path('suite.json')) ? Digest::SHA256.file(path('suite.json')).hexdigest : nil,
              selected_baseline: selected_baseline }.compact
          end

          def write_suite
            rows = (1..4).map do |index|
              native = "./spec/feedback_spec.rb[1:#{index}]"
              { check_id: "cold.#{index}", native_rspec_id: native, opaque_example_id: sha([sha(@checks), native]) }
            end
            @suite_rows = rows
            suite = { schema_version: 1, source_sha256: sha(@feedback_source), spec_sha256: sha(@checks),
                      prelude_sha256: sha(@prelude), verifier_sha256: sha(@checks),
                      case_manifest_sha256: sha(@trial_scope), required_pending: 0, required_suite_errors: 0,
                      required_example_count: rows.size, required_checks: rows }
            write('suite.json', suite)
          end

          def build_generated_record
            request = { mode: 'generated', trial_id: 'cold-handoff-b0', run_id: 'cold-handoff-b0',
                        scope_path: path('context-scope.json'), scope_sha256: @context_scope_sha256, source_root: @gem_root,
                        proposal_path: path('proposal.json'), path: CANARY, spec_path: path('checks.rb'), spec_sha256: sha(@checks),
                        prelude_path: path('prelude.rb'), prelude_sha256: sha(@prelude) }
            case_id = digest([@context_scope, @context_scope_sha256])
            candidate_id = digest([case_id, { CANARY => @b0_canary }])
            proposal = { status: 'proposed', verified: false, activated: false, repository: @context_scope[:repository],
                         base_revision: @context_scope[:base_revision], manifest: @context_scope[:files], case_id: case_id,
                         candidate_id: candidate_id,
                         edits: [{ path: CANARY, before: BEFORE_CANARY, after: AFTER_CANARY }] }
            write('proposal.json', proposal)
            request[:proposal_sha256] = Digest::SHA256.file(path('proposal.json')).hexdigest
            binding = { request: request, scope: @context_scope, runner_scope_sha256: sha(@context_scope), case_id: case_id,
                        candidate_id: candidate_id, source_digests: { CANARY => sha(@canary_source) },
                        candidate_digests: { CANARY => sha(@b0_canary) },
                        admission: { artifact_sha256: request[:proposal_sha256], assessment_sha256: sha('b0-assessment'),
                                     admission_id: sha('b0-admission'), control_id: sha('b0-control') },
                        policy: review_policy, limits: @limits, repair: @repair,
                        source_snapshot: { source_digests: { CANARY => sha(@canary_source), FEEDBACK => sha(@feedback_source) },
                                           target_path: CANARY, raw_target_sha256: sha(@canary_source),
                                           raw_target_bytes: @canary_source.bytesize, setup_sha256: sha(@prelude) },
                        verifier: verifier(operation: 'review_generated') }
            record = { binding: binding, classification: 'generated', candidate_sources: { CANARY => @b0_canary },
                       baseline: { stages: execution_stage(source: @canary_source, passed: false) },
                       candidate: { stages: execution_stage(source: @b0_canary, passed: true), passed: true, verdict: 'approve' },
                       qualification: { passed: true },
                       approval: { passed: true, verdict: 'approve', method: 'review_generated' },
                       qualified: true, approved: true }
            record[:verification_id] = digest(record)
            @v_b_id = record[:verification_id]
            write("verification-record-#{@v_b_id}.json", record)
          end

          def write_evaluation
            request = @trial_request
            selected = @baseline_state
            source_digests = { FEEDBACK => sha(@feedback_source) }
            snapshot = enrolled_snapshot(selected: selected, source: @feedback_source)
            execution_evidence(source: @feedback_source, passed: false,
                               snapshot: native_snapshot(source_digests: selected[:source_digests]))
            evaluation = { passed: false, verdict: 'reject', stages: execution_stage(source: @feedback_source, passed: false,
                                                                                     snapshot: native_snapshot(source_digests: selected[:source_digests])) }
            binding = { request: request, scope: @trial_scope, runner_scope_sha256: sha(@trial_scope),
                        case_id: digest([@parent, request[:scope_sha256]]), candidate_id: sha(@feedback_source),
                        source_digests: source_digests, candidate_digests: source_digests, policy: review_policy,
                        limits: @limits, repair: @repair, source_snapshot: snapshot,
                        selected_baseline: selected, verifier: verifier(operation: 'evaluate_behavior').merge(source_snapshot: source_snapshot_helper) }
            record = { binding: binding, classification: 'independent_baseline', input_sources: { FEEDBACK => @feedback_source },
                       evaluation: evaluation, counts: { examples: 4, failures: 1, pending: 0 }, approved: false }
            record[:evaluation_id] = digest(record)
            @e_id = record[:evaluation_id]
            write("evaluation-record-#{@e_id}.json", record)
          end

          def write_artifact_and_marker
            parent = @parent
            binding = { parent: parent.slice(:kind, :id), parent_record_sha256: parent[:record_sha256], request: @trial_request,
                        policy: @repair, review_policy: review_policy, limits: @limits, source_digests: { FEEDBACK => sha(@feedback_source) },
                        selected_baseline: @baseline_state, input_sha256: @old_input_sha256, input_mechanism: @mechanism,
                        comparison_execution: comparison_execution }
            raw = '{"edits":[{"path":"lib/legion/extensions/mind_growth/helpers/revision_feedback.rb"}]}'
            marker = { binding: binding, call_id: 'a' * 24, started_at: '2026-12-26T00:00:00Z', case_id: @case_id, arm_id: @subject_arm }
            artifact = { classification: 'model_generated_repair', status: 'proposed', qualified: false, approved: false,
                        binding: binding, candidate_sources: { FEEDBACK => @successor_source },
                        candidate_digests: { FEEDBACK => sha(@successor_source) },
                        edits: [{ path: FEEDBACK, before: BEFORE_FEEDBACK, after: AFTER_FEEDBACK }], raw: raw,
                        raw_sha256: sha(raw), native_metadata: { routing: { provider: 'fixture', model: 'fixture-model' },
                          request_id: 'cold-handoff-g1-request', stop: { reason: 'end_turn' },
                          output_limit: { requested_max_tokens: @limits[:output_tokens], effective_max_tokens: @limits[:output_tokens] },
                          tokens: { output: 128 } } }
            marker[:binding] = artifact[:binding]
            artifact[:admission_sha256] = digest(marker)
            artifact[:generation_id] = digest(artifact)
            @g1_id = artifact[:generation_id]
            @artifact = artifact
            @marker = marker
            @artifact_sha256 = write_private_artifact(artifact: artifact, marker: marker)
            @subject_reference = { kind: 'repair_generation', generation_id: @g1_id,
                                  admission_sha256: digest(marker), artifact_sha256: @artifact_sha256,
                                  arm_id: @subject_arm, parent: @parent }
          end

          def write_verification
            source_digests = { FEEDBACK => sha(@feedback_source) }
            candidate_digests = { FEEDBACK => sha(@successor_source) }
            binding = { request: @trial_request, scope: @trial_scope, runner_scope_sha256: sha(@trial_scope),
                        case_id: @case_id, candidate_id: digest([@case_id, { FEEDBACK => @successor_source }]),
                        source_digests: source_digests, candidate_digests: candidate_digests,
                        before_digests: source_digests, admission: { generation_id: @g1_id, artifact_sha256: @artifact_sha256,
                          parent: @parent.slice(:kind, :id) }, policy: review_policy, limits: @limits, repair: @repair,
                        source_snapshot: enrolled_snapshot(selected: @baseline_state, source: @feedback_source),
                        selected_baseline: @baseline_state,
                        verifier: verifier(operation: 'review_generated').merge(source_snapshot: source_snapshot_helper),
                        comparison: { reference: @subject_reference, candidate_sha256: sha(@successor_source),
                                      store: File.join(@root, 'comparison-arms', @subject_arm) } }
            baseline = execution_stage(source: @feedback_source, passed: false,
                                       snapshot: native_snapshot(source_digests: @baseline_state[:source_digests]), pid: 20_001)
            candidate_digests = @baseline_state[:source_digests].merge(FEEDBACK => sha(@successor_source))
            candidate = execution_stage(source: @successor_source, passed: true,
                                        snapshot: native_snapshot(source_digests: candidate_digests), pid: 20_002)
            record = { binding: binding, classification: 'model_generated_repair', before_sources: { FEEDBACK => @feedback_source },
                       candidate_sources: { FEEDBACK => @successor_source },
                       baseline: { stages: baseline }, candidate: { stages: candidate, passed: true, verdict: 'approve' },
                       qualification: { passed: true }, approval: { passed: true, verdict: 'approve', method: 'review_generated' },
                       execution_custody: { passed: true }, qualified: true, approved: true }
            record[:verification_id] = digest(record)
            @v_s_id = record[:verification_id]
            write("verification-record-#{@v_s_id}.json", record)
          end

          def write_comparison
            FileUtils.mkdir_p(path('comparison-arms', @subject_arm), mode: 0o700)
            FileUtils.mkdir_p(path('comparison-arms', @g0_arm), mode: 0o700)
            FileUtils.mkdir_p(path('comparison-arms', @unchanged_arm), mode: 0o700)
            FileUtils.mkdir_p(path('controls'), mode: 0o700)
            controls = %w[spec prelude mapping control].to_h do |name|
              file = path('controls', "#{name}.txt")
              write_bytes(file, "cold handoff #{name}\n")
              [:"#{name}_file", { path: file, sha256: Digest::SHA256.file(file).hexdigest }]
            end
            case_row = controls.merge(case_id: @case_id, original_source_sha256: sha(@feedback_source),
                                      prior_positive_check_ids: @suite_rows.drop(1).map { |row| row[:opaque_example_id] },
                                      reset_sha256: @reset_sha256, shared_parent: @parent)
            codec = Legion::Extensions::Eval::Helpers::ComparisonCodec
            store = Legion::Extensions::Eval::Helpers::ComparisonStore.new(root: path('comparison'), bytes: 4_194_304)
            plan_payload = { definition: { arms: [@g0_arm, @subject_arm, @unchanged_arm].sort, cases: [case_row] },
                             schema_version: 1, comparison_id: 'cold-handoff-comparison', order: [],
                             common_pins: @common_pins, origin_commitment_sha256: sha('cold-handoff-commitment') }
            plan = store.write(name: 'plan.json', payload: plan_payload)
            scorecard = store.write(name: 'scorecard.json', payload: { plan_id: plan[:id], status: 'scored',
              scores: { @subject_arm => 1.0, @g0_arm => 0.5, @unchanged_arm => 0.5 }, lost_prior_positives: { @subject_arm => [] } })
            decision = store.write(name: 'decision.json', payload: { plan_id: plan[:id], status: 'win', reason: nil,
              subject_arm_id: @subject_arm })
            [[@g0_arm, sha(@g0_source)], [@subject_arm, sha(@successor_source)], [@unchanged_arm, sha(@feedback_source)]].each do |arm, implementation|
              store.write(name:    "execution-#{codec.digest(value: { arm_id: arm, case_id: @case_id })}.json",
                          payload: { proof: { arm_id: arm, case_id: @case_id, implementation_sha256: implementation } })
            end
            @comparison_ids = { plan: plan[:id], scorecard: scorecard[:id], decision: decision[:id],
                               decision_record_sha256: decision[:record_sha256], scorecard_record_sha256: scorecard[:record_sha256] }
            @g0_reference = { kind: 'repair_generation', generation_id: sha('g0-generation'), admission_sha256: sha('g0-admission'),
                              artifact_sha256: sha('g0-artifact'), arm_id: @g0_arm, parent: @parent }
            @g0_row = { candidate_sha256: sha(@g0_source), reference: @g0_reference, request_id: 'cold-handoff-g0-request', input_sha256: @old_input_sha256 }
            @g1_row = { candidate_sha256: sha(@successor_source), reference: @subject_reference,
                        request_id: 'cold-handoff-g1-request', input_sha256: @old_input_sha256 }
            private_store = Legion::Extensions::Eval::Helpers::ComparisonStore.new(root: path('comparison-private'), bytes: 4_194_304)
            proposals = { g0: @g0_row, g1: @g1_row }
            proposal_digest = codec.digest(value: proposals)
            private_store.write(name:    "qualification-#{@g0_arm}.json",
                                payload: { proposals_digest: proposal_digest,
                                           verification_id:  sha('cold-handoff-g0-qualification') })
            private_store.write(name: "qualification-#{@subject_arm}.json", payload: { proposals_digest: proposal_digest, verification_id: @v_s_id })
          end

          def write_descriptor_and_outcome
            g0_qualification = sha('cold-handoff-g0-qualification')
            descriptor = { plan_id: @comparison_ids[:plan], scorecard_id: @comparison_ids[:scorecard], decision_id: @comparison_ids[:decision],
                          base: { parent: @parent, source_sha256: sha(@feedback_source) }, second_proposals: { g0: @g0_row, g1: @g1_row },
                          qualifications: { g0: g0_qualification, g1: @v_s_id },
                          comparison_arm_roles: { @subject_arm => 'subject', @g0_arm => 'g0', @unchanged_arm => 'unchanged' } }
            write('recursion-evidence.json', descriptor)
            input = { success: true, status: 'win', reason: nil, evidence_path: path('recursion-evidence.json'),
                      qualifications: descriptor[:qualifications], parent: @parent,
                      decision: { plan_id: @comparison_ids[:plan], scorecard_id: @comparison_ids[:scorecard], decision_id: @comparison_ids[:decision],
                                  record_sha256: @comparison_ids[:decision_record_sha256], status: 'win', reason: nil, subject_arm_id: @subject_arm },
                      scorecard: { plan_id: @comparison_ids[:plan], scorecard_id: @comparison_ids[:scorecard], decision_id: @comparison_ids[:decision],
                                   record_sha256: @comparison_ids[:scorecard_record_sha256], status: 'scored', scores: { @subject_arm => 1.0 },
                                   lost_prior_positives: { @subject_arm => [] } }, proposals: { g0: @g0_row, g1: @g1_row } }
            record = { input: input, status: 'win', reason: nil }
            envelope = { id: Legion::Extensions::Eval::Helpers::ComparisonCodec.digest(value: record), record: record }
            write("successor-outcome-#{@e_id}.json", envelope)
          end

          def comparison_execution
            { schema_version: 1, arm_id: @subject_arm, case_id: @case_id, common_pins: @common_pins,
              implementation: @baseline_state, loaded: @baseline_receipt.slice(:loaded, :pid, :reference, :source_set_sha256, :loaded_sources),
              parent: @parent, producer_pid: @baseline_pid, reset_sha256: @reset_sha256 }
          end

          def write_private_artifact(artifact:, marker:)
            path('comparison-arms', @subject_arm)
            write("comparison-arms/#{@subject_arm}/repair-#{@e_id}.json", artifact)
            write("comparison-arms/#{@subject_arm}/repair-attempt-#{@e_id}.json", marker)
            Digest::SHA256.file(path("comparison-arms/#{@subject_arm}/repair-#{@e_id}.json")).hexdigest
          end

          def execution_stage(source:, passed:, snapshot: nil, pid: 10_001)
            evidence = execution_evidence(source: source, passed: passed, snapshot: snapshot, pid: pid)
            stage = evidence_stage(evidence: evidence, passed: passed)
            stage[:llm_review] = @review_receipt if passed && @review_receipt
            stage
          end

          def evidence_stage(evidence:, passed:)
            { specs: { passed: passed, exit_code: passed ? 0 : 1,
                       output: passed ? '4 examples, 0 failures' : '4 examples, 1 failure', evidence: evidence } }
          end

          def execution_evidence(source:, passed:, snapshot: nil, pid: 10_001)
            counts = passed ? { errors: 0, examples: 4, failures: 0, passed: 4, pending: 0 } : { errors: 0, examples: 4, failures: 1, passed: 3, pending: 0 }
            rows = if @suite_rows
                     @suite_rows.map do |row|
                       { id:     row[:opaque_example_id],
                         status: row[:opaque_example_id] == @suite_rows.first[:opaque_example_id] && !passed ? 'failed' : 'passed' }
                     end
                   else
                     (1..4).map { |index| { id: sha("example-#{index}"), status: index == 1 && !passed ? 'failed' : 'passed' } }
                   end
            evidence = { pid: pid, exit_code: passed ? 0 : 1, code_sha256: sha(source), spec_sha256: sha(@checks),
                         report_sha256: sha("report-#{pid}"), counts: counts, examples: rows }
            evidence[:source_snapshot] = snapshot if snapshot
            evidence[:evidence_sha256] = digest(evidence)
            evidence
          end

          def enrolled_snapshot(selected:, source:)
            { target_path: FEEDBACK, raw_target_sha256: sha(source), raw_target_bytes: source.bytesize,
              setup_sha256: sha(@prelude), source_digests: selected[:source_digests] }
          end

          def native_snapshot(source_digests:)
            { target_path: FEEDBACK, setup_sha256: sha(@prelude), loader_sha256: loader_sha, source_digests: source_digests }
          end

          def source_snapshot_helper
            path_name = Legion::Extensions::Eval::Helpers::SourceSnapshot.instance_method(:stage).source_location.first
            { path: path_name, sha256: Digest::SHA256.file(path_name).hexdigest }
          end

          def verifier(operation:)
            path_name = Legion::Extensions::Eval::Helpers::SpecRunner.instance_method(:run).source_location.first
            { name: "Legion::Extensions::Eval::Client##{operation}", source_sha256: sha(File.read(__FILE__)),
              runner: { path: path_name, sha256: Digest::SHA256.file(path_name).hexdigest } }
          end

          def review_policy
            { validation: Legion::Settings.dig(:codegen, :self_generate, :validation),
              review:     Legion::Settings.dig(:extensions, :eval, :review) || {} }
          end

          def loader_sha
            path_name = Legion::Extensions::MindGrowth::Helpers::CanonicalEvalHandoff.instance_method(:build).source_location.first
            Digest::SHA256.file(path_name).hexdigest
          end

          def digest(value) = sha(json_dump(value))
          def sha(value) = Digest::SHA256.hexdigest(value.is_a?(String) ? value : json_dump(value))

          def replace_once(source, before, after)
            raise "missing fixture text #{before.inspect}" unless source.scan(before).size == 1

            source.sub(before, after)
          end

          def write(name, value)
            write_bytes(path(name), json_dump(value))
          end

          def write_bytes(file, bytes)
            FileUtils.mkdir_p(File.dirname(file), mode: 0o700)
            File.open(file, File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW, 0o600) { |handle| handle.write(bytes) }
          end

          def path(*parts) = File.join(@root, *parts)
        end
      end
    end
  end
end
