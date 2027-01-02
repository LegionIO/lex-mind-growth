# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/execution_evidence'
require 'legion/extensions/mind_growth/helpers/measured_review_context'
require 'legion/extensions/mind_growth/helpers/baseline_evaluation'
require 'legion/extensions/mind_growth/helpers/repair_verification'
require 'legion/extensions/mind_growth/helpers/canonical_verification'
require 'legion/extensions/mind_growth/helpers/selected_baseline_verification'
require 'legion/extensions/mind_growth/helpers/transfer_worker'
require 'legion/extensions/mind_growth/helpers/managed_qualification'
require 'legion/extensions/mind_growth/helpers/managed_source_record'
require 'legion/extensions/mind_growth/helpers/managed_archive'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Startup-only local verification. Proposed Ruby is never loaded here.
        # Eval owns child execution and the existing independent review policy.
        class CandidateVerification
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::JSON::Helper
          include Legion::Extensions::MindGrowth::Helpers::ExecutionEvidence
          include Legion::Extensions::MindGrowth::Helpers::BaselineEvaluation
          include Legion::Extensions::MindGrowth::Helpers::RepairVerification
          include Legion::Extensions::MindGrowth::Helpers::CanonicalVerification
          include Legion::Extensions::MindGrowth::Helpers::SelectedBaselineVerification
          include Legion::Extensions::MindGrowth::Helpers::ManagedQualification
          include Legion::Extensions::MindGrowth::Helpers::ManagedSourceRecord
          include Legion::Extensions::MindGrowth::Helpers::ManagedArchive

          REQUEST_FIELDS = %i[mode trial_id run_id scope_path scope_sha256 source_root proposal_path proposal_sha256
                              path spec_path spec_sha256 prelude_path prelude_sha256].freeze
          BASELINE_FIELDS = (REQUEST_FIELDS - %i[proposal_path proposal_sha256] + %i[suite_path suite_sha256]).freeze

          def verify(request:, canary:, read_only: false, **)
            return refused(reason: :invalid_read_only_request) unless [true, false].include?(read_only)
            return refused(reason: :invalid_verification_request) unless valid_request?(request: request)
            return refused(reason: :read_only_requires_baseline) if read_only && request[:mode] != 'baseline'
            return refused(reason: :verification_disabled) unless settings[:local_verification][:enabled] == true
            return refused(reason: :unapproved_verification_request) unless json_dump(request) == json_dump(settings[:local_verification][:request])
            return refused(reason: :growth_disabled) unless enabled?
            return refused(reason: :eval_unavailable) unless defined?(Legion::Extensions::Eval::Client)

            @request = json_load(json_dump(request))
            @runner_scope = json_dump(settings[:canary])
            @repair_policy = json_load(json_dump(settings[:local_verification][:repair]))
            @candidate = @admission = @case_id = @candidate_id = nil
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return refused(reason: workspace[:error]) unless workspace[:success]

            @root = workspace[:path]
            @limits = settings[:canary_limits].dup
            @watched = {}
            prepared = prepare(canary: canary)
            return prepared unless prepared[:success]

            @policy = review_policy
            return refused(reason: :spec_execution_required) unless @policy[:validation].is_a?(Hash) && @policy[:validation][:run_specs] == true

            binding = binding_record
            return preview_baseline(binding: binding) if read_only

            locked_verification(binding: binding)
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :verify_candidate)
            refused(reason: :verification_error)
          end

          def locked_verification(binding:)
            name = "#{baseline_seed? ? 'evaluation' : 'verification'}-#{digest(value: binding)}"
            path = File.join(@root, "#{name}.json")
            return verification_result(path: path, binding: binding) if File.exist?(path)

            unless claim_verification(path: File.join(@root, "#{name}.lock"), binding: binding)
              return verification_result(path: path, binding: binding) if File.exist?(path)

              return refused(reason: :verification_return_unavailable)
            end

            baseline_seed? ? assess_baseline(path: path, binding: binding) : assess(path: path, binding: binding)
          end
          private :locked_verification

          # Read earned evidence before Canary is loaded, without executing a
          # candidate or repeating any independent review/model call.
          def verified(verification_id:, **)
            return unless checksum?(value: verification_id)

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return unless workspace[:success]

            @limits = settings[:canary_limits].dup
            bytes = read(path: File.join(workspace[:path], "verification-record-#{verification_id}.json"), limit: @limits[:input_bytes] * 8)
            return unless bytes

            record = json_load(bytes)
            return record if managed_qualification_record?(record: record, verification_id: verification_id)
            return unless valid_approved_record?(record: record, verification_id: verification_id)

            record
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :consume_verified_candidate)
            nil
          end

          # Failed measurements are evidence for a subsequent, separately
          # admitted proposal. Reading them grants no execution permission.
          def verification(verification_id:, **)
            managed = managed_archived_qualification(verification_id: verification_id)
            return managed if managed

            request = settings[:local_verification][:request]
            return unless checksum?(value: verification_id) && valid_request?(request: request) && enabled?
            return unless settings[:local_verification][:enabled] == true

            @request = json_load(json_dump(request))
            @runner_scope = json_dump(settings[:canary])
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return unless workspace[:success]

            @root = workspace[:path]
            @limits = settings[:canary_limits].dup
            @watched = {}
            return unless prepare(canary: nil, restoring: true)[:success]

            @policy = review_policy
            binding = binding_record
            path = File.join(@root, "verification-#{digest(value: binding)}.json")
            response = restored(path: path, binding: binding)
            return unless response[:status] != :held && response[:verification_id] == verification_id

            json_load(read(path: path, limit: @limits[:input_bytes] * 8))
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_verified_candidate)
            nil
          end

          private

          def verification_result(path:, binding:)
            baseline_seed? ? restore_baseline(path: path, binding: binding) : restore_published(path: path, binding: binding)
          end

          # Exclusive creation is the durable claim. A historical empty lock or
          # an interrupted claim remains consumed until its own result arrives.
          def claim_verification(path:, binding:)
            File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |file|
              file.write(digest(value: binding))
              file.flush
              file.fsync
            end
            true
          rescue Errno::EEXIST => e
            handle_exception(e, level: :warn, operation: :claim_candidate_verification)
            false
          end

          def valid_request?(request:)
            return false unless request.is_a?(Hash)

            fields = request[:mode] == 'baseline' ? BASELINE_FIELDS : REQUEST_FIELDS
            if request.key?(:source_layout)
              extra = canonical_request_fields(request: request)
              return false unless extra

              fields += extra
            end
            fields += %i[prior_evaluation_ids rejected_history task_context selected_baseline].select { |key| request.key?(key) }
            return false unless request.size == fields.size && request.keys.all? { |key| fields.include?(key) }
            return false unless %w[operator_control generated baseline].include?(request[:mode])
            return false unless request_identity?(request: request) && request_checksums?(request: request, fields: fields)
            return false unless request_paths?(request: request, fields: fields)
            return false unless valid_supplemental_request?(request: request)

            source_path?(path: request[:path])
          end

          def request_identity?(request:)
            %i[trial_id run_id].all? { |key| request[key].is_a?(String) && request[key].match?(/\A[\w.-]{1,128}\z/) }
          end

          def canonical_request_fields(request:)
            return unless canonical_baseline_request?(request: request)

            dependency_fields = %i[verification_dependencies_path verification_dependencies_sha256]
            return [:source_layout] + dependency_fields unless request.key?(:selected_baseline)

            present = dependency_fields.select { |key| request.key?(key) }
            [:source_layout] + present if present.empty? || present.size == dependency_fields.size
          end

          def valid_supplemental_request?(request:)
            valid_prior_evaluations?(request: request) && valid_rejected_history?(request: request) &&
              valid_task_context?(request: request) && valid_selected_baseline?(request: request)
          end

          def valid_selected_baseline?(request:)
            return true unless request.key?(:selected_baseline)
            return false unless canonical_baseline_request?(request: request)

            reference = request[:selected_baseline]
            reference.is_a?(Hash) && reference.keys.sort == %i[generation_id manifest_sha256 selection_id worker_id] &&
              reference[:worker_id].is_a?(String) && reference[:worker_id].match?(/\A[a-zA-Z0-9][\w.-]{0,127}\z/) &&
              reference.except(:worker_id).values.all? { |value| checksum?(value: value) }
          end

          def valid_rejected_history?(request:)
            return true unless request.key?(:rejected_history)
            return false unless canonical_baseline_request?(request: request)

            reference = request[:rejected_history]
            reference.is_a?(Hash) && reference.keys.sort == %i[id kind record_sha256] && reference[:kind] == 'verification' &&
              checksum?(value: reference[:id]) && checksum?(value: reference[:record_sha256])
          end

          def valid_task_context?(request:)
            return true unless request.key?(:task_context)
            return false unless canonical_baseline_request?(request: request)

            grant = request[:task_context]
            return false unless grant.is_a?(Hash) && grant.keys.sort == %i[excerpt_sha256 path selector source_sha256 span]
            return false unless grant[:path] == request[:path] && %i[source_sha256 excerpt_sha256].all? { |key| checksum?(value: grant[key]) }
            return false unless task_context_selector?(selector: grant[:selector])

            task_context_span?(span: grant[:span], line: grant[:selector][:line])
          end

          def task_context_selector?(selector:)
            selector.is_a?(Hash) && selector.keys.sort == %i[line method sha256] &&
              selector[:method].is_a?(String) && !selector[:method].strip.empty? &&
              selector[:line].is_a?(Integer) && selector[:line].positive? && checksum?(value: selector[:sha256])
          end

          def task_context_span?(span:, line:)
            span.is_a?(Hash) && span.keys.sort == %i[first_line last_line] && span.values.all?(Integer) &&
              span[:first_line].positive? && span[:last_line] >= span[:first_line] && line.between?(span[:first_line], span[:last_line])
          end

          def valid_prior_evaluations?(request:)
            return true unless request.key?(:prior_evaluation_ids)

            ids = request[:prior_evaluation_ids]
            ids.is_a?(Array) && !ids.empty? && ids.all? { |id| checksum?(value: id) } && ids.uniq == ids
          end

          def request_checksums?(request:, fields:)
            fields.select { |key| key.to_s.end_with?('_sha256') }.all? { |key| checksum?(value: request[key]) }
          end

          def request_paths?(request:, fields:)
            (fields.select { |key| key.to_s.end_with?('_path') } + [:source_root]).all? do |key|
              request[key].is_a?(String) && request[key].start_with?('/')
            end
          end

          def prepare(canary:, restoring: false)
            scope = pinned(path: @request[:scope_path], expected: @request[:scope_sha256])
            return refused(reason: :invalid_verification_scope) unless scope

            @scope = json_load(scope)
            return refused(reason: :invalid_verification_scope) unless valid_scope?

            @sources = @scope[:files].to_h do |entry|
              [entry[:path], pinned(path: File.join(@request[:source_root], entry[:path]), expected: entry[:sha256])]
            end
            return refused(reason: :invalid_verification_source) unless @sources.values.all?(String)
            return refused(reason: :verification_input_too_large) if @sources.values.sum(&:bytesize) > @limits[:input_bytes]

            result = prepare_candidate_identity(canary: canary, restoring: restoring)
            return result unless result[:success]

            @spec = pinned(path: @request[:spec_path], expected: @request[:spec_sha256])
            @prelude = pinned(path: @request[:prelude_path], expected: @request[:prelude_sha256])
            return refused(reason: :invalid_verification_fixture) unless @spec.is_a?(String) && !@spec.strip.empty? && @prelude.is_a?(String)

            if @request[:mode] == 'baseline'
              @suite = pinned(path: @request[:suite_path], expected: @request[:suite_sha256])
              return refused(reason: :invalid_verification_suite) unless @suite

              return prepare_baseline_snapshot
            end

            { success: true }
          end

          def prepare_candidate_identity(canary:, restoring:)
            return { success: true } if @request[:mode] == 'baseline'

            result = prepare_candidate
            return result unless result[:success]

            @case_id = digest(value: [@scope, @request[:scope_sha256]])
            @candidate_id = digest(value: [@case_id, @candidate])
            @admission = nil
            if @request[:mode] == 'generated' && !generated_admission?(canary: canary, restoring: restoring)
              return refused(reason: :invalid_generated_admission)
            end

            { success: true }
          end

          def prepare_candidate
            proposal = pinned(path: @request[:proposal_path], expected: @request[:proposal_sha256])
            return refused(reason: :invalid_verification_proposal) unless proposal

            @proposal = json_load(proposal)
            return refused(reason: :invalid_verification_proposal) unless @proposal.is_a?(Hash) && @proposal[:edits].is_a?(Array)
            return refused(reason: :invalid_verification_proposal) unless @proposal[:edits].size.between?(1, @limits[:max_edits])
            return refused(reason: :invalid_verification_proposal) if @request[:mode] == 'operator_control' && @proposal.keys != [:edits]
            return refused(reason: :codegen_unavailable) unless defined?(Legion::Extensions::Codegen::Client)

            update = Legion::Extensions::Codegen::Client.new.apply_proposal(sources: @sources, edits: @proposal[:edits])
            return refused(reason: :invalid_verification_proposal) unless update[:success] == true

            @candidate = update[:sources]
            changed = @sources.keys.reject { |path| @sources[path] == @candidate[path] }
            return refused(reason: :outside_verification_scope) unless @candidate.keys == @sources.keys && changed == [@request[:path]]

            { success: true }
          end

          def valid_scope?
            return false unless scope_identity?

            files = @scope[:files]
            return false unless files.is_a?(Array) && files.size.between?(1, @limits[:max_files])
            return false unless files.all? { |entry| manifest_entry?(entry: entry) }

            files.uniq { |entry| entry[:path] }.size == files.size && files.any? { |entry| entry[:path] == @request[:path] }
          end

          def scope_identity?
            return false unless @scope.is_a?(Hash) && @scope[:source] == 'operator'
            return false unless @scope[:objective].is_a?(String) && !@scope[:objective].strip.empty?
            return fixture_identity? if @request[:mode] == 'baseline' && @scope.key?(:asset)

            return false unless @scope[:repository].is_a?(String) && @scope[:repository].match?(%r{\A[\w.-]+/[\w.-]+\z})
            return false unless @scope[:base_revision].is_a?(String) && @scope[:base_revision].match?(/\A[a-f0-9]{40}\z/)

            true
          end

          def fixture_identity?
            asset = @scope[:asset]
            return false unless asset.is_a?(Hash) && asset.keys.sort == %i[id kind sha256]
            return false unless %w[qualification_fixture behavioral_fixture].include?(asset[:kind]) && checksum?(value: asset[:sha256])
            return false unless asset[:id].is_a?(String) && asset[:id].match?(/\A[\w.-]{1,128}\z/)
            return false if @scope.key?(:repository) || @scope.key?(:base_revision)

            @scope[:files].is_a?(Array) && @scope[:files].any? { |row| row.is_a?(Hash) && row[:path] == @request[:path] && row[:sha256] == asset[:sha256] }
          end

          def manifest_entry?(entry:)
            entry.is_a?(Hash) && entry.keys.sort == %i[path sha256] && source_path?(path: entry[:path]) && checksum?(value: entry[:sha256])
          end

          def generated_admission?(canary:, restoring:)
            return false unless restoring || current_generated?(canary: canary)
            return false unless @proposal in { status: 'proposed', verified: false, activated: false }
            return false unless @proposal[:repository] == @scope[:repository] && @proposal[:base_revision] == @scope[:base_revision]
            return false unless @proposal[:manifest] == @scope[:files] && json_dump(settings[:canary]) == json_dump(@scope)
            return false unless checksum?(value: @proposal[:case_id]) && checksum?(value: @proposal[:candidate_id])

            grade_path = File.join(@root, "assessment-#{@proposal[:candidate_id]}.json")
            grade = read(path: grade_path, limit: @limits[:output_bytes])
            return false unless grade

            assessment = json_load(grade)
            return false unless assessment in { assessment_status: 'passed', executed: false }

            @watched[grade_path] = Digest::SHA256.hexdigest(grade)
            @case_id = @proposal[:case_id]
            return false unless digest(value: [@case_id, @candidate]) == @proposal[:candidate_id]

            @candidate_id = @proposal[:candidate_id]
            @admission = { artifact_sha256: @request[:proposal_sha256], assessment_sha256: @watched[grade_path],
                           admission_id: assessment[:admission_id], control_id: assessment[:control_id] }
          end

          def current_generated?(canary:)
            state = Legion::Extensions::MindGrowth::Helpers::Canary.new.run(generate: false)
            return false unless canary.is_a?(Hash) && state[:success] && state[:candidate_id] == canary[:candidate_id]
            return false unless state[:assessment_status] == :passed && state[:verified] == false && state[:activated] == false
            return false unless @proposal[:case_id] == state[:case_id] && @proposal[:candidate_id] == state[:candidate_id]

            @request[:proposal_path] == File.join(@root, state[:artifact])
          end

          def binding_record
            return baseline_binding if baseline_seed?

            { request: @request, scope: @scope, runner_scope_sha256: Digest::SHA256.hexdigest(@runner_scope),
              case_id: @case_id, candidate_id: @candidate_id, source_digests: source_digests(sources: @sources),
              candidate_digests: source_digests(sources: @candidate), admission: @admission, policy: @policy,
              limits: @limits,
              repair: @repair_policy,
              verifier: { name:          'Legion::Extensions::Eval::Client#review_generated',
                          source_sha256: Digest::SHA256.file(__FILE__).hexdigest } }
          end

          def assess(path:, binding:, classification: nil)
            return refused(reason: :stale_verification) unless current?

            reviews = verification_reviews(binding: binding)
            return reviews unless reviews[:success]

            before, candidate = reviews.values_at(:baseline, :candidate)

            baseline_specs = before.dig(:stages, :specs)
            candidate_specs = candidate.dig(:stages, :specs)
            baseline_counts = suite_counts(stage: baseline_specs)
            candidate_counts = suite_counts(stage: candidate_specs)
            qualified = failed_examples?(stage: baseline_specs) && candidate_specs.is_a?(Hash) && candidate_specs[:passed] == true &&
                        candidate_specs[:exit_code].zero? && baseline_counts && candidate_counts && candidate_counts[:failures].zero? &&
                        baseline_counts.values_at(:examples, :pending) == candidate_counts.values_at(:examples, :pending)
            qualified = qualified == true
            approved = candidate[:passed] == true && candidate[:verdict].to_s == 'approve'
            kind = classification || (@request[:mode] == 'operator_control' ? 'assisted_mechanics_only' : 'generated')
            record = { binding: binding, classification: kind,
                       candidate_sources: @candidate, baseline: before, candidate: candidate,
                       qualification: { passed: qualified, baseline: baseline_specs, candidate: candidate_specs,
                                        baseline_counts: baseline_counts, candidate_counts: candidate_counts },
                       approval: { passed: approved, verdict: candidate[:verdict], method: 'review_generated' },
                       qualified: qualified, approved: approved }
            record[:before_sources] = @sources if kind == 'model_generated_repair'
            enforce_canonical_publication(record: record)
            enforce_enrolled_review(record: record)
            record[:verification_id] = digest(value: record)
            File.open(path, 'wx', 0o600) { |file| file.write(json_dump(record)) }
            publish_record(record: record)
            result(record: record, path: path)
          end

          def review(evaluator:, sources:, arm:)
            code = verification_code(sources: sources)
            context = if arm == :candidate
                        diagnostics = trusted_review_diagnostics(sources: sources)
                        return refused(reason: :invalid_supplemental_diagnostics) unless diagnostics

                        Legion::Extensions::MindGrowth::Helpers::MeasuredReviewContext.new.build(
                          path: @request[:path], before: @sources.fetch(@request[:path]), after: sources.fetch(@request[:path]),
                          prelude: @prelude, diagnostics: diagnostics,
                          source_layout: canonical_baseline_request?(request: @request) ? 'canonical' : 'flat'
                        )
                      else
                        {}
                      end
            return refused(reason: :invalid_measured_review_context) if arm == :candidate && !context

            evaluator.review_generated(code: code, spec_code: @spec,
                                       context: context.merge(source: :mind_growth, operation: :local_verification, arm: arm))
          end

          def trusted_review_diagnostics(sources:)
            ids = Array(@request[:prior_evaluation_ids])
            diagnostics = ids.filter_map do |id|
              proof = execution_evidence(kind: 'evaluation', id: id)
              next unless proof && proof[:sources].is_a?(Hash) && proof[:request].is_a?(Hash)

              source = proof[:sources].transform_keys(&:to_s)[proof[:request][:path].to_s]
              side = if source == @sources.fetch(@request[:path])
                       'before'
                     else
                       (source == sources.fetch(@request[:path]) ? 'after' : nil)
                     end
              next unless side && checksum?(value: proof.dig(:request,
                                                             :prelude_sha256)) && checksum?(value: proof.dig(:request,
                                                                                                             :spec_sha256)) && checksum?(value: proof.dig(
                                                                                                               :request, :suite_sha256
                                                                                                             ))

              stage = proof.dig(:execution, :stages, :specs, :evidence)
              next unless stage.is_a?(Hash)

              diagnostic_projection(id: id, proof: proof, source: source, side: side, stage: stage)
            end
            diagnostics if diagnostics.size == ids.uniq.size
          end

          def diagnostic_projection(id:, proof:, source:, side:, stage:)
            { kind: 'evaluation', id: id, record_sha256: proof[:record_sha256], target: proof[:request][:path],
              source_sha256: Digest::SHA256.hexdigest(source), source_side: side, counts: stage[:counts], examples: stage[:examples],
              prelude_sha256: proof[:request][:prelude_sha256], spec_sha256: proof[:request][:spec_sha256],
              suite_sha256: proof.dig(:request, :suite_sha256), runner_sha256: proof[:runner_sha256] }
          end

          def restored(path:, binding:)
            bytes = read(path: path, limit: @limits[:input_bytes] * 8)
            return refused(reason: :invalid_verification_record) unless bytes

            record = json_load(bytes)
            return refused(reason: :invalid_verification_record) unless record.is_a?(Hash) && digest(value: record[:binding]) == digest(value: binding)
            return refused(reason: :invalid_verification_record) unless record[:verification_id] == digest(value: record.except(:verification_id))
            return refused(reason: :invalid_verification_record) unless digest(value: record[:candidate_sources]) == digest(value: @candidate) && current?

            result(record: record, path: path)
          end

          def publish_record(record:, kind: 'verification')
            path = File.join(@root, "#{kind}-record-#{record[:"#{kind}_id"]}.json")
            bytes = json_dump(record)
            if File.exist?(path)
              raise IOError, 'A verification identity changed' unless read(path: path, limit: @limits[:input_bytes] * 8) == bytes

              log.debug { "operation=publish_candidate_record kind=#{kind} record_id=#{record[:"#{kind}_id"]} status=replayed" }
              return
            end
            written = File.open(path, 'wx', 0o400) { |file| file.write(bytes) }
            log.info "operation=publish_candidate_record kind=#{kind} record_id=#{record[:"#{kind}_id"]} status=published " \
                     "qualified=#{record[:qualified]} approved=#{record[:approved]}"
            written
          end

          def restore_published(path:, binding:)
            response = restored(path: path, binding: binding)
            publish_record(record: json_load(read(path: path, limit: @limits[:input_bytes] * 8))) unless response[:status] == :held
            response
          end

          def enforce_enrolled_review(record:)
            return unless record[:approved] && !enrolled_review_valid?(record: record)

            record[:approved] = record[:approval][:passed] = false
            record[:approval][:reason] = 'invalid_review_receipt'
          end

          def enrolled_review_valid?(record:)
            enrollment = settings.dig(:local_verification, :enrollment)
            return true unless enrollment

            route = enrollment[:route]
            Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.review_pinned?(validation: record.dig(:binding, :policy, :validation), route: route) &&
              Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.review_observed?(review: record.dig(:candidate, :stages, :llm_review), route: route)
          end

          def valid_approved_record?(record:, verification_id:)
            return false unless record.is_a?(Hash) && (!record.key?(:schema_version) || record[:schema_version] == 1) &&
                                record[:verification_id] == verification_id
            return false unless digest(value: record.except(:verification_id)) == verification_id

            scope = record[:binding].is_a?(Hash) && record[:binding][:scope]
            return false unless scope.is_a?(Hash) && !scope.key?(:asset)
            return false unless record[:qualified] == true && record[:approved] == true
            return false unless record[:qualification].is_a?(Hash) && record[:qualification][:passed] == true
            return false unless record[:approval] in { passed: true, verdict: 'approve', method: 'review_generated' }

            enrolled_review_valid?(record: record) && consumed_binding?(record: record)
          end

          def consumed_binding?(record:)
            return false unless consumed_source_binding?(record: record) && consumed_qualification?(record: record)
            return true unless record[:classification] == 'model_generated_repair'

            consumed_repair_chain?(record: record) && native_execution_custody?(record: record, kind: 'verification')
          end

          def consumed_source_binding?(record:)
            binding = record[:binding]
            return false unless binding.is_a?(Hash) && valid_request?(request: binding[:request])
            return false unless record[:candidate_sources].is_a?(Hash) && record[:candidate_sources].values.all?(String)
            return false unless digest(value: source_digests(sources: record[:candidate_sources])) == digest(value: binding[:candidate_digests])
            return false unless digest(value: [binding[:case_id], record[:candidate_sources]]) == binding[:candidate_id]
            return false unless consumed_inputs?(binding: binding)

            true
          end

          def consumed_qualification?(record:)
            original = record.dig(:baseline, :stages, :specs)
            candidate = record.dig(:candidate, :stages, :specs)
            before = suite_counts(stage: original)
            after = suite_counts(stage: candidate)
            failed_examples?(stage: original) && candidate.is_a?(Hash) && candidate[:passed] == true && candidate[:exit_code].zero? &&
              before && after && after[:failures].zero? && before.values_at(:examples, :pending) == after.values_at(:examples, :pending) &&
              record[:candidate][:passed] == true && record[:candidate][:verdict] == 'approve'
          end

          def consumed_inputs?(binding:)
            request = binding[:request]
            names = request[:mode] == 'baseline' ? %i[scope spec prelude suite] : %i[scope proposal spec prelude]
            names += [:verification_dependencies] if request.key?(:verification_dependencies_path)
            names.each do |name|
              bytes = read(path: request[:"#{name}_path"], limit: @limits[:input_bytes])
              return false unless bytes && Digest::SHA256.hexdigest(bytes) == request[:"#{name}_sha256"]
              return false if name == :scope && digest(value: json_load(bytes)) != digest(value: binding[:scope])
            end
            return false unless binding[:source_digests].is_a?(Hash)

            binding[:source_digests].all? do |path, expected|
              next false unless source_path?(path: path.to_s) && checksum?(value: expected)

              bytes = read(path: File.join(request[:source_root], path.to_s), limit: @limits[:input_bytes])
              bytes && Digest::SHA256.hexdigest(bytes) == expected
            end
          end

          def result(record:, path:)
            passed = record[:qualified] == true && record[:approved] == true
            review_held = record[:qualified] == true && record[:approved] == false
            status = if passed
                       :verified
                     else
                       (review_held ? :review_held : :rejected)
                     end
            reason = if passed
                       :independent_verification
                     else
                       (review_held ? :independent_review_not_approved : :verification_failed)
                     end
            { success: passed, status: status, reason: reason,
              candidate_id: @candidate_id, verification_id: record[:verification_id], artifact: File.basename(path),
              qualified: record[:qualified], approved: record[:approved] }
          end

          def current?
            return false unless enabled?
            return false unless settings[:local_verification][:enabled] == true && json_dump(settings[:local_verification][:request]) == json_dump(@request)
            return false unless json_dump(settings[:canary]) == @runner_scope && review_policy == @policy
            return false unless settings[:canary_limits] == @limits
            return false unless json_dump(settings[:local_verification][:repair]) == json_dump(@repair_policy)
            return false unless Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve[:path] == @root

            return false unless selected_baseline_current?

            @watched.all? do |path, checksum|
              bytes = read(path: path, limit: @limits[:input_bytes])
              bytes && Digest::SHA256.hexdigest(bytes) == checksum
            end
          end

          def review_policy
            value = { validation: Legion::Settings.dig(:codegen, :self_generate, :validation),
                      review:     Legion::Settings.dig(:extensions, :eval, :review) || {} }
            feature_set = settings.dig(:local_adoption, :feature_set)
            if Legion::Extensions::MindGrowth::Helpers::TransferWorker.contract_version_for_feature_set(feature_set: feature_set) == :codegen_sibling_v1
              value[:candidate_delivery] =
                'inert_snapshot'
            end
            json_load(json_dump(value))
          end

          def enabled?
            settings[:enabled] == true && settings[:autonomous_build] == true && !Legion::Settings.dig(:client, :shutting_down)
          end

          def failed_examples?(stage:)
            return false unless stage.is_a?(Hash) && stage[:passed] == false && stage[:exit_code] == 1

            counts = suite_counts(stage: stage)
            counts && counts[:examples].positive? && counts[:failures].positive?
          end

          def suite_counts(stage:)
            return unless stage.is_a?(Hash)

            counts = stage[:output].to_s.match(/\A(\d+) examples?, (\d+) failures?(?:, (\d+) pending)?\z/)
            { examples: counts[1].to_i, failures: counts[2].to_i, pending: counts[3].to_i } if counts
          end

          def pinned(path:, expected:)
            bytes = read(path: path, limit: @limits[:input_bytes])
            return unless bytes && Digest::SHA256.hexdigest(bytes) == expected

            @watched[path] = expected
            bytes
          end

          def read(path:, limit:)
            return unless File.file?(path) && File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              next unless file.stat.file? && file.stat.nlink == 1

              bytes = file.binmode.read(limit + 1).force_encoding(Encoding::UTF_8)
              bytes if bytes.bytesize <= limit && bytes.valid_encoding? && !bytes.include?("\0")
            end
          end

          def source_digests(sources:)
            sources.transform_values { |text| Digest::SHA256.hexdigest(text) }
          end

          def source_path?(path:)
            path.is_a?(String) && path.match?(%r{\A(?:[\w-]+/)*[\w-]+\.rb\z})
          end

          def checksum?(value:)
            value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)
          end

          def digest(value:)
            Digest::SHA256.hexdigest(json_dump(value))
          end

          def refused(reason:)
            log.debug { "operation=verify_candidate status=held reason=#{reason}" }
            { success: false, status: :held, reason: reason, qualified: false, approved: false }
          end
        end
      end
    end
  end
end
