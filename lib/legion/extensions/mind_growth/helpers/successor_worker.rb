# frozen_string_literal: true

require 'bundler/setup' if ENV['BUNDLE_GEMFILE'] && $PROGRAM_NAME == __FILE__
require 'rbconfig'
require 'socket'
require 'timeout'
require 'legion/logging'
require 'legion/settings'
require 'legion/json/helper'
require 'legion/llm'
require 'legion/extensions/mind_growth/helpers/successor_settings'
require 'legion/extensions/mind_growth/helpers/recovery_evidence_reader'
require 'legion/extensions/mind_growth/helpers/candidate_repair'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # A worker owns one cold binding and one reactor step. The daemon owns
        # scheduling and the router: neither provider settings nor a candidate
        # load path are arguments to the fresh interpreter.
        class SuccessorWorker
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          REVIEW_FIELDS = %i[spec_timeout_seconds spec_output_bytes project_input_bytes project_file_limit
                             minimum_confidence light_review_confidence auto_approve_confidence experiment_tie_margin review_models].freeze
          VALIDATION_FIELDS = %i[syntax_check run_specs llm_review quality_gate max_retries review_k review_models].freeze
          COMPARISON_FIELDS = %i[max_arms max_cases input_bytes record_bytes].freeze

          # Anonymous and inherited only by the immediate child. There is no
          # listener, arbitrary method dispatch, or transport retry.
          class Channel
            include Legion::JSON::Helper

            def initialize(socket:, **)
              @socket = socket
              @socket.close_on_exec = true
            end

            def write(**message)
              bytes = json_dump(message)
              raise IOError, 'Oversized Growth worker frame' if bytes.bytesize > 4_194_304

              @socket.write(bytes, "\n")
            end

            def read
              frame = @socket.gets("\n", 4_194_305)
              raise IOError, 'Incomplete Growth worker frame' unless frame&.end_with?("\n")

              message = json_load(frame)
              raise IOError, 'Invalid Growth worker frame' unless message.is_a?(Hash)

              message
            end

            def start
              request = read
              @connected = request.fetch(:connected)
              request
            end

            def connected? = @connected == true

            def request(**options)
              raise IOError, 'Growth dispatch already spent' unless connected?

              @connected = false
              write(dispatch: options)
              read.fetch(:reply)
            end
          end

          def initialize(root:, **)
            @root = root
            @channel = Thread.current[:mind_growth_successor_channel]
          end

          def resume(selection:, **)
            return held(reason: :successor_restart_mismatch) if @channel
            return held(reason: :invalid_successor_selection) unless selection.is_a?(Hash) && %w[active restart_required].include?(selection[:status].to_s) &&
                                                                     selection[:reference].is_a?(Hash)

            pins = selection.slice(:reference, :generation_id, :selection_id, :verification_id, :worker_id)
            launch(task: { role: 'g1', selection: pins })
          end

          def start_episode(selection:, **)
            return held(reason: :successor_restart_mismatch) if @channel

            if selection in { success: true, status: :restart_required, reference: nil, generation_id: nil, selection_id: nil,
                              rolled_back_from: nil, worker_id: String, feature_set: String, source_set_sha256: String }
              pins = selection.slice(:reference, :generation_id, :selection_id, :worker_id, :feature_set, :source_set_sha256)
              return launch(task: { role: 'baseline', selection: pins, episode: true })
            end

            unless selection.is_a?(Hash) && %w[active restart_required].include?(selection[:status].to_s) && selection[:reference].is_a?(Hash)
              return held(reason: :invalid_successor_selection)
            end

            pins = selection.slice(:reference, :generation_id, :selection_id, :verification_id, :worker_id)
            launch(task: { role: 'parent', selection: pins, episode: true })
          end

          def advance(role:, job:, parent:, enrollment:, store:, **)
            return held(reason: :invalid_successor_role) unless %i[g0 g1].include?(role)
            return held(reason: :invalid_successor_job) unless job.is_a?(Hash) && parent.is_a?(Hash) && enrollment.is_a?(Hash)

            target = job.dig(:local_verification, :request, :selected_baseline)
            return held(reason: :invalid_successor_enrollment) if (role == :g1) && !(target.is_a?(Hash) && enrollment[:selected_reference] == target)

            archived = archived_comparison(job: job, parent: parent, enrollment: enrollment, store: store)
            return archived if archived

            task = { role: role.to_s, job: job, parent: parent.slice(:kind, :id, :record_sha256), enrollment: enrollment, store: store }
            return perform(task: task) if @channel && role == :g1

            launch(task: task)
          end

          # This entry belongs only to a newly exec'd worker. Native Growth
          # discovery reaches Canary's LocalAdoption#load_selected exactly once.
          def self.run(socket:, **)
            channel = Channel.new(socket: socket)
            Thread.current[:mind_growth_successor_channel] = channel
            request = channel.start
            task = request.fetch(:task)
            # The parent froze the effective verifier policy. A cold process
            # must not merge default review fields back into that exact policy.
            result = Legion::Settings.with_overlay(extensions: { eval: { review: nil, comparison: nil } },
                                                   codegen:    { self_generate: { validation: nil } }) do
              Legion::Settings.with_overlay(request.fetch(:profile)) do
                require 'legion/data/local'
                require 'legion/extensions/codegen'
                require 'legion/extensions/eval'
                # G0 loads the immediate approved parent, not the active G1.
                comparison_parent = task.dig(:job, :local_verification, :request, :selected_baseline) if task[:role] == 'g0'
                Thread.current[:mind_growth_comparison_parent] = comparison_parent
                discovery = if task[:role] == 'g0' && comparison_parent.nil?
                              { local_adoption: { enabled: false } }
                            else
                              {}
                            end
                Legion::Settings.with_overlay(extensions: { mind_growth: discovery }) do
                  require 'legion/extensions/mind_growth'
                end
                new(root: request.fetch(:root)).perform(task: task)
              end
            end
            symbols = result.keys.select { |key| result[key].is_a?(Symbol) }
            channel.write(result: result, symbols: symbols, pid: ::Process.pid)
          ensure
            Thread.current[:mind_growth_successor_channel] = nil
            Thread.current[:mind_growth_comparison_parent] = nil
            socket.close
          end

          def perform(task:, **)
            return held(reason: :successor_worker_required) unless @channel
            return held(reason: :invalid_successor_workspace) unless Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve[:path] == @root

            feature_set = settings.dig(:local_adoption, :feature_set)
            source = Legion::Extensions::MindGrowth::Helpers::GrowthSourceStatus.new.capture(**(feature_set ? { feature_set: feature_set } : {}))
            result = if task.key?(:selection)
                       resume_active(selection: task.fetch(:selection), episode: task[:episode] == true)
                     else
                       propose(task: task, source: source)
                     end
            evidence = if task[:episode]
                         :episode_worker
                       else
                         task.key?(:selection) ? :resumed_worker : :worker
                       end
            result.merge(evidence => source.merge(role: task[:role]))
          end

          private

          # A published arm belongs to its original native invocation. The
          # existing repair reader authenticates it before any fresh launch;
          # a reservation without a valid reply remains spent.
          def archived_comparison(job:, parent:, enrollment:, store:)
            id = parent[:id]
            return unless id.is_a?(String) && id.match?(/\A[0-9a-f]{64}\z/) && store.is_a?(String)

            paths = %W[repair-#{id}.json repair-attempt-#{id}.json repair-receipt-#{id}.json]
            return unless paths.any? { |name| File.exist?(File.join(store, name)) || File.symlink?(File.join(store, name)) }

            Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.with_job(job: job) do
              Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.advance_comparison(
                parent: parent, enrollment: enrollment, store: store
              )
            end
          end

          def resume_active(selection:, episode:)
            require 'legion/extensions/mind_growth/helpers/growth_reactor'
            active = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.pending_selection
            if episode && selection[:reference].nil?
              return held(reason: :successor_restart_mismatch) unless cold_baseline?(active: active, selection: selection)

              return Legion::Extensions::MindGrowth::Runners::Orchestrator.run_growth_cycle
            end

            unless active[:status] == :active && active.slice(*selection.keys) == selection &&
                   Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded&.dig(:pid) == ::Process.pid
              return held(reason: :successor_restart_mismatch)
            end

            if episode
              reference = settings.dig(:local_adoption, :retained_parent, :reference)
              unless reference == selection[:reference] && settings.dig(:local_verification, :request, :selected_baseline) == reference
                return held(reason: :inherited_episode_mismatch)
              end

              return Legion::Extensions::MindGrowth::Runners::Orchestrator.run_growth_cycle
            end

            Legion::Extensions::MindGrowth::Helpers::GrowthReactor.new(root: @root).advance(selection: active)
          end

          def cold_baseline?(active:, selection:)
            return false unless active[:status] == :baseline && active.slice(*selection.keys) == selection
            return false if settings.dig(:local_adoption, :retained_parent) || settings.dig(:local_verification, :request, :selected_baseline)
            return false unless settings.dig(:local_verification, :enrollment, :package_sha256)

            loaded = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded
            loaded && loaded[:pid] == ::Process.pid && loaded[:loaded] == false && loaded[:worker_store_path] == @root &&
              loaded[:source_set_sha256] == selection[:source_set_sha256]
          end

          def propose(task:, source:)
            require 'legion/extensions/mind_growth/helpers/successor_settings'
            reference = task.dig(:enrollment, :selected_reference)
            if task[:role] == 'g0' && reference.nil?
              return held(reason: :unexpected_selected_binding) unless source[:status] == :baseline
            elsif !reference || source.dig(:adoption, :reference) != reference || source.dig(:adoption, :pid) != ::Process.pid
              return held(reason: :successor_restart_mismatch)
            end

            Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.with_job(job: task.fetch(:job)) do
              Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new(router: @channel).advance_comparison(**task.slice(:parent, :enrollment, :store))
            end
          end

          def profile
            growth = settings.slice(:enabled, :autonomous_build, :base_path, :canary, :canary_limits, :local_adoption, :local_verification, :build)
            evaluation = Legion::Settings.dig(:extensions, :eval)
            # Policy digests bind serialized key order, not just Hash equality.
            review = if evaluation.is_a?(Hash)
                       evaluation[:review]&.then { |policy| policy.slice(*policy.keys.intersection(REVIEW_FIELDS)) }
                     else
                       {}
                     end
            comparison = if evaluation.is_a?(Hash)
                           evaluation[:comparison]&.then { |policy| policy.slice(*policy.keys.intersection(COMPARISON_FIELDS)) }
                         else
                           {}
                         end
            validation = Legion::Settings.dig(:codegen, :self_generate, :validation)
            validation = if validation.is_a?(Hash)
                           validation.slice(*validation.keys.intersection(VALIDATION_FIELDS))
                         else
                           {}
                         end
            { extensions: { mind_growth: growth, eval: { review: review, comparison: comparison } },
              codegen:    { self_generate: { validation: validation } } }
          end

          def launch(task:)
            return held(reason: :successor_worker_disabled) unless successor_worker_enabled?

            timeout = settings.dig(:build, :timeout_ms)
            return held(reason: :invalid_worker_timeout) unless timeout.is_a?(Integer) && timeout.positive?

            successor_worker_launch(task: task, timeout: timeout)
          rescue IOError, SystemCallError, Legion::JSON::ParseError, Timeout::Error, KeyError, Legion::LLM::LLMError => e
            handle_exception(e, level: :warn, operation: :launch_successor_worker)
            held(reason: :successor_worker_failed)
          end

          def successor_worker_enabled?
            settings[:enabled] == true && settings[:autonomous_build] == true &&
              settings.dig(:local_adoption, :enabled) == true && !Legion::Settings.dig(:client, :shutting_down)
          end

          def successor_worker_launch(task:, timeout:)
            reaped = false
            parent = child = pid = nil
            Thread.handle_interrupt(Interrupt => :never) do
              parent, child = UNIXSocket.pair
              pid = ::Process.spawn(worker_environment, RbConfig.ruby, File.expand_path(__FILE__), 3 => child,
                                    unsetenv_others: true, close_others: true, in: File::NULL, pgroup: @channel.nil?)
              child.close
            end
            response, status = Timeout.timeout(timeout.fdiv(1000)) do
              wire = Channel.new(socket: parent)
              wire.write(root: @root, profile: profile, task: task, connected: (@channel ? @channel.connected? : Legion::LLM.started?))
              [exchange(wire: wire, task: task), ::Process.wait2(pid).last]
            end
            reaped = true
            return held(reason: status.success? ? :successor_worker_mismatch : :successor_worker_failed) unless successor_worker_response?(
              response: response, status: status, pid: pid
            )

            successor_worker_result(response: response)
          ensure
            parent&.close
            child&.close unless child&.closed?
            terminate(pid: pid) if pid && !reaped
          end

          def successor_worker_response?(response:, status:, pid:)
            status.success? && response[:pid] == pid && response[:result].is_a?(Hash) &&
              response[:symbols].is_a?(Array) && response[:symbols].all? do |key|
                key.is_a?(String) && response[:result][key.to_sym].is_a?(String)
              end
          end

          def successor_worker_result(response:)
            result = response.fetch(:result)
            response.fetch(:symbols).each { |key| result[key.to_sym] = result.fetch(key.to_sym).to_sym }
            result
          end

          def worker_environment
            ENV.slice('HOME', 'PATH', 'RUBYLIB', 'TMPDIR', 'LANG', 'LC_ALL', 'GEM_HOME', 'GEM_PATH', 'BUNDLE_GEMFILE', 'BUNDLE_PATH', 'BUNDLE_WITHOUT')
               .merge('LEGION_DNS_BOOTSTRAP' => 'false')
          end

          def terminate(pid:)
            ::Process.kill('KILL', @channel ? pid : -pid)
          rescue Errno::ESRCH => e
            handle_exception(e, level: :warn, operation: :stop_successor_worker)
          ensure
            begin
              ::Process.wait(pid)
            rescue Errno::ECHILD => e
              handle_exception(e, level: :warn, operation: :reap_successor_worker)
            end
          end

          def exchange(wire:, task:)
            message = wire.read
            return message unless message.key?(:dispatch)

            request = message.fetch(:dispatch)
            policy = if task[:episode]
                       settings.dig(:local_verification, :repair)
                     else
                       task.dig(:job, :local_verification, :repair) || settings.dig(:local_verification, :successor, :repair)
                     end
            raise IOError, 'Unenrolled Growth dispatch' unless dispatch_allowed?(request: request, policy: policy, task: task)

            # JSON preserves symbol keys, but enum values cross the pipe as strings.
            request[:intent][:capability] = :reasoning
            request[:caller][:requested_by].merge!(type: :service, credential: :internal)
            response = Legion::LLM.chat(**request) # rubocop:disable Legion/HelperMigration/DirectLlm
            reply = response_reply(response: response)
            wire.write(reply: reply)
            wire.read
          end

          def dispatch_allowed?(request:, policy:, task:)
            return false unless successor_worker_dispatch_policy?(policy: policy)
            return false unless successor_worker_dispatch_request?(request: request)
            return false unless successor_worker_dispatch_caller?(request: request, task: task)

            pins = %i[model provider instance seed temperature top_p]
            request.slice(*pins) == policy.slice(*pins).compact
          end

          def successor_worker_dispatch_policy?(policy:)
            policy.is_a?(Hash) && policy[:enabled] == true && !Legion::Settings.dig(:client, :shutting_down)
          end

          def successor_worker_dispatch_request?(request:)
            return false unless request.is_a?(Hash)
            return false unless request[:message].is_a?(String)
            return false unless request[:system].is_a?(String) && request.dig(:schema, :name).to_s == 'mind_growth_edits'
            return false unless request.dig(:intent, :capability).to_s == 'reasoning' && request[:debate] == false
            return false if request.key?(:tools) || request.key?(:tool_choice) || request.key?(:max_tokens)

            true
          end

          def successor_worker_dispatch_caller?(request:, task:)
            caller = request[:caller]
            return false unless caller.is_a?(Hash) && caller[:source] == 'lex-mind-growth' &&
                                caller[:extension] == 'lex-mind-growth' && caller.dig(:requested_by, :identity) == 'mind_growth' &&
                                caller.dig(:requested_by, :type).to_s == 'service' &&
                                caller.dig(:requested_by, :credential).to_s == 'internal'
            return true if caller[:operation] == 'local_verification_repair'
            return false unless caller[:operation] == 'local_verification_transfer_repair' && task in { role: 'g1', selection: Hash }
            return false if task[:episode]

            evidence = Legion::Extensions::MindGrowth::Helpers::RecoveryEvidenceReader.authenticate(
              root: @root, artifact: File.join(@root, 'successor-recovery.json')
            )
            evidence && evidence.dig(:rollback, :generation_id) == task.dig(:selection, :generation_id) &&
              evidence.dig(:rollback, :selected_manifest_sha256) == task.dig(:selection, :reference, :manifest_sha256)
          end

          def response_reply(response:)
            return response if response.is_a?(Hash)

            message = response.message
            raw = message.is_a?(Hash) ? (message[:content] || message['content']).to_s : message.to_s
            data = json_load(strip_fences(raw))
            { valid: true, data: data, raw: raw,
              metadata: { request_id: response.request_id, routing: response.routing, tokens: response.tokens, stop: response.stop } }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :debug, operation: :parse_successor_response)
            { valid: false, data: nil, raw: raw.to_s,
              metadata: { request_id: response.request_id, routing: response.routing, tokens: response.tokens, stop: response.stop } }
          end

          def strip_fences(value)
            value.strip.delete_prefix('```json').delete_prefix('```').delete_suffix('```').strip
          end

          def held(reason:) = { success: false, status: :held, reason: reason, approved: false, qualified: false }
        end
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__ && !Thread.current[:mind_growth_successor_channel]
  Legion::Extensions::MindGrowth::Helpers::SuccessorWorker.run(socket: UNIXSocket.for_fd(3))
end
