# frozen_string_literal: true

require 'digest/sha2'
require 'securerandom'
require 'time'
require 'legion/json/helper'
require 'legion/llm'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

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
          include Legion::LLM::Helper

          def advance(parent:, inspect_only: false, **)
            return held(reason: :invalid_repair_action) unless [true, false].include?(inspect_only)

            prepared = prepare(parent: parent)
            return prepared unless prepared[:success]
            return prepared_input if inspect_only
            return restore if File.exist?(@artifact)
            return held(reason: :repair_already_attempted) if File.exist?(@marker)
            return held(reason: :model_unavailable) unless llm_connected?
            return held(reason: :repair_input_too_large) if @input.bytesize > @limits[:input_bytes]
            return held(reason: :stale_repair_scope) unless current?
            return held(reason: :repair_already_attempted) unless reserve

            generate
          rescue Legion::JSON::ParseError, IOError, SystemCallError, Legion::LLM::LLMError => e
            handle_exception(e, level: :warn, operation: :repair_verified_candidate)
            failed_advance(inspect_only: inspect_only)
          end

          def proposal(parent:, generation_id:, **)
            return held(reason: :invalid_repair_artifact) unless checksum?(value: generation_id)

            prepared = prepare(parent: parent)
            return prepared unless prepared[:success]

            result = restore
            return result unless result[:status] == :revision_ready
            return held(reason: :invalid_repair_artifact) unless result[:generation][:generation_id] == generation_id

            result
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :restore_repair_proposal)
            held(reason: :invalid_repair_artifact)
          end

          private

          def failed_advance(inspect_only:)
            return persist_failure(reason: :repair_error, reply: nil) if !inspect_only && @marker && File.file?(@marker) && @artifact && !File.exist?(@artifact)

            held(reason: :repair_error)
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
            result
          end

          def prepare(parent:)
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

            @root = workspace[:path]
            @parent = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.execution_evidence(**@identity)
            return held(reason: :invalid_parent_verification) unless eligible_parent?

            prepare_binding
          end

          def prepare_binding
            @parent_id = @parent[:id]
            @request = @parent[:request]
            @sources = @parent[:sources].transform_keys(&:to_s)
            @scope = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new
            points = @scope.descriptors(sources: @sources, scope: @policy[:scope])
            return held(reason: :unsupported_repair_scope) unless points && points.size <= @limits[:max_edits]
            return held(reason: :unsupported_repair_scope) unless @policy[:scope][:path] == @request[:path] &&
                                                                  @policy[:scope][:task] == @parent[:scope][:objective]

            input = Legion::Extensions::MindGrowth::Helpers::Canary.new.verification_request_input(parent: @identity, scope: @policy[:scope])
            return held(reason: input[:reason]) unless input[:success]
            return held(reason: :invalid_rejected_history) unless history_input_bound?(input: input)
            return held(reason: :invalid_task_context) unless task_context_input_bound?(input: input)

            @binding = { parent: @identity, parent_record_sha256: @parent[:record_sha256], request: @request, source_digests: source_digests(sources: @sources),
                         policy: @policy, limits: @limits, scope_selection: { source: 'operator', bounds: @policy[:scope] },
                         input_mechanism: input[:mechanism] }
            @binding[:rejected_history] = input.dig(:mechanism, :rejected_history) if @request.key?(:rejected_history)
            @binding[:task_context] = input.dig(:mechanism, :task_context) if @request.key?(:task_context)
            @binding[:review_policy] = @parent[:review_policy] if canonical_parent?
            @input = input[:input]
            @binding[:input_sha256] = Digest::SHA256.hexdigest(@input)
            @instructions = instructions.freeze
            @binding[:instructions_sha256] = Digest::SHA256.hexdigest(@instructions)
            @artifact = File.join(@root, "repair-#{@parent_id}.json")
            @marker = File.join(@root, "repair-attempt-#{@parent_id}.json")
            { success: true }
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

            value = { validation: Legion::Settings.dig(:codegen, :self_generate, :validation), review: Legion::Extensions::Eval.settings[:review] }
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
            File.open(@marker, 'wx', 0o600) { |file| file.write(json_dump(admission)) }
            true
          rescue Errno::EEXIST => e
            handle_exception(e, level: :warn, operation: :reserve_verified_repair)
            false
          end

          def generate
            log.unknown 'action=gaia_llm_call source=lex-mind-growth operation=local_verification_repair ' \
                        "parent_kind=#{@identity[:kind]} parent_id=#{@parent_id} " \
                        "call_id=#{@call_id} input_bytes=#{@input.bytesize} max_tokens=#{@limits[:output_tokens]} maximum_attempts=1"
            reply = llm_structured(
              messages: [{ role: :user, content: @input }], system: @instructions, schema: edit_schema,
              intent: { capability: :reasoning }, **request_options, maximum_attempts: 1,
              tools: [], tool_choice: { mode: :none }, debate: false,
              max_tokens: @limits[:output_tokens], include_metadata: true,
              caller: { source: 'lex-mind-growth', extension: 'lex-mind-growth', operation: 'local_verification_repair',
                        call_id: @call_id,
                        requested_by: { type: :service, identity: 'mind_growth', credential: :internal } }
            )
            return persist_failure(reason: :stale_repair_scope, reply: reply) unless current?
            return persist_failure(reason: :invalid_native_receipt, reply: reply) unless terminal_receipt?(reply: reply)
            return persist_failure(reason: :invalid_repair_response, reply: reply) unless reply in { valid: true, data: { edits: Array, **nil } }

            candidate = materialize(edits: reply[:data][:edits])
            return persist_failure(reason: :outside_repair_scope, reply: reply) unless candidate

            record = { binding: @binding, classification: 'model_generated_repair', status: 'proposed',
                       qualified: false, approved: false, admission_sha256: @admission_sha256,
                       edits: reply[:data][:edits], candidate_sources: candidate, candidate_digests: source_digests(sources: candidate),
                       native_metadata: safe_metadata(reply: reply), raw: reply[:raw], raw_sha256: Digest::SHA256.hexdigest(reply[:raw]) }
            publish(record: record)
            { success: true, status: :revision_generated, qualified: false, approved: false,
              generation_id: record[:generation_id], parent: @identity, artifact: File.basename(@artifact) }
          ensure
            metadata = safe_metadata(reply: reply) || {}
            routing = metadata.fetch(:routing, {})
            log.unknown "action=gaia_llm_result source=lex-mind-growth operation=local_verification_repair call_id=#{@call_id} " \
                        "request_id=#{metadata[:request_id]} provider=#{routing[:provider]} instance=#{routing[:instance]} model=#{routing[:model]} " \
                        "stop_reason=#{metadata.dig(:stop, :reason)} output_tokens=#{metadata.dig(:tokens, :output)}"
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
            fields = { path: { type: 'string', enum: [@request[:path]] }, before: { type: 'string', minLength: 1 }, after: { type: 'string' } }
            item = { type: 'object', additionalProperties: false, required: %w[path before after], properties: fields }
            { name: 'mind_growth_edits', strict: true,
              schema: { type: 'object', additionalProperties: false, required: ['edits'],
                        properties: { edits: { type: 'array', minItems: 1, maxItems: @limits[:max_edits], items: item } } } }
          end

          def terminal_receipt?(reply:)
            return false unless reply.is_a?(Hash) && reply[:metadata].is_a?(Hash)

            metadata = reply[:metadata]
            return false unless terminal_route?(metadata: metadata)
            return false unless metadata[:output_limit] in { requested_max_tokens: Integer => requested, effective_max_tokens: Integer => effective }
            return false unless requested == @limits[:output_tokens] && effective.positive?

            output = metadata.dig(:tokens, :output)
            output.is_a?(Integer) && output.positive? && output <= effective && reply[:raw].is_a?(String) &&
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
            return false unless enabled? && @limits == settings[:canary_limits]
            return false unless Digest::SHA256.hexdigest(instructions) == @binding[:instructions_sha256]
            return false unless current_parent_review_policy?
            return false unless json_dump(@policy) == json_dump(settings[:local_verification][:repair])
            return false unless json_dump(@request) == json_dump(settings[:local_verification][:request])
            return false unless Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve[:path] == @root

            parent = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.execution_evidence(**@identity)
            return false unless parent && parent[:id] == @parent_id && digest(value: parent) == digest(value: @parent)

            input = Legion::Extensions::MindGrowth::Helpers::Canary.new.verification_request_input(parent: @identity, scope: @policy[:scope])
            input[:success] && input[:mechanism] == @binding[:input_mechanism] && input.dig(:mechanism, :rejected_history) == @binding[:rejected_history] &&
              input.dig(:mechanism, :task_context) == @binding[:task_context] &&
              Digest::SHA256.hexdigest(input[:input]) == @binding[:input_sha256]
          end

          def restore
            bytes = read(path: @artifact)
            return held(reason: :invalid_repair_artifact) unless bytes

            record = json_load(bytes)
            return held(reason: :invalid_repair_artifact) unless record.is_a?(Hash) && record[:generation_id] == digest(value: record.except(:generation_id))
            return held(reason: :invalid_repair_artifact) unless digest(value: record[:binding]) == digest(value: @binding)
            return held(reason: record[:reason]) if record[:status] == 'rejected'

            admission = read(path: @marker)
            return held(reason: :invalid_repair_admission) unless admission && Digest::SHA256.hexdigest(admission) == record[:admission_sha256]
            return held(reason: :invalid_repair_artifact) unless terminal_receipt?(reply: { metadata: record[:native_metadata], raw: record[:raw] })

            candidate = materialize(edits: record[:edits])
            return held(reason: :invalid_repair_artifact) unless candidate && digest(value: candidate) == digest(value: record[:candidate_sources]) && current?

            { success: true, status: :revision_ready, qualified: false, approved: false, generation_id: record[:generation_id], generation: record,
              artifact: File.basename(@artifact), artifact_sha256: Digest::SHA256.hexdigest(bytes) }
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
            reply.is_a?(Hash) && reply[:metadata].is_a?(Hash) ? reply[:metadata].slice(:request_id, :output_limit, :stop, :tokens, :routing) : nil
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
