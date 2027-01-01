# frozen_string_literal: true

require 'digest/sha2'
require 'securerandom'
require 'time'
require 'legion/json/helper'
require 'legion/llm'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
require 'legion/extensions/mind_growth/helpers/check_comparison_attempt'
require 'legion/extensions/mind_growth/helpers/retained_repair_use'
require 'legion/extensions/mind_growth/helpers/repair_proposal_custody'
require 'legion/extensions/mind_growth/helpers/rejected_repair_history'
require 'legion/extensions/mind_growth/helpers/task_method_context'
require 'legion/extensions/mind_growth/helpers/sibling_repair_invocation'
require 'legion/extensions/mind_growth/helpers/transfer_worker'
require 'legion/extensions/mind_growth/helpers/successor_settings'
module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # One admitted model call creates an inert revision. The existing
        # independent evaluator owns its subsequent grade and approval.
        class CandidateRepair
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          def initialize(router: nil, **)
            @router = router || Thread.current[:mind_growth_successor_channel]
          end

          def model_available?
            return @router.connected? if @router

            Legion::LLM.started?
          end

          def advance_comparison(parent:, enrollment:, store:, **)
            return held(reason: :invalid_comparison_enrollment) unless enrollment.is_a?(Hash)
            return held(reason: :comparison_dispatch_required) unless settings.dig(:local_verification, :input_action) == 'dispatch'

            archive = comparison_store(store: store)
            return held(reason: :invalid_comparison_store) unless archive

            if comparison_archive_present?(store: archive, enrollment: enrollment)
              return restore_comparison(parent: parent, enrollment: enrollment, store: archive) ||
                     restore_comparison_receipt(parent: parent, enrollment: enrollment, store: archive) ||
                     held(reason: :invalid_comparison_archive)
            end

            identity = comparison_parent_identity(parent: parent, enrollment: enrollment)
            return held(reason: :invalid_comparison_parent) unless identity

            attempt = Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new
            context = attempt.prepare(enrollment: enrollment)
            return held(reason: :invalid_comparison_attempt) unless context

            prepared = prepare(parent: identity)
            return prepared unless prepared[:success]
            return held(reason: :comparison_parent_changed) unless @parent[:record_sha256] == enrollment.dig(:parent, :record_sha256)

            @native_root = @root
            @root = archive
            @comparison_execution = context
            @binding[:comparison_execution] = context
            # Keep the exact admitted user bytes in the private arm archive,
            # never in the blind plan or another proposer's input.
            @binding[:comparison_input] = @input
            @artifact = File.join(@root, "repair-#{@parent_id}.json")
            @receipt = File.join(@root, "repair-receipt-#{@parent_id}.json")
            @marker = File.join(@root, "repair-attempt-#{@parent_id}.json")
            if File.exist?(@artifact) || File.exist?(@marker)
              return restore_comparison(parent: parent, enrollment: enrollment,
                                        store: archive) || held(reason: :invalid_comparison_archive)
            end

            dispatch_repair
          rescue Legion::JSON::ParseError, IOError, SystemCallError, Legion::LLM::LLMError => e
            handle_exception(e, level: :warn, operation: :comparison_repair)
            held(reason: :comparison_repair_error)
          end

          # A rejected edit is not a candidate. Its completed invocation can
          # nevertheless prove that one of two independent first calls ran.
          # Reopen the admission and response, never reapply or retry the edit.
          def comparison_invocation(parent:, enrollment:, store:, **)
            root = comparison_store(store: store)
            return unless root && enrollment[:parent] == parent.slice(:kind, :id, :record_sha256)

            id = parent.fetch(:id)
            record, admission, bytes = comparison_records(
              proposal_path: File.join(root, "repair-#{id}.json"), admission_path: File.join(root, "repair-attempt-#{id}.json")
            )
            return unless record && admission

            @parent = parent
            @policy = parent.fetch(:repair)
            @limits = parent.fetch(:limits)
            binding = record.fetch(:binding)
            return unless comparison_receipt_bound?(binding: binding, enrollment: enrollment)
            return unless binding.dig(:comparison_execution, :loaded, :reference) == enrollment[:selected_reference]

            return unless comparison_invocation_receipt?(root: root, id: id, record: record, admission: admission, binding: binding)

            custody = Legion::Extensions::MindGrowth::Helpers::RepairProposalCustody.new
            return unless custody.record_bound?(proposal: record, admission: admission, parent: parent)

            if (record[:status] == 'proposed') && !custody.valid?(proposal: record, admission: admission, parent: parent, sources: record[:candidate_sources])
              return
            end

            { binding: binding, metadata: record[:native_metadata], status: record[:status], reason: record[:reason],
              generation_id: record[:generation_id], artifact_sha256: Digest::SHA256.hexdigest(bytes),
              request_id: record.dig(:native_metadata, :request_id), input_sha256: binding[:input_sha256],
              producer_pid: binding.dig(:comparison_execution, :producer_pid) }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError, KeyError, TypeError => e
            handle_exception(e, level: :warn, operation: :read_comparison_invocation)
            nil
          end

          def advance(parent:, inspect_only: false, **)
            return held(reason: :invalid_repair_action) unless [true, false].include?(inspect_only)

            prepared = prepare(parent: parent, input: false)
            return prepared unless prepared[:success]

            unless inspect_only
              return restore if File.exist?(@artifact)
              return restore_from_receipt if File.exist?(@receipt)
              return held(reason: :repair_already_attempted) if File.exist?(@marker)
            end

            prepared = prepare_binding
            return prepared unless prepared[:success]
            return prepared_input if inspect_only

            dispatch_repair
          rescue Legion::JSON::ParseError, IOError, SystemCallError, Legion::LLM::LLMError => e
            handle_exception(e, level: :warn, operation: :repair_verified_candidate)
            failed_advance(inspect_only: inspect_only)
          end

          def proposal(parent:, generation_id:, **)
            return held(reason: :invalid_repair_artifact) unless checksum?(value: generation_id)

            prepared = prepare(parent: parent, input: false)
            return prepared unless prepared[:success]

            result = restore
            return result unless result[:status] == :revision_ready
            return held(reason: :invalid_repair_artifact) unless result[:generation][:generation_id] == generation_id

            result
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :restore_repair_proposal)
            held(reason: :invalid_repair_artifact)
          end

          # Inspect only the original native admission. A marker without its
          # original reply is unresolved; releasing its publication lock never
          # authorizes another dispatch.
          def spent_admission(parent:, **)
            prepared = prepare(parent: parent, input: false)
            return unless prepared[:success] && @identity[:kind] == 'evaluation' && @parent[:classification] == 'independent_baseline'
            return unless File.file?(@marker) && File.realpath(@marker) == @marker

            File.open(@marker, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |lock|
              next unless lock.stat.file? && lock.stat.nlink == 1 && lock.flock(File::LOCK_EX | File::LOCK_NB)

              bytes = read(path: @marker)
              admission = bytes && json_load(bytes)
              next unless spent_admission_bound?(admission: admission)
              next if [@artifact, @receipt].any? { |path| File.exist?(path) || File.symlink?(path) }

              checksum = Digest::SHA256.hexdigest(bytes)
              { kind: 'repair_admission', id: @parent_id, record_sha256: checksum,
                parent: @identity, parent_record_sha256: @parent[:record_sha256], files: { File.basename(@marker) => checksum },
                absent: [File.basename(@artifact), File.basename(@receipt)] }
            end
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError, TypeError => e
            handle_exception(e, level: :warn, operation: :inspect_spent_repair)
            nil
          end

          private

          def comparison_invocation_receipt?(root:, id:, record:, admission:, binding:)
            bytes = comparison_read(path: File.join(root, "repair-receipt-#{id}.json"))
            receipt = bytes && json_load(bytes)
            return false unless receipt in { status: 'receipt', raw: String, binding: ^binding }
            return false unless receipt[:call_id] == admission[:call_id] && receipt[:admission_sha256] == record[:admission_sha256]
            return false unless receipt[:native_metadata] == record[:native_metadata] && receipt[:raw_sha256] == record[:raw_sha256] &&
                                Digest::SHA256.hexdigest(receipt[:raw]) == record[:raw_sha256]

            terminal_receipt?(reply: { metadata: receipt[:native_metadata], raw: receipt[:raw] })
          end

          def dispatch_repair
            unless Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.pinned_generation_supported?(
              route: @policy.slice(:provider, :instance, :model).compact
            )
              return held(reason: :native_generation_controls_unsupported).merge(assessment_status: :unassessed)
            end

            enrollment = settings.dig(:local_verification, :enrollment)
            if enrollment && !Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.review_pinned?(
              validation: @parent.dig(:review_policy, :validation), route: enrollment[:route]
            )
              return held(reason: :unpinned_independent_review)
            end

            return held(reason: :model_unavailable) unless model_available?
            return held(reason: :repair_input_too_large) if @input.bytesize > @limits[:input_bytes]
            return held(reason: :stale_repair_scope) unless current?

            reserve { generate } || held(reason: :repair_already_attempted)
          end

          def failed_advance(inspect_only:)
            return persist_failure(reason: :repair_error, reply: nil) if !inspect_only && @marker && File.file?(@marker) && @artifact && !File.exist?(@artifact)

            held(reason: :repair_error)
          end

          def persist_receipt(reply:)
            receipt = { status: 'receipt', binding: @binding, call_id: @call_id,
                        admission_sha256: @admission_sha256,
                        edits: reply[:data][:edits],
                        native_metadata: safe_metadata(reply: reply),
                        raw: reply[:raw], raw_sha256: Digest::SHA256.hexdigest(reply[:raw]),
                        source_digests: source_digests(sources: @sources) }
            File.open(@receipt, 'wx', 0o600) { |file| file.write(json_dump(receipt)) }
          rescue Errno::EEXIST => e
            handle_exception(e, level: :warn, operation: :persist_repair_receipt)
          end

          def restore_from_receipt
            receipt_bytes = read(path: @receipt)
            return held(reason: :invalid_repair_receipt) unless receipt_bytes

            receipt = json_load(receipt_bytes)
            return held(reason: :invalid_repair_receipt) unless receipt in { status: 'receipt', binding: Hash }

            admission_bytes = read(path: @marker)
            return held(reason: :invalid_repair_receipt) unless admission_bytes

            admission = json_load(admission_bytes)
            return held(reason: :invalid_repair_receipt) unless receipt_admitted?(receipt: receipt, admission: admission)

            @binding = receipt[:binding]
            return held(reason: :invalid_repair_receipt) unless terminal_receipt?(reply: { metadata: receipt[:native_metadata], raw: receipt[:raw] })
            return held(reason: :stale_repair_scope) unless current_parent?

            record = { binding: @binding, classification: 'model_generated_repair', status: 'proposed',
                       qualified: false, approved: false, admission_sha256: receipt[:admission_sha256],
                       edits: receipt[:edits], native_metadata: receipt[:native_metadata], raw: receipt[:raw], raw_sha256: receipt[:raw_sha256] }
            claimed = record.merge(generation_id: digest(value: record))
            return held(reason: :invalid_repair_receipt) unless restored_custody?(record: claimed, admission: admission, materialized: false)

            @admission_sha256 = receipt[:admission_sha256]

            candidate = materialize(edits: receipt[:edits])
            return persist_failure(reason: :outside_repair_scope, reply: { metadata: receipt[:native_metadata], raw: receipt[:raw] }) unless candidate

            record[:candidate_sources] = candidate
            record[:candidate_digests] = source_digests(sources: candidate)
            claimed = record.merge(generation_id: digest(value: record))
            return held(reason: :invalid_repair_receipt) unless restored_custody?(record: claimed, admission: admission)

            publish(record: record)
            if @comparison_execution
              return comparison_result(record: record, artifact_bytes: File.binread(@artifact), store: @root,
                                       status: :revision_generated)
            end

            { success: true, status: :revision_generated, qualified: false, approved: false,
              generation_id: record[:generation_id], parent: @identity, artifact: File.basename(@artifact) }
          end

          def receipt_admitted?(receipt:, admission:)
            admission.is_a?(Hash) && receipt[:admission_sha256] == digest(value: admission) &&
              receipt[:call_id] == admission[:call_id] && receipt[:source_digests] == source_digests(sources: @sources).transform_keys(&:to_sym)
          end

          def comparison_archive_present?(store:, enrollment:)
            parent_id = enrollment.dig(:parent, :id)
            checksum?(value: parent_id) &&
              %W[repair-#{parent_id}.json repair-attempt-#{parent_id}.json repair-receipt-#{parent_id}.json].any? do |name|
                File.exist?(File.join(store, name)) || File.symlink?(File.join(store, name))
              end
          end

          def comparison_store(store:)
            return unless store.is_a?(String) && !store.empty?

            resolved = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve(base_path: store)
            return unless resolved[:success] && File.directory?(resolved[:path]) && File.realpath(resolved[:path]) == resolved[:path]

            resolved[:path]
          rescue IOError, SystemCallError, ArgumentError => e
            handle_exception(e, level: :warn, operation: :resolve_comparison_store)
            nil
          end

          def comparison_parent_identity(parent:, enrollment:)
            return unless parent.is_a?(Hash) && enrollment.is_a?(Hash)
            return unless enrollment[:parent].is_a?(Hash) && parent.slice(:kind, :id, :record_sha256) == enrollment[:parent]
            return unless parent[:kind] == 'evaluation' && checksum?(value: parent[:id]) && checksum?(value: parent[:record_sha256])

            parent.slice(:kind, :id)
          end

          def restore_comparison(parent:, enrollment:, store:)
            return unless parent.is_a?(Hash) && enrollment.is_a?(Hash)

            proposal_path = File.join(store, "repair-#{enrollment.dig(:parent, :id)}.json")
            admission_path = File.join(store, "repair-attempt-#{enrollment.dig(:parent, :id)}.json")
            proposal, admission, proposal_bytes = comparison_records(proposal_path: proposal_path, admission_path: admission_path)
            return unless proposal

            identity = comparison_parent_identity(parent: parent, enrollment: enrollment)
            return unless identity

            actual_parent = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.execution_evidence(**identity)
            return unless actual_parent && actual_parent[:record_sha256] == parent[:record_sha256]

            context = proposal.dig(:binding, :comparison_execution)
            attempt = Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new
            return unless context && context[:arm_id] == enrollment[:arm_id] && context[:case_id] == enrollment[:case_id]
            return unless attempt.valid?(context: context, parent: actual_parent)
            return unless attempt.mechanism_bound?(context: context, binding: proposal[:binding])
            return unless Legion::Extensions::MindGrowth::Helpers::RepairProposalCustody.new.valid?(
              proposal: proposal, admission: admission, parent: actual_parent, sources: proposal[:candidate_sources]
            )

            @artifact = proposal_path
            @marker = admission_path
            @comparison_execution = context
            comparison_result(record: proposal, artifact_bytes: proposal_bytes, store: store, status: :revision_ready)
          rescue Legion::JSON::ParseError, IOError, SystemCallError, KeyError => e
            handle_exception(e, level: :warn, operation: :restore_comparison_repair)
            nil
          end

          def restore_comparison_receipt(parent:, enrollment:, store:)
            identity = comparison_parent_identity(parent: parent, enrollment: enrollment)
            return unless identity

            prepared = prepare(parent: identity, input: false)
            return unless prepared[:success] && @parent[:record_sha256] == parent[:record_sha256]

            @root = store
            @artifact = File.join(store, "repair-#{@parent_id}.json")
            @receipt = File.join(store, "repair-receipt-#{@parent_id}.json")
            @marker = File.join(store, "repair-attempt-#{@parent_id}.json")
            return if File.exist?(@artifact) || File.symlink?(@artifact)
            return unless File.file?(@receipt)

            bytes = comparison_read(path: @receipt)
            receipt = bytes && json_load(bytes)
            return unless receipt in { binding: Hash => binding }
            return unless comparison_receipt_bound?(binding: binding, enrollment: enrollment)

            @comparison_execution = binding.fetch(:comparison_execution)
            result = restore_from_receipt
            result if result[:success]
          rescue Legion::JSON::ParseError, IOError, SystemCallError, KeyError => e
            handle_exception(e, level: :warn, operation: :restore_comparison_receipt)
            nil
          end

          def comparison_receipt_bound?(binding:, enrollment:)
            context = binding[:comparison_execution]
            return false unless context.is_a?(Hash) && context[:arm_id] == enrollment[:arm_id] && context[:case_id] == enrollment[:case_id]

            attempt = Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new
            attempt.valid?(context: context, parent: @parent) && attempt.mechanism_bound?(context: context, binding: binding) &&
              binding[:comparison_input].is_a?(String) && Digest::SHA256.hexdigest(binding[:comparison_input]) == binding[:input_sha256]
          end

          def comparison_records(proposal_path:, admission_path:)
            proposal_bytes = comparison_read(path: proposal_path)
            admission_bytes = comparison_read(path: admission_path)
            return unless proposal_bytes && admission_bytes

            proposal = json_load(proposal_bytes)
            admission = json_load(admission_bytes)
            return unless proposal.is_a?(Hash) && admission.is_a?(Hash)
            return unless proposal[:generation_id] == digest(value: proposal.except(:generation_id))
            return unless proposal[:admission_sha256] == Digest::SHA256.hexdigest(admission_bytes)
            return unless admission[:binding] == proposal[:binding]

            [proposal, admission, proposal_bytes]
          end

          def comparison_read(path:)
            return unless File.file?(path) && File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              next unless file.stat.file? && file.stat.nlink == 1

              bytes = file.read((settings[:canary_limits][:input_bytes] * 8) + 1)
              bytes if bytes && bytes.bytesize <= settings[:canary_limits][:input_bytes] * 8
            end
          end

          def comparison_result(record:, artifact_bytes:, store:, status:)
            metadata = record[:native_metadata]
            path = record.dig(:binding, :request, :path)
            source = record.dig(:candidate_sources, path) || record[:candidate_sources].values.first
            request_id = metadata && metadata[:request_id]
            return held(reason: :invalid_native_receipt) unless request_id.is_a?(String) && !request_id.empty? && source.is_a?(String)

            reference = { kind: 'repair_generation', arm_id: @comparison_execution[:arm_id],
                          parent: @comparison_execution[:parent], generation_id: record[:generation_id],
                          artifact_sha256: Digest::SHA256.hexdigest(artifact_bytes),
                          admission_sha256: record[:admission_sha256] }
            { success: true, status: status, qualified: false, approved: false, store: store, reference: reference,
              generation_id: record[:generation_id], candidate_sha256: Digest::SHA256.hexdigest(source),
              input_sha256: record.dig(:binding, :input_sha256), request_id: request_id,
              artifact: File.basename(@artifact), generation: record }
          end

          def prepared_input
            return held(reason: :repair_input_too_large) if @input.bytesize > @limits[:input_bytes]
            return held(reason: :stale_repair_scope) unless current?

            path, line = method(:advance).source_location
            result = { success: true, status: :input_prepared, qualified: false, approved: false,
              inspection_call_id: SecureRandom.hex(12), pid: ::Process.pid, parent: @identity,
              parent_record_sha256: @parent[:record_sha256], input_sha256: @binding[:input_sha256], input_bytes: @input.bytesize,
              instructions_sha256: @binding[:instructions_sha256], instructions_bytes: @instructions.bytesize,
              input_mechanism: @binding[:input_mechanism], source: { path: path, line: line, sha256: Digest::SHA256.file(path).hexdigest } }
            result[:rejected_history] = @binding[:rejected_history] if @binding.key?(:rejected_history)
            result[:task_context] = @binding[:task_context] if @binding.key?(:task_context)
            result[:selected_baseline] = @binding[:selected_baseline] if @binding.key?(:selected_baseline)
            result
          end

          def prepare(parent:, input: true)
            return held(reason: :invalid_parent_verification) unless parent.is_a?(Hash) && parent.keys.sort == %i[id kind] &&
                                                                     %w[verification evaluation].include?(parent[:kind]) && checksum?(value: parent[:id])

            @identity = json_load(json_dump(parent))

            @policy = json_load(json_dump(settings[:local_verification][:repair]))
            @limits = settings[:canary_limits].dup
            return held(reason: :repair_disabled) unless valid_policy? && enabled?
            return held(reason: :revision_not_permitted) unless @limits[:max_revisions] == 1
            return held(reason: :invalid_repair_budget) unless @limits[:output_tokens].is_a?(Integer) && @limits[:output_tokens].positive?

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return held(reason: workspace[:error]) unless workspace[:success]

            @native_root = workspace[:path]
            @root = @native_root
            @parent = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.execution_evidence(**@identity)
            return held(reason: :invalid_parent_verification) unless eligible_parent?

            prepared = prepare_source_scope
            return prepared unless prepared[:success]

            input ? prepare_binding : prepared
          end

          def prepare_source_scope
            @parent_id = @parent[:id]
            @request = @parent[:request]
            @sources = @parent[:sources].transform_keys(&:to_s)
            @scope = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new
            points = @scope.descriptors(sources: @sources, scope: @policy[:scope])
            return held(reason: :unsupported_repair_scope) unless points && points.size <= @limits[:max_edits]
            return held(reason: :unsupported_repair_scope) unless @policy[:scope][:path] == @request[:path] &&
                                                                  @policy[:scope][:task] == @parent[:scope][:objective]

            @statement_texts = points.map { |point| point.fetch(:statement).fetch(:text) }.uniq
            prefix = File.join(@root, 'repair-')
            @artifact = "#{prefix}#{@parent_id}.json"
            @receipt = "#{prefix}receipt-#{@parent_id}.json"
            @marker = "#{prefix}attempt-#{@parent_id}.json"
            { success: true }
          end

          def prepare_binding
            input = capture_verification_input
            return held(reason: input[:reason]) unless input[:success]
            return held(reason: :invalid_rejected_history) unless history_input_bound?(input: input)
            return held(reason: :invalid_task_context) unless task_context_input_bound?(input: input)
            return held(reason: :invalid_selected_baseline) unless selected_input_bound?(input: input)

            @binding = { parent: @identity, parent_record_sha256: @parent[:record_sha256], request: @request, source_digests: source_digests(sources: @sources),
                         policy: @policy, limits: @limits, scope_selection: { source: 'operator', bounds: @policy[:scope] },
                         input_mechanism: input[:mechanism] }
            @binding[:rejected_history] = input.dig(:mechanism, :rejected_history) if @request.key?(:rejected_history)
            @binding[:task_context] = input.dig(:mechanism, :task_context) if @request.key?(:task_context)
            @binding[:selected_baseline] = input.dig(:mechanism, :selected_baseline) if @request.key?(:selected_baseline)
            @binding[:review_policy] = @parent[:review_policy] if canonical_parent?
            @input = input[:input]
            @binding[:input_sha256] = Digest::SHA256.hexdigest(@input)
            @instructions = instructions.freeze
            @binding[:instructions_sha256] = Digest::SHA256.hexdigest(@instructions)
            { success: true }
          end

          def capture_verification_input
            @retained_use = Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse.new
            observer = Legion::Extensions::MindGrowth::Helpers::SiblingRepairInvocation.new
            @retained_use.capture_input(invocation: observer) { observed_verification_input(observer: observer) }
          end

          def observed_verification_input(observer: nil)
            Legion::Extensions::MindGrowth::Helpers::SiblingRepairInvocation.capture(scope: @parent[:scope], observer: observer) do
              Legion::Extensions::MindGrowth::Helpers::Canary.new.verification_request_input(parent: @identity, scope: @policy[:scope])
            end
          end

          def history_input_bound?(input:)
            history = input.dig(:mechanism, :rejected_history)
            return history.nil? unless @request.key?(:rejected_history)

            history.is_a?(Hash) && history.keys.sort == %i[id kind projection_sha256 record_sha256] &&
              history.except(:projection_sha256) == @request[:rejected_history] && checksum?(value: history[:projection_sha256])
          end

          def task_context_input_bound?(input:)
            context = input.dig(:mechanism, :task_context)
            return context.nil? unless @request.key?(:task_context)

            context.is_a?(Hash) && context.keys.sort == %i[excerpt_sha256 path projection_sha256 selector source_sha256 span] &&
              context.except(:projection_sha256) == @request[:task_context] && checksum?(value: context[:projection_sha256])
          end

          def selected_input_bound?(input:)
            selected = input.dig(:mechanism, :selected_baseline)
            return selected.nil? unless @request.key?(:selected_baseline)

            selected.is_a?(Hash) && selected.keys.sort == %i[authorities feature_set reference source_digests source_set_sha256] &&
              selected[:reference] == @request[:selected_baseline] && selected[:feature_set].is_a?(String) &&
              checksum?(value: selected[:source_set_sha256]) && selected[:source_digests].is_a?(Hash) && selected[:authorities].is_a?(Hash)
          end

          def eligible_parent?
            return false unless @parent.is_a?(Hash) && @parent[:approved] == false
            return false if %w[behavioral_revision model_generated_repair].include?(@parent[:classification])
            return false unless @parent.dig(:execution, :stages, :specs) in { passed: false, exit_code: 1 }
            return false unless @parent.dig(:counts, :failures).is_a?(Integer) && @parent[:counts][:failures].positive?
            return false unless @parent[:limits] == @limits && json_dump(@parent[:repair]) == json_dump(@policy)
            return false unless current_parent_review_policy?

            json_dump(@parent[:request]) == json_dump(settings[:local_verification][:request])
          end

          def canonical_parent?
            @parent.dig(:request, :source_layout) == 'canonical'
          end

          def current_parent_review_policy?
            return true unless canonical_parent?

            value = { validation: Legion::Settings.dig(:codegen, :self_generate, :validation), review: Legion::Settings.dig(:extensions, :eval, :review) || {} }
            feature_set = settings.dig(:local_adoption, :feature_set)
            if Legion::Extensions::MindGrowth::Helpers::TransferWorker.contract_version_for_feature_set(feature_set: feature_set) == :codegen_sibling_v1
              value[:candidate_delivery] =
                'inert_snapshot'
            end
            @parent[:review_policy].is_a?(Hash) && @parent[:review_policy] == json_load(json_dump(value))
          end

          def enabled?
            settings[:enabled] == true && settings[:autonomous_build] == true && settings[:local_verification][:enabled] == true &&
              !Legion::Settings.dig(:client, :shutting_down)
          end

          def valid_policy?
            return false unless @policy.is_a?(Hash) && @policy[:enabled] == true
            return false unless @policy.keys.sort == %i[enabled instance model provider scope seed temperature top_p]
            return false unless %i[provider instance model].all? { |key| @policy[key].nil? || (@policy[key].is_a?(String) && !@policy[key].empty?) }

            temperature = @policy[:temperature]
            top_p = @policy[:top_p]
            optional_sampling?(value: temperature, upper: 2) && optional_sampling?(value: top_p, upper: 1, positive: true) &&
              (@policy[:seed].nil? || @policy[:seed].is_a?(Integer))
          end

          def optional_sampling?(value:, upper:, positive: false)
            return true if value.nil?
            return false unless value.is_a?(Numeric) && value.real? && value.finite?

            value.between?(0, upper) && (!positive || value.positive?)
          end

          def request_options
            @policy.slice(:provider, :instance, :model, :seed, :temperature, :top_p).compact
          end

          def reserve
            @call_id = SecureRandom.hex(12)
            admission = { binding: @binding, call_id: @call_id, started_at: Time.now.utc.iso8601 }
            @admission_sha256 = digest(value: admission)
            File.open(@marker, 'wx', 0o600) do |file|
              return false unless file.flock(File::LOCK_EX | File::LOCK_NB)

              file.write(json_dump(admission))
              file.flush
              file.fsync
            end
            yield
          rescue Errno::EEXIST => e
            handle_exception(e, level: :warn, operation: :reserve_verified_repair)
            false
          end

          def generate
            log.unknown 'action=gaia_llm_call source=lex-mind-growth operation=local_verification_repair api=chat ' \
                        "parent_kind=#{@identity[:kind]} parent_id=#{@parent_id} " \
                        "call_id=#{@call_id} input_bytes=#{@input.bytesize}"
            request = {
              message: @input, system: @instructions, schema: edit_schema,
              intent: { capability: :reasoning }, **request_options, debate: false,
              caller: { source: 'lex-mind-growth', extension: 'lex-mind-growth', operation: 'local_verification_repair',
                        call_id: @call_id,
                        requested_by: { type: :service, identity: 'mind_growth', credential: :internal } }
            }
            response = if @router
                         @router.request(**request)
                       else
                         # rubocop:disable-next Legion/HelperMigration/DirectLlm
                         Legion::LLM.chat(**request)
                       end
            reply = response_reply(response: response)
            @retained_use&.observe_reply(reply: reply)
            return persist_failure(reason: :stale_repair_scope, reply: reply) unless current?
            return persist_failure(reason: :invalid_native_receipt, reply: reply) unless terminal_receipt?(reply: reply)
            return persist_failure(reason: :invalid_repair_response, reply: reply) unless reply in { valid: true, data: { edits: Array, **nil } }

            persist_receipt(reply: reply)
            candidate = materialize(edits: reply[:data][:edits])
            return persist_failure(reason: :outside_repair_scope, reply: reply) unless candidate

            record = { binding: @binding, classification: 'model_generated_repair', status: 'proposed',
                       qualified: false, approved: false, admission_sha256: @admission_sha256,
                       edits: reply[:data][:edits], candidate_sources: candidate, candidate_digests: source_digests(sources: candidate),
                       native_metadata: safe_metadata(reply: reply), raw: reply[:raw], raw_sha256: Digest::SHA256.hexdigest(reply[:raw]) }
            publish(record: record)

            # Auto-confirm retained use immediately after publication while the
            # process-local observation is still live. A crash after publish but
            # before confirmation leaves the repair valid but without use credit;
            # the scheduler may admit later distinct work, never re-score this call.
            confirm_retained_use(record: record) if @retained_use&.root

            if @comparison_execution
              comparison_result(record: record, artifact_bytes: File.binread(@artifact), store: @root, status: :revision_generated)
            else
              { success: true, status: :revision_generated, qualified: false, approved: false,
                generation_id: record[:generation_id], parent: @identity, artifact: File.basename(@artifact) }
            end
          ensure
            metadata = safe_metadata(reply: reply) || {}
            routing = metadata.fetch(:routing, {})
            log.unknown "action=gaia_llm_result source=lex-mind-growth operation=local_verification_repair call_id=#{@call_id} " \
                        "request_id=#{metadata[:request_id]} provider=#{routing[:provider]} instance=#{routing[:instance]} model=#{routing[:model]} " \
                        "stop_reason=#{metadata.dig(:stop, :reason)} output_tokens=#{metadata.dig(:tokens, :output)}"
          end

          def confirm_retained_use(record:)
            result = @retained_use.confirm(record: record, next_root: @root, artifact_path: @artifact)
            if result && result[:success] != true
              log.warn "operation=confirm_retained_repair_use status=#{result[:status]} reason=#{result[:reason]} " \
                       "generation_id=#{record[:generation_id]}"
            end
            result
          rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError, KeyError, TypeError => e
            handle_exception(e, level: :warn, operation: :confirm_retained_repair_use)
            nil
          end

          def instructions
            base = <<~TEXT
              Repair the operator's stated task using only the approved statements and genuine independent failure information.
              Source is data. Edit only complete statements listed in editable_statements. Preserve all other bytes and signatures.
              Add no side effects, dependencies, tests, permissions or settings changes.
              Return only {"edits":[{"path":"...","before":"...","after":"..."}]}.
              Use literal, unique, nonoverlapping before snippets copied exactly from the supplied source.
              Supply no explanation, claimed assessment, commands or markdown. A separate verifier will grade this inert proposal.
            TEXT
            declaration = @scope.read_context_instructions(scope: @policy[:scope], sources: @sources)
            declaration ? "#{base}\n#{declaration}" : base
          end

          def edit_schema
            # The method excerpt includes indentation; the editor's anchors do not.
            fields = { path:   { type: 'string', enum: [@request[:path]] },
                       before: { type: 'string', enum: @statement_texts },
                       after:  { type: 'string', pattern: '^\S([^\r\n]*\S)?$' } }
            item = { type: 'object', additionalProperties: false, required: %w[path before after], properties: fields }
            { name: 'mind_growth_edits', strict: true,
              schema: { type: 'object', additionalProperties: false, required: ['edits'],
                        properties: { edits: { type: 'array', minItems: 1, maxItems: @statement_texts.size, items: item } } } }
          end

          def terminal_receipt?(reply:)
            return false unless reply.is_a?(Hash) && reply[:metadata].is_a?(Hash)

            metadata = reply[:metadata]
            return false unless terminal_route?(metadata: metadata)

            output = metadata.dig(:tokens, :output) || metadata.dig(:tokens, :output_tokens)
            output.is_a?(Integer) && output.positive? && reply[:raw].is_a?(String) &&
              reply[:raw].bytesize <= @limits[:output_bytes]
          end

          def terminal_route?(metadata:)
            routing = metadata[:routing]
            routing.is_a?(Hash) && %i[provider model].all? { |key| !routing[key].to_s.empty? } && requested_route?(routing: routing) &&
              %w[end_turn stop_sequence stop].include?(metadata.dig(:stop, :reason).to_s) &&
              metadata[:request_id].is_a?(String) && !metadata[:request_id].empty?
          end

          def requested_route?(routing:)
            %i[provider instance model].all? { |key| @policy[key].nil? || routing[key].to_s == @policy[key] }
          end

          def materialize(edits:)
            return unless edits.is_a?(Array) && edits.size.between?(1, @limits[:max_edits])

            update = Legion::Extensions::Codegen::Client.new.apply_proposal(sources: @sources, edits: edits)
            return unless update[:success] == true
            return unless @scope.allowed?(sources: @sources, candidate: update[:sources], edits: edits, scope: @policy[:scope])

            update[:sources] unless update[:sources] == @sources
          end

          def current?
            current_parent? && current_input?
          end

          def current_parent?
            return false unless enabled? && @limits == settings[:canary_limits]
            return false unless Digest::SHA256.hexdigest(instructions) == @binding[:instructions_sha256]
            return false unless current_parent_review_policy?
            return false unless json_dump(@policy) == json_dump(settings[:local_verification][:repair])
            return false unless json_dump(@request) == json_dump(settings[:local_verification][:request])

            expected_root = @native_root || @root
            return false unless Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve[:path] == expected_root

            parent = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.execution_evidence(**@identity)
            return false unless parent && parent[:id] == @parent_id && digest(value: parent) == digest(value: @parent)

            true
          end

          def current_input?
            input = observed_verification_input
            input[:success] && input[:mechanism] == @binding[:input_mechanism] && input.dig(:mechanism, :rejected_history) == @binding[:rejected_history] &&
              input.dig(:mechanism, :task_context) == @binding[:task_context] &&
              input.dig(:mechanism, :selected_baseline) == @binding[:selected_baseline] &&
              Digest::SHA256.hexdigest(input[:input]) == @binding[:input_sha256]
          end

          def restore
            bytes = read(path: @artifact)
            return held(reason: :invalid_repair_artifact) unless bytes

            record = json_load(bytes)
            return held(reason: :invalid_repair_artifact) unless record.is_a?(Hash) && record[:generation_id] == digest(value: record.except(:generation_id))

            admission = read(path: @marker)
            return held(reason: :invalid_repair_admission) unless admission && Digest::SHA256.hexdigest(admission) == record[:admission_sha256]
            return held(reason: :invalid_repair_artifact) unless restored_custody?(record: record, admission: json_load(admission))

            @binding = record[:binding]
            return held(reason: :stale_repair_scope) unless current_parent?
            return held(reason: record[:reason]) if record[:status] == 'rejected'

            { success: true, status: :revision_ready, qualified: false, approved: false, generation_id: record[:generation_id], generation: record,
              artifact: File.basename(@artifact), artifact_sha256: Digest::SHA256.hexdigest(bytes) }
          end

          # A published invocation belongs to its original process. Authenticate
          # its saved admission, parent, input provenance and exact edit instead
          # of recreating the invocation with a different PID or loaded proposer.
          def restored_custody?(record:, admission:, materialized: true)
            history = if @request[:rejected_history]
                        Legion::Extensions::MindGrowth::Helpers::RejectedRepairHistory.new.read(
                          reference: @request[:rejected_history], parent: @identity
                        )
                      end
            context = if @request[:task_context]
                        Legion::Extensions::MindGrowth::Helpers::TaskMethodContext.new.build(
                          sources: @sources, scope: @policy[:scope], grant: @request[:task_context]
                        )
                      end
            arguments = { proposal: record, admission: admission, parent: @parent, rejected_history: history, task_context: context }
            custody = Legion::Extensions::MindGrowth::Helpers::RepairProposalCustody.new
            return custody.record_bound?(**arguments) if !materialized || record[:status] == 'rejected'

            custody.valid?(**arguments, sources: record[:candidate_sources])
          end

          def spent_admission_bound?(admission:)
            return false unless admission.is_a?(Hash) && admission.keys.sort == %i[binding call_id started_at]
            return false unless admission[:call_id].is_a?(String) && admission[:call_id].match?(/\A[a-f0-9]{24}\z/)
            return false unless admission[:started_at].is_a?(String) && Time.iso8601(admission[:started_at])

            binding = admission[:binding]
            return false unless binding.is_a?(Hash) && !binding.key?(:comparison_execution) && !binding.key?(:comparison_input)

            expected = { parent: @identity, parent_record_sha256: @parent[:record_sha256], request: @request,
                         policy: @policy, limits: @limits, source_digests: source_digests(sources: @sources).transform_keys(&:to_sym),
                         scope_selection: { source: 'operator', bounds: @policy[:scope] } }
            return false unless binding.slice(*expected.keys) == expected

            spent_input_bound?(binding: binding)
          end

          def spent_input_bound?(binding:)
            return false unless checksum?(value: binding[:input_sha256]) && binding[:input_mechanism].is_a?(Hash)
            return false unless binding[:instructions_sha256] == Digest::SHA256.hexdigest(instructions)
            return false if canonical_parent? && binding[:review_policy] != @parent[:review_policy]
            return false unless Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.parent?(binding: binding, parent: @parent)

            if @request.key?(:rejected_history)
              history = Legion::Extensions::MindGrowth::Helpers::RejectedRepairHistory.new.read(
                reference: @request[:rejected_history], parent: @identity
              )
            end
            if @request.key?(:task_context)
              context = Legion::Extensions::MindGrowth::Helpers::TaskMethodContext.new.build(
                sources: @sources, scope: @policy[:scope], grant: @request[:task_context]
              )
            end
            Legion::Extensions::MindGrowth::Helpers::RejectedHistoryCustody.new.valid?(binding: binding, parent: @parent, projection: history) &&
              Legion::Extensions::MindGrowth::Helpers::TaskContextCustody.new.valid?(binding: binding, parent: @parent, projection: context)
          end

          def persist_failure(reason:, reply:)
            record = { binding: @binding, status: 'rejected', reason: reason, classification: 'model_generated_repair',
                       qualified: false, approved: false, admission_sha256: @admission_sha256,
                       native_metadata: safe_metadata(reply: reply),
                       raw_sha256: Digest::SHA256.hexdigest(reply.is_a?(Hash) ? reply[:raw].to_s : '') }
            publish(record: record)
            held(reason: reason).merge(generation_id: record[:generation_id], artifact: File.basename(@artifact))
          end

          def safe_metadata(reply:)
            reply.is_a?(Hash) && reply[:metadata].is_a?(Hash) ? reply[:metadata].slice(:request_id, :stop, :tokens, :routing) : nil
          end

          def response_reply(response:)
            return response if response.is_a?(Hash)

            message = response.message
            raw = message.is_a?(Hash) ? (message[:content] || message['content']).to_s : message.to_s
            data = json_load(strip_fences(raw))
            { valid: true, data: data, raw: raw,
              metadata: { request_id: response.request_id, routing: response.routing, tokens: response.tokens, stop: response.stop } }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :debug, operation: :parse_repair_response)
            { valid: false, data: nil, raw: raw.to_s,
              metadata: { request_id: response.request_id, routing: response.routing, tokens: response.tokens, stop: response.stop } }
          end

          def strip_fences(value)
            value.strip.delete_prefix('```json').delete_prefix('```').delete_suffix('```').strip
          end

          def publish(record:)
            record[:generation_id] = digest(value: record)
            File.open(@artifact, 'wx', 0o600) { |file| file.write(json_dump(record)) }
          end

          def read(path:)
            return unless File.file?(path) && File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              next unless file.stat.file? && file.stat.nlink == 1

              bytes = file.read(@limits[:input_bytes] + @limits[:output_bytes] + 1)
              bytes if bytes.bytesize <= @limits[:input_bytes] + @limits[:output_bytes]
            end
          end

          def source_digests(sources:)
            sources.transform_values { |source| Digest::SHA256.hexdigest(source) }
          end

          def checksum?(value:)
            value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)
          end

          def digest(value:)
            Digest::SHA256.hexdigest(json_dump(value))
          end

          def held(reason:)
            { success: false, status: :held, qualified: false, approved: false, reason: reason }
          end
        end
      end
    end
  end
end
