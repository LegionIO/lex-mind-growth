# frozen_string_literal: true

require 'timeout'
require 'digest/sha2'
require 'legion/logging'

require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/constants'
require 'legion/extensions/mind_growth/helpers/phase_allocator'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/canary'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/candidate_repair'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/helpers/operator_build_command'
require 'legion/extensions/mind_growth/helpers/selected_growth_request'
require 'legion/extensions/mind_growth/helpers/growth_source_status'
require 'legion/extensions/mind_growth/helpers/validation'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Orchestrator
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          extend self

          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :run_growth_cycle,
                       desc: 'Review growth opportunities or prepare a locally scoped candidate.',
                       remote_invocable: false, mcp_exposed: false,
                       inputs: {
                         existing_extensions: { type: :array, required: false }, base_path: { type: :string, required: false },
                         max_proposals: { type: :integer, required: false }, force: { type: :boolean, required: false },
                         source_root: { type: :string, required: false, desc: 'An actual source project for source-edit preparation.' }
                       },
                       outputs: { success: { type: :boolean }, status: { type: :string }, trace: { type: :object }, canary: { type: :object },
                                  verification: { type: :object }, adoption: { type: :object }, rollback: { type: :object } }
            definition :run_approved_build,
                       desc: 'Consume one explicitly reviewed local operator build request.',
                       remote_invocable: false, mcp_exposed: false, inputs: {},
                       outputs: { success: { type: :boolean }, status: { type: :string }, proposal_id: { type: :string },
                                  request_id: { type: :string } }
          end

          def run_growth_cycle(existing_extensions: nil, base_path: nil, max_proposals: nil, force: false, source_root: nil, **)
            trace = { started_at: Time.now.utc, steps: [] }
            return failure(trace, :invalid_source_root) unless source_root.nil? || source_root.is_a?(String)

            trace[:source_root] = File.realpath(source_root) if source_root
            trace[:source_status] = current_growth_source
            growth = settings
            local_result = run_cycle_request(trace: trace, growth: growth, existing_extensions: existing_extensions,
                                             base_path: base_path, max_proposals: max_proposals, force: force, source_root: source_root)
            return local_result if local_result

            validate_proposals!(proposals: growth[:proposals])
            max_proposals = growth[:proposals][:max_proposals] if max_proposals.nil?
            log.debug { "operation=run_growth_cycle stage=analyze max_proposals=#{max_proposals} force=#{force}" }

            # Step 1: Analyze gaps in the cognitive ecosystem
            gaps = Legion::Extensions::MindGrowth::Runners::Analyzer.recommend_priorities(existing_extensions: existing_extensions)
            trace[:steps] << { step: :analyze, result: gaps }
            return failure(trace, 'gap analysis failed') unless gaps[:success]
            return failure(trace, 'extension inventory is empty') if gaps[:total_extensions].zero?
            return failure(trace, 'no priorities identified') if gaps[:priorities].empty?

            # Step 2: Propose concepts for the top priorities
            proposals = propose_from_priorities(gaps[:priorities], max_proposals)
            trace[:steps] << { step: :propose, count: proposals.size, proposals: proposals.map { |p| p[:proposal][:id] } }
            return failure(trace, 'no proposals created') if proposals.empty?

            # Step 3: Evaluate each proposal
            classify_and_trace_evaluations(evaluate_proposals(proposals), trace)

            # Force bypasses score thresholds, never autonomous build policy.
            result = execute_build_step(trace, base_path, force)
            return result if result

            finish_cycle(trace: trace, proposed: proposals.size)
          rescue IOError, SystemCallError, Timeout::Error => e
            handle_exception(e, level: :error, operation: :run_growth_cycle)
            { success: false, error: e.message, trace: trace }
          end

          REQUIREMENT_CATEGORIES = Legion::Extensions::MindGrowth::Helpers::Constants::REQUIREMENT_CATEGORIES

          DISPATCH_MARKER = 'dispatch-marker.json'
          DISPATCH_MARKER_SCHEMA_VERSION = 1

          def growth_status(**)
            stats = Legion::Extensions::MindGrowth::Runners::Proposer.proposal_stats
            profile = Legion::Extensions::MindGrowth::Runners::Analyzer.cognitive_profile
            log.debug { "operation=growth_status proposals=#{stats.dig(:stats, :total)} coverage=#{profile[:overall_coverage]}" }

            report = { success:        true,
                       proposals:      stats[:stats],
                       coverage:       profile[:overall_coverage],
                       model_coverage: profile[:model_coverage]&.map { |m| { model: m[:model], coverage: m[:coverage] } } }
            report[:source_status] = current_growth_source
            report[:reactor] = reactor_status if reactor_observation_requested?(growth: settings)
            report[:enrollment] = configured_enrollment_status(growth: settings) if settings.dig(:local_verification, :enrollment).is_a?(Hash)
            report[:canary] = Legion::Extensions::MindGrowth::Helpers::Canary.new.run(generate: false) unless settings[:canary].nil?
            report
          end

          def run_approved_build(**)
            Legion::Extensions::MindGrowth::Helpers::OperatorBuildCommand.new.run
          end

          def build_approved_proposal(proposal_id:, implementation: nil, **)
            options = implementation.nil? ? {} : { implementation: implementation }
            Legion::Extensions::MindGrowth::Runners::Builder.build_extension(proposal_id: proposal_id, require_verifier: true, **options)
          end

          def build_autonomous_proposals(proposal_ids:, base_path: nil, force: false, **)
            configuration = autonomous_build_path(base_path)
            unless configuration[:success]
              log.debug { "operation=build_autonomous_proposals decision=skip reason=#{configuration[:error]}" }
              return configuration.merge(builds: [], held: [])
            end

            held = []
            buildable = select_buildable(proposal_ids, force, held)
            log.debug do
              "operation=build_autonomous_proposals candidates=#{buildable.size + held.size} selected=#{buildable.size} held=#{held.size} " \
                "reasons=#{held.map { |entry| entry[:reason] }.tally}"
            end
            builds = build_proposals(buildable, configuration[:path])
            success = builds.all? { |build| build[:success] == true }
            { success: success, builds: builds, held: held, base_path: configuration[:path], error: success ? nil : :build_failed }
          end

          def post_build_pipeline(proposal_id:, expected_phase: nil, **)
            claimed = Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.claim!(proposal_id: proposal_id)
            unless claimed
              log.debug { "operation=post_build_pipeline proposal_id=#{proposal_id} decision=skip reason=activation_in_progress" }
              return { success: false, skipped: true, activated: false, reason: :activation_in_progress }
            end

            proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
            unless proposal&.status == :passing
              log.debug { "operation=post_build_pipeline proposal_id=#{proposal_id} decision=skip reason=#{proposal&.status || :not_found}" }
              reason = proposal ? "not in :passing state (is #{proposal.status})" : 'proposal not found'
              return { success: false, skipped: true, reason: reason }
            end

            target = activation_target(proposal: proposal, expected_phase: expected_phase)
            wire = if target[:success]
                     Legion::Extensions::MindGrowth::Runners::Wirer.wire_extension(
                       extension_name: proposal.name, phase: target[:phase], ext_module: target[:ext],
                       runner_module: target[:runner], fn: target[:fn]
                     )
                   else
                     target
                   end
            result = { proposal_id: proposal_id, wire: wire, success: false, activated: false, scope: :process }
            unless wire[:success]
              log.debug { "operation=post_build_pipeline proposal_id=#{proposal_id} decision=skip reason=#{wire[:reason]}" }
              return result.merge(reason: wire[:reason], integration_test: { success: false, skipped: true, reason: wire[:reason] })
            end
            unless wire[:revision] == target[:revision]
              log.warn "operation=post_build_pipeline proposal_id=#{proposal_id} decision=reject reason=stale_registration"
              return result.merge(reason: :stale_registration)
            end

            test = Legion::Extensions::MindGrowth::Runners::IntegrationTester.test_extension_in_tick(
              phase: target[:phase], ext_module: target[:ext], runner_module: target[:runner], fn: target[:fn], revision: wire[:revision]
            )
            outcome = record_activation(proposal: proposal, target: target, result: result.merge(integration_test: test))
            if outcome[:activated]
              log.info "operation=post_build_pipeline proposal_id=#{proposal_id} phase=#{target[:phase]} revision=#{target[:revision]} " \
                       "status=activated scope=process duration_ms=#{test.dig(:performance, :duration_ms)}"
            else
              log.warn "operation=post_build_pipeline proposal_id=#{proposal_id} phase=#{target[:phase]} status=#{proposal.status} " \
                       "decision=reject reason=#{outcome[:reason]}"
            end
            outcome
          rescue IOError, SystemCallError, Timeout::Error => e
            handle_exception(e, level: :error, operation: :post_build_pipeline, proposal_id: proposal_id)
            { success: false, activated: false, reason: :activation_failed, error: e.message }
          ensure
            Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.release!(proposal_id: proposal_id) if claimed
          end

          private

          def run_cycle_request(trace:, growth:, existing_extensions:, base_path:, max_proposals:, force:, source_root:)
            return failure(trace, :autonomous_build_disabled) unless growth[:enabled] == true && growth[:autonomous_build] == true
            if unprepared_enrollment?(growth: growth)
              return run_configured_enrollment(trace: trace, growth: growth, existing_extensions: existing_extensions,
                                               base_path: base_path, max_proposals: max_proposals, force: force, source_root: source_root)
            end
            return run_local_rollback(trace: trace) if local_rollback_requested?
            return run_growth_reactor(trace: trace, growth: growth) if growth.dig(:local_verification, :enrollment, :job).is_a?(Hash)

            run_local_growth_request(trace: trace, growth: growth)
          end

          def run_configured_enrollment(trace:, growth:, **arguments)
            enrolled = configured_enrollment(growth: growth)
            Legion::Settings.with_overlay(extensions: { mind_growth: nil }) do
              Legion::Settings.with_overlay(extensions: { mind_growth: enrolled }) do
                run_growth_cycle(**arguments)
              end
            end
          rescue ArgumentError, KeyError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :admit_growth_enrollment)
            { success: false, status: :held, reason: :invalid_successor_enrollment, trace: trace }
          end

          def unprepared_enrollment?(growth:)
            return false if baseline_verification?

            growth.dig(:local_verification, :enrollment).is_a?(Hash) && !growth.dig(:local_verification, :enrollment, :job).is_a?(Hash)
          end

          def reactor_observation_requested?(growth:)
            growth.dig(:local_verification, :enrollment).is_a?(Hash) || growth.dig(:contract_preparation, :route) ||
              (growth[:base_path].is_a?(String) && File.file?(File.join(growth[:base_path], 'growth-scheduler.json')))
          end

          def configured_enrollment_status(growth:)
            return { status: :configured } unless unprepared_enrollment?(growth: growth)

            configured_enrollment(growth: growth)
            { status: :valid }
          rescue ArgumentError, KeyError, IOError, SystemCallError, LoadError => e
            handle_exception(e, level: :warn, operation: :inspect_growth_enrollment)
            { status: :held, reason: :invalid_successor_enrollment }
          end

          def configured_enrollment(growth:)
            defaults = Legion::Extensions::MindGrowth.default_settings
            configured = json_load(json_dump(growth))
            repair = configured.fetch(:local_verification).fetch(:repair)
            # Native defaults are already merged by operation time. Remove only
            # unchanged optional defaults; explicit target overrides still fail
            # the original enrollment validation.
            %i[scope provider instance model].each do |key|
              repair.delete(key) if repair[key] == defaults[:local_verification][:repair][key]
            end
            Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.new.build(configured: configured, defaults: defaults)
          end

          def current_growth_source
            source = Legion::Extensions::MindGrowth::Helpers::GrowthSourceStatus.new.capture(feature_set: settings.dig(:local_adoption, :feature_set))
            adoption = source[:adoption] || {}
            log.info "operation=growth_source_binding pid=#{source[:pid]} status=#{source[:status]} " \
                     "generation_id=#{adoption[:generation_id]} source_set_sha256=#{adoption[:source_set_sha256]}"
            source
          end

          def reactor_status
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return { available: false, reason: workspace[:error] } unless workspace[:success]

            require_reactor_helpers
            require 'legion/extensions/mind_growth/lineage/cost_behavior_observer'
            root = workspace.fetch(:path)
            observer = Legion::Extensions::MindGrowth::Lineage::CostBehaviorObserver.new
            path = File.join(root, Legion::Extensions::MindGrowth::Helpers::GrowthScheduler::STATE_FILE)
            return { available: true, controller: trial_observation(root: root, observer: observer), trials: [] } unless File.exist?(path)
            raise IOError, 'unsafe growth scheduler state' unless File.file?(path) && File.realpath(path) == path

            state = json_load(File.binread(path))
            trials = bound_trial_observations(root: root, state: state, observer: observer)
            summary = state.slice(:inputs, :candidates, :waiting).merge(reserved: state.dig(:reserved, :id))
            summary[:dispositions] = state.fetch(:history, []).to_h do |row|
              [row.fetch(:weakness_id), row.fetch(:disposition).slice(:status, :reason)]
            end
            { available: true, controller: trial_observation(root: root, observer: observer), scheduler: summary, trials: trials }
          rescue IOError, SystemCallError, KeyError, ArgumentError, TypeError, Legion::JSON::ParseError, LoadError => e
            handle_exception(e, level: :warn, operation: :read_growth_reactor_status)
            { available: false, reason: :reactor_status_unavailable }
          end

          def bound_trial_observations(root:, state:, observer:)
            reference = Legion::Extensions::MindGrowth::Helpers::GrowthScheduler.origin_reference(state: state)
            reserved = state.dig(:reserved, :id)
            ids = state.fetch(:history, []).map { |row| row.fetch(:weakness_id) }
            (ids << reserved).compact.uniq.filter_map do |id|
              next unless id.is_a?(String) && id.match?(/\A[0-9a-f]{16}\z/) && reference

              trial = File.join(File.dirname(root), "validated-#{id}")
              marker = read_dispatch_marker(root: trial)
              next unless marker && marker[:workspace] == trial && marker[:parent] == reference &&
                          marker[:weakness_id] == id && marker.dig(:contract, :weakness_id) == id
              next unless marker[:reservation_id] == Legion::Extensions::MindGrowth::Helpers::GrowthScheduler.reservation_id(
                reference: reference, weakness_id: id
              )

              trial_observation(root: trial, observer: observer).merge(weakness_id: id, reserved: id == reserved)
            end
          end

          def trial_observation(root:, observer:)
            retention = Legion::Extensions::MindGrowth::Helpers::RetentionDecision
            decision = retention.read(root: root)
            gain = retention.gain_reported?(root: root)
            observer.trial_usage(root: root).merge(retention: decision&.slice(:decision, :reason), gain: gain.slice(:reported, :reason))
          end

          # A pinned preparation route is an operator opt-in. A fresh controller
          # owns no selected implementation and has no rejection to invent.
          def run_contract_intake(trace:, growth:)
            return failure(trace, :shutting_down) if Legion::Settings.dig(:client, :shutting_down)
            return failure(trace, :local_adoption_disabled) unless growth.dig(:local_adoption, :enabled) == true
            return failure(trace, :verification_disabled) unless growth.dig(:local_verification, :enabled) == true
            return failure(trace, :repair_disabled) unless growth.dig(:local_verification, :repair, :enabled) == true

            require_reactor_helpers
            route = growth.dig(:contract_preparation, :route)
            unless Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.pinned_route?(route: route, policy: 'enrollment_pinned_v1')
              return failure(trace, :invalid_preparation_route)
            end

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.preparation_root
            return failure(trace, workspace[:error]) unless workspace[:success]

            root = workspace.fetch(:path)
            id = Digest::SHA256.hexdigest(json_dump(['contract_preparation', root]))
            origin = { reason: :contract_preparation, reference: { kind: 'contract_preparation', id: id } }
            reconcile_growth_work(trace: trace, job: nil, root: root, held: origin)
          end

          # The reactor owns only orchestration. It delegates cold restart,
          # successor B production, comparison, and outcome persistence to
          # their real helpers. A baseline selection keeps the existing A path
          # unchanged, but a rollback is terminal and must not re-run A.
          def run_growth_reactor(trace:, growth:)
            enrollment_job = growth.dig(:local_verification, :enrollment, :job)
            successor = growth.dig(:local_verification, :successor)
            return failure(trace, :successor_trial_unconfigured) unless enrollment_job.is_a?(Hash) && successor.is_a?(Hash)

            require_reactor_helpers
            unless growth.dig(:local_adoption, :enabled)
              return failure(trace, :local_adoption_disabled) if enrollment_job.dig(:local_verification, :repair, :enabled)

              return run_reactor_baseline(trace: trace, job: enrollment_job)
            end

            selection = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.pending_selection
            return terminal_reactor_rejection(trace: trace) unless selection.is_a?(Hash)

            resume_selected_growth(trace: trace, selection: selection, growth: growth, enrollment_job: enrollment_job)
          rescue IOError, SystemCallError, SecurityError => e
            handle_exception(e, level: :error, operation: :run_growth_reactor)
            failure(trace, :successor_reactor_error).merge(error: e.message)
          end

          def resume_selected_growth(trace:, selection:, growth:, enrollment_job:)
            status = selection[:status]&.to_sym
            return terminal_reactor_rejection(trace: trace) if status == :baseline && selection[:rolled_back_from].is_a?(String)
            return terminal_reactor_rejection(trace: trace) unless %i[baseline active restart_required].include?(status)
            return run_reactor_baseline(trace: trace, job: enrollment_job) if status == :baseline

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return failure(trace, :successor_workspace_unavailable) unless workspace[:success]

            root = workspace.fetch(:path)
            disposition = completed_root_disposition(root: root, selection: selection)
            return reconcile_growth_work(trace: trace, job: enrollment_job, root: root, held: disposition) if disposition&.key?(:reference)

            return run_reactor_resume(trace: trace, growth: growth, selection: selection, root: workspace[:path]) if status == :restart_required

            run_reactor_active(trace: trace, growth: growth, selection: selection, root: workspace[:path])
          end

          def completed_root_disposition(root:, selection:)
            reactor = Legion::Extensions::MindGrowth::Helpers::GrowthReactor.new(root: root)
            disposition = reactor.recorded_disposition(selection: selection)
            return disposition if disposition
            return unless File.file?(File.join(root, 'successor-recovery.json'))

            Legion::Extensions::MindGrowth::Helpers::RetentionDecision.confirmation_disposition(root: root)
          end

          def require_reactor_helpers
            require 'legion/extensions/mind_growth/helpers/growth_reactor'
            require 'legion/extensions/mind_growth/helpers/growth_scheduler'
            require 'legion/extensions/mind_growth/helpers/successor_settings'
            require 'legion/extensions/mind_growth/helpers/successor_worker'
            require 'legion/extensions/mind_growth/helpers/successor_comparison'
            require 'legion/extensions/mind_growth/helpers/successor_outcome'
            require 'legion/extensions/mind_growth/runners/monitor'
            require 'legion/extensions/mind_growth/helpers/validated_contract_trial'
            require 'legion/extensions/mind_growth/helpers/contract_preparation'
            require 'legion/extensions/mind_growth/helpers/diagnostic_observations'
          end

          def run_reactor_baseline(trace:, job:)
            if Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded.nil?
              receipt = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.load_selected
              return terminal_reactor_rejection(trace: trace) unless receipt.is_a?(Hash) && receipt[:success] == true
            end

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return failure(trace, :successor_workspace_unavailable) unless workspace[:success]

            continuation = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.continuation(
              job: job, root: workspace[:path]
            )
            return reconcile_growth_work(trace: trace, job: job, root: workspace[:path], held: continuation) if continuation[:status] == :held

            active_job = continuation.fetch(:job)
            Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.with_job(job: active_job) do
              run_baseline_verification(trace: trace)
            end
          end

          # Decisions stay scoped to the dispatch that earned them. A refused
          # child frees the slot without becoming a rejection or a fresh attempt.
          def reconcile_growth_work(trace:, job:, root:, held:)
            readers = {
              review_outcomes: Legion::Extensions::MindGrowth::Runners::Monitor.review_outcomes,
              review_workflow: Legion::Extensions::MindGrowth::Runners::Monitor.review_workflow,
              review_changes:  Legion::Extensions::MindGrowth::Runners::Monitor.review_changes
            }
            contracts, dispositions, scheduler = schedule_prepared_growth(trace: trace, job: job, root: root, held: held, readers: readers)
            trace[:steps] << scheduler.merge(step: :growth_scheduler)
            if scheduler[:status] == :no_eligible_weakness
              trace[:completed_at] = Time.now.utc
              log.debug "operation=run_growth_reactor status=waiting reason=#{scheduler[:reason]} deferred=#{dispositions.size}"
              return { success: true, status: :recorded, scheduler: scheduler, trace: trace }
            end
            return terminal_reactor_rejection(trace: trace, reason: scheduler[:reason]).merge(scheduler: scheduler) unless scheduler[:success] == true

            handoff = run_validated_contract(trace: trace, root: root, state: scheduler[:state], contracts: contracts)
            return handoff if handoff

            log.info "operation=run_growth_reactor status=#{scheduler[:status]} " \
                     "weakness=#{scheduler.dig(:state, :reserved, :id)} " \
                     "reservation_id=#{dispatch_reservation_id(state: scheduler[:state])} origin=#{held[:reason]}"
            { success: true, status: scheduler[:status], scheduler: scheduler, trace: trace }
          end

          def schedule_prepared_growth(trace:, job:, root:, held:, readers:)
            preparation = Legion::Extensions::MindGrowth::Helpers::ContractPreparation.new(root: root, source_root: trace[:source_root])
            contracts = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.registered_contracts + preparation.registered_contracts
            events, running = trial_dispositions(contracts: contracts, root: root, reference: held[:reference])
            queue = Legion::Extensions::MindGrowth::Helpers::GrowthScheduler.new(
              job: job, root: root, held: held, readers: readers, dispositions: events,
              registered_ids: contracts.map { |contract| contract.fetch(:weakness_id) }
            )
            state = queue.preparation_state
            dispositions = state.fetch(:dispositions)
            operation_targets = preparation.operation_targets(contracts: contracts)
            triggers = capture_diagnostic_observations(root: root, readers: readers, operation_targets: operation_targets, trace: trace)
            return [contracts, dispositions, queue.reconcile] if running.include?(state[:reserved_id]) && !dispositions.key?(state[:reserved_id])

            # A saved closure still excludes the spent weakness, but only the
            # current trial's authenticated disposition can supply source bytes.
            unavailable = unavailable_parent_features(contracts: contracts, events: events, dispositions: dispositions)
            if unavailable.any?
              preparation = Legion::Extensions::MindGrowth::Helpers::ContractPreparation.new(root: root, unavailable_feature_sets: unavailable,
                                                                                             source_root: trace[:source_root])
            end
            retained_parents = (events.values + [held]).filter_map { |event| event[:retained_parent] }.uniq
            diagnostics = if triggers
                            preparation.diagnose(readers: readers, contracts: contracts, retained_parents: retained_parents, triggers: triggers)
                          else
                            { measured: false, reason: :unavailable, checks: [] }
                          end
            readers = readers.merge(review_diagnostics: diagnostics) if diagnostics
            candidates = Legion::Extensions::MindGrowth::Helpers::GrowthScheduler.observations(
              job: job, root: root, held: held, readers: readers, operation_targets: operation_targets
            )
            contracts = prepare_growth_candidates(
              preparation: preparation, candidates: candidates, contracts: contracts,
              dispositions: dispositions, retained_parents: retained_parents, trace: trace
            )
            scheduler = Legion::Extensions::MindGrowth::Helpers::GrowthScheduler.reconcile(
              job: job, root: root, held: held, readers: readers, dispositions: dispositions,
              registered_ids: contracts.map { |contract| contract.fetch(:weakness_id) }, operation_targets: operation_targets
            )
            [contracts, dispositions, scheduler]
          end

          def capture_diagnostic_observations(root:, readers:, operation_targets:, trace:)
            catalog = Legion::Extensions::MindGrowth::Contract::TemplateCatalog.entries
            Legion::Extensions::MindGrowth::Helpers::DiagnosticObservations.new(root: root).capture(
              readers: readers, catalog: catalog, operation_targets: operation_targets
            )
          rescue IOError, SystemCallError, ArgumentError, KeyError, TypeError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :capture_growth_diagnostics)
            trace[:steps] << { step: :diagnostic_observations, status: :unavailable }
            nil
          end

          def unavailable_parent_features(contracts:, events:, dispositions:)
            unavailable = contracts.filter_map do |contract|
              contract[:feature_set] if events.dig(contract[:weakness_id], :reason).to_s == 'restored_parent_unavailable'
            end
            dispositions.each do |id, row|
              parent = row[:retained_parent]
              unavailable << parent.fetch(:feature_set) if parent && parent != events.dig(id, :retained_parent)
            end
            unavailable
          end

          def prepare_growth_candidates(preparation:, candidates:, contracts:, dispositions:, retained_parents:, trace:)
            route = settings.dig(:contract_preparation, :route)
            route = settings.dig(:local_verification, :enrollment, :route) if route.nil?
            readiness = growth_readiness(preparation: preparation, contracts: contracts, candidates: candidates,
                                         blocked_ids: dispositions.keys, retained_parents: retained_parents)
            dispositions.merge!(readiness)
            prepared = preparation.reconcile(candidates: candidates, contracts: contracts, route: route,
                                             limits: settings[:canary_limits], blocked_ids: dispositions.keys, retained_parents: retained_parents)
            trace[:steps] << prepared.except(:contracts).merge(step: :contract_preparation)
            registered = contracts.to_h { |contract| [contract.fetch(:weakness_id), true] }
            # Keep a failed preflight visible when there is no dispatch marker.
            # A new observation or corrected template can clear it next tick.
            Array(prepared[:records]).each do |row|
              next unless row[:status].to_s == 'awaiting_preparation'

              disposition = { status: :awaiting_preparation, reason: row.fetch(:reason) }
              disposition[:reference] = { kind: 'preparation', id: row[:record_sha256] } if row[:record_sha256]
              dispositions[row.fetch(:weakness_id)] = disposition
            end
            newly_ready = prepared.fetch(:contracts, []).reject { |contract| registered.key?(contract[:weakness_id]) }
            contracts += newly_ready
            readiness.merge!(growth_readiness(preparation: preparation, contracts: newly_ready, candidates: candidates,
                                              blocked_ids: dispositions.keys, retained_parents: retained_parents))
            dispositions.merge!(readiness)
            trace[:steps] << { step: :registered_contract_readiness, deferred: readiness } unless readiness.empty?
            contracts
          end

          def growth_readiness(preparation:, contracts:, candidates:, blocked_ids:, retained_parents:)
            readiness = preparation.assess_registered(contracts: contracts, candidates: candidates, configured: settings,
                                                      blocked_ids: blocked_ids, retained_parents: retained_parents)
            contracts.each do |contract|
              id = contract[:weakness_id]
              next if blocked_ids.include?(id) || readiness.key?(id)
              next unless candidates.any? { |candidate| candidate[:id] == id }

              authorized = settings.dig(:contract_preparation, :route) || settings.dig(:local_verification, :enrollment, :route)
              if contract[:route] != authorized
                readiness[id] = { status: :awaiting_preparation, reason: :preparation_route_mismatch }
                next
              end
              next if Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.review_policy(
                route: contract[:route], limit: contract.dig(:limits, :output_tokens)
              )

              readiness[id] = { status: :awaiting_preparation, reason: :unpinned_independent_review }
            end
            readiness
          end

          def trial_dispositions(contracts:, root:, reference:)
            running = []
            dispositions = contracts.each_with_object({}) do |contract, result|
              id = contract.fetch(:weakness_id)
              path = File.join(File.dirname(root), "validated-#{id}")
              marker = read_dispatch_marker(root: path)
              next unless marker && marker[:workspace] == path && marker[:parent] == reference &&
                          marker[:contract] == contract.slice(:trial_id, :weakness_id, :feature_set) &&
                          marker[:reservation_id] == Legion::Extensions::MindGrowth::Helpers::GrowthScheduler.reservation_id(
                            reference: reference, weakness_id: id
                          )

              disposition = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.recorded_disposition(root: path)
              disposition ||= Legion::Extensions::MindGrowth::Helpers::GrowthReactor.new(root: path).recorded_disposition
              disposition ||= confirmation_disposition(contract: contract, root: path)
              if disposition
                result[id] = disposition
              else
                running << id
              end
            end
            [dispositions, running]
          end

          def confirmation_disposition(contract:, root:)
            return unless File.file?(File.join(root, 'successor-recovery.json'))

            policy = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.for_contract(contract: contract, configured: settings, root: root)
            job = policy.fetch(:local_verification).fetch(:enrollment).fetch(:job)
            Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.with_job(job: job) do
              Legion::Extensions::MindGrowth::Helpers::RetentionDecision.confirmation_disposition(root: root)
            end
          end

          # Registry-driven execution, bound to the scheduler's reservation.
          # The dispatch may run only the reserved weakness, and only while
          # its contract carries an independent validation receipt and a
          # parent that still matches the pinned base revision. The exact
          # reservation id, parent hold reference, contract and workspace are
          # written to the create-once dispatch marker before any generator
          # work. A reserved weakness without an executable contract is
          # awaiting preparation: the reason is recorded and no substitute
          # weakness is dispatched in its place.
          def run_validated_contract(trace:, root:, state:, contracts:)
            lookup = reserved_contract(state: state, contracts: contracts)
            return awaiting_preparation(trace: trace, state: state, reason: lookup[:reason]) unless lookup[:contract]

            selection = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.eligible_contract(
              contracts: [lookup[:contract]], root: root
            )
            trace[:steps] << { step: :validated_contract_selection, success: selection[:success],
                               reservation_id: dispatch_reservation_id(state: state),
                               reason: selection[:success] ? nil : selection[:reason],
                               rejected: selection[:rejected] || [] }
            unless selection[:success]
              return awaiting_preparation(trace: trace, state: state,
                                          reason: selection.dig(:rejected, 0, :reason) || :reserved_contract_not_eligible,
                                          diagnostics: selection.dig(:rejected, 0, :diagnostics))
            end

            contract = selection.fetch(:contract)
            trial = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.bind_trial(
              contract: contract, run_root: root
            )
            trace[:steps] << { step: :validated_trial_binding, success: trial[:success],
                               path: trial[:path], existing: trial[:existing] }
            return failure(trace, :validated_trial_binding_failed) unless trial[:success]

            policy = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.for_contract(
              contract: contract, configured: settings, root: trial.fetch(:path)
            )
            validated_job = policy.fetch(:local_verification).fetch(:enrollment).fetch(:job)

            marker = write_dispatch_marker(root: trial.fetch(:path), state: state, contract: contract)
            trace[:steps] << marker.merge(step: :dispatch_marker)
            return failure(trace, :dispatch_marker_conflict).merge(marker: marker[:marker]) if marker[:status] == :held

            log.info "operation=run_validated_contract status=bound trial=#{contract[:trial_id]} " \
                     "weakness=#{contract[:weakness_id]} reservation_id=#{marker[:marker][:reservation_id]} " \
                     "root=#{trial[:path]}"
            run_validated_trial(trace: trace, job: validated_job, contract: contract, root: trial.fetch(:path))
          rescue ArgumentError, KeyError => e
            handle_exception(e, level: :warn, operation: :enroll_validated_contract)
            awaiting_preparation(trace: trace, state: state, reason: :invalid_successor_contract, diagnostics: e.message)
          end

          # Look up the registered contract matching the scheduler's
          # reservation. Returns { contract: <match> } on success, or
          # { contract: nil, reason: <symbol> } when no match exists.
          def reserved_contract(state:, contracts:)
            reserved = state.is_a?(Hash) ? state[:reserved] : nil
            reserved = nil unless reserved.is_a?(Hash) && reserved[:id].is_a?(String)
            return { contract: nil, reason: :no_registered_contracts } if contracts.empty?

            contract = reserved && contracts.find { |c| c[:weakness_id] == reserved[:id] }
            return { contract: nil, reason: reserved ? :no_contract_for_reserved_weakness : :reservation_unavailable } unless contract

            { contract: contract }
          end

          # The preflight controls are not the measured parent. Use Eval's
          # canonical child for both the measured baseline and its replay.
          def run_validated_trial(trace:, job:, contract:, root:)
            continuation = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.resumed_or_held(
              job: job, root: root,
              recovery_attempts: contract.dig(:limits, :max_recovery_attempts)
            )
            if continuation[:status] == :held
              log.info "operation=run_validated_contract status=held reason=#{continuation[:reason]} root=#{root}"
              return { success: true, status: :recorded, trial: { root: root, reason: continuation[:reason] }, trace: trace }
            end

            active_job = continuation.fetch(:job)
            enriched = contract.merge(trial_root: root)
            Legion::Settings.with_overlay(extensions: { mind_growth: { base_path:     root,
                                                                       canary_limits: { max_revisions: contract.dig(:limits, :max_revisions) || 1,
                                                                                        output_tokens: contract.dig(:limits, :output_tokens) || 65_536 } } }) do
              Legion::Extensions::MindGrowth::Helpers::SuccessorSettings.with_job(job: active_job) do
                request = settings[:local_verification][:request]
                if active_job.dig(:local_verification, :enrollment)
                  selection = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.pending_selection
                  if cold_episode_required?(job: active_job, selection: selection)
                    return run_cold_episode(trace: trace, root: root, request: request, selection: selection)
                  end

                  case selection[:status]&.to_sym
                  when :restart_required
                    return run_reactor_resume(trace: trace, growth: settings, selection: selection, root: root)
                  when :active
                    return run_reactor_active(trace: trace, growth: settings, selection: selection, root: root)
                  when :held
                    return terminal_reactor_rejection(trace: trace, reason: selection[:reason])
                  when :baseline
                    return terminal_reactor_rejection(trace: trace) if selection[:rolled_back_from]
                  else
                    return terminal_reactor_rejection(trace: trace, reason: :invalid_successor_selection)
                  end
                end

                dispatched = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.repair_dispatch_path(root: root, request: request)
                return resume_dispatched_repair(trace: trace, root: root, request: request) if File.exist?(dispatched)

                baseline = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.run_baseline(
                  contract: enriched, request: request
                )
                trace[:steps] << baseline.merge(step: :validated_baseline)
                log.info "operation=run_validated_contract step=baseline status=#{baseline[:status]} " \
                         "assessment=#{baseline[:assessment_status]} replayed=#{baseline[:replayed]} root=#{root}"

                return run_native_correction(trace: trace, baseline: baseline) if repairable_baseline_replay?(baseline: baseline)

                verification_response(trace: trace, verification: baseline)
              end
            end
          end

          def cold_episode_required?(job:, selection:)
            reference = job.dig(:local_adoption, :retained_parent, :reference)
            # An active host can schedule an unrelated, unselected trial. It
            # must not reuse the host's already-loaded implementation as G0.
            return true if !reference && selection[:status] == :restart_required && selection[:reference].nil?

            return false unless reference

            reference == selection[:reference] && %w[active restart_required].include?(selection[:status].to_s)
          end

          def run_cold_episode(trace:, root:, request:, selection:)
            trial = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial
            evaluation_id = trial.baseline_record_id(root: root, request: request)
            if File.exist?(trial.repair_dispatch_path(root: root, request: request)) ||
               (evaluation_id && File.exist?(File.join(root, "repair-#{evaluation_id}.json")))
              return resume_dispatched_repair(trace: trace, root: root, request: request)
            end

            episode = Legion::Extensions::MindGrowth::Helpers::SuccessorWorker.new(root: root).start_episode(selection: selection)
            trace[:steps] << episode.except(:trace).merge(step: selection[:reference] ? :inherited_episode : :cold_baseline)
            episode.merge(episode_trace: episode[:trace], trace: trace)
          end

          def resume_dispatched_repair(trace:, root:, request:)
            trial = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial
            evaluation_id = trial.baseline_record_id(root: root, request: request)
            pending = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.dispatched_repair(
              root: root, request: request, evaluation_id: evaluation_id
            )
            unless pending
              log.warn "operation=resume_dispatched_repair status=held reason=missing_dispatched_repair root=#{root}"
              return { success: false, status: :held, reason: :missing_dispatched_repair, trace: trace }
            end

            write_repair_dispatch_marker unless File.exist?(trial.repair_dispatch_path(root: root, request: request))
            verify_native_correction(trace: trace, parent: pending[:parent], correction: pending.merge(replayed: true))
          end

          def run_reactor_resume(trace:, growth:, selection:, root:)
            resumed = Legion::Extensions::MindGrowth::Helpers::SuccessorWorker.new(root: root).resume(
              selection: selection
            )
            consume_successor_result(trace: trace, growth: growth, result: resumed, root: root, selection: selection)
          end

          def run_reactor_active(trace:, growth:, selection:, root:)
            reactor = Legion::Extensions::MindGrowth::Helpers::GrowthReactor.new(root: root)
            return run_reactor_resume(trace: trace, growth: growth, selection: selection, root: root) if reactor.cold_worker_required?(selection: selection)

            result = reactor.advance(selection: selection)
            consume_successor_result(trace: trace, growth: growth, result: result, root: root, selection: selection)
          end

          def consume_successor_result(trace:, growth:, result:, root:, selection:)
            result = compare_successor_result(trace: trace, growth: growth, result: result, root: root, selection: selection) if successor_result_ready?(result)
            action = Legion::Extensions::MindGrowth::Helpers::GrowthReactor.new(root: root).consume(result: result, selection: selection)
            trace[:steps] << action.merge(step: :successor_next_action)
            result.merge(next_action: action, trace: trace)
          end

          def successor_result_ready?(result)
            result.is_a?(Hash) && result[:success] == true && result[:parent].is_a?(Hash) &&
              result[:job].is_a?(Hash) && result[:proposals].is_a?(Hash) &&
              result[:proposals].key?(:g0) && result[:proposals].key?(:g1)
          end

          def compare_successor_result(trace:, growth:, result:, root:, selection:)
            comparison = Legion::Extensions::MindGrowth::Helpers::GrowthReactor.new(root: root).compare(
              job: result[:job], parent: result[:parent], proposals: result[:proposals],
              policy: growth.dig(:local_verification, :successor), selection: selection
            )
            trace[:steps] << comparison.merge(step: :successor_comparison)
            comparison.merge(trace: trace)
          end

          def terminal_reactor_rejection(trace:, reason: :baseline_generation_required)
            trace[:completed_at] = Time.now.utc
            trace[:failure_reason] = reason
            { success: false, status: :terminal_rejection, error: reason, trace: trace }
          end

          def finish_cycle(trace:, proposed:)
            trace[:completed_at] = Time.now.utc
            trace[:duration_ms] = ((trace[:completed_at] - trace[:started_at]) * 1000).round
            builds = trace[:steps].last
            log.info "operation=run_growth_cycle status=completed proposed=#{proposed} attempted=#{builds[:attempted]} " \
                     "built=#{builds[:succeeded]} failed=#{builds[:failed]} held=#{builds[:held]} duration_ms=#{trace[:duration_ms]}"
            { success: true, trace: trace }
          end

          def run_local_growth_request(trace:, growth: nil)
            growth ||= settings
            return approved_build_response(trace: trace) if approved_build_requested?
            return run_baseline_verification(trace: trace) if baseline_verification?
            return failure(trace, :verification_scope_required) if local_verification_requested? && growth[:canary].nil?

            return run_canary(trace: trace) unless growth[:canary].nil?
            return run_contract_intake(trace: trace, growth: growth) if growth.dig(:contract_preparation, :route)

            nil
          end

          def approved_build_requested?
            policy = settings[:approved_build]
            raise ArgumentError, 'approved_build must be a Hash' unless policy.is_a?(Hash)
            raise ArgumentError, 'approved_build.enabled must be boolean' unless [true, false].include?(policy[:enabled])

            policy[:enabled] == true && !policy[:request].nil?
          end

          def approved_build_response(trace:)
            result = run_approved_build
            trace[:steps] << result.merge(step: :approved_build)
            trace[:completed_at] = Time.now.utc
            trace[:duration_ms] = ((trace[:completed_at] - trace[:started_at]) * 1000).round
            result.merge(trace: trace)
          end

          def run_canary(trace:)
            canary = Legion::Extensions::MindGrowth::Helpers::Canary.new
            result = (local_verification_requested? ? canary.run(generate: false) : canary.run).except(:technical_question)
            trace[:steps] << result.merge(step: :canary)
            trace[:completed_at] = Time.now.utc
            trace[:duration_ms] = ((trace[:completed_at] - trace[:started_at]) * 1000).round
            verification = verify_local_candidate(canary: result)
            return verification_response(trace: trace, verification: verification, canary: result) if verification
            if %i[already_attempted no_matching_evidence shutting_down assessment_busy].include?(result[:reason])
              return { success: false, status: 'task.skipped', error: result[:reason], canary: result, trace: trace }
            end
            return failure(trace, result[:reason]).merge(canary: result) unless result[:success]
            return { success: true, status: 'task.skipped', canary: result, trace: trace } unless result[:generated] || result[:assessment_recorded]

            { success: true, canary: result, trace: trace }
          end

          def verification_response(trace:, verification:, canary: nil, step: :local_verification)
            trace[:steps] << verification.merge(step: step)
            adoption = select_verified_candidate(verification: verification)
            trace[:steps] << adoption.merge(step: :local_adoption) if adoption
            trace[:completed_at] = Time.now.utc
            trace[:duration_ms] = ((trace[:completed_at] - trace[:started_at]) * 1000).round
            response = { success: verification[:success] == true && (!adoption || adoption[:success] == true),
                         verification: verification, trace: trace }
            response[:canary] = canary if canary
            response[:adoption] = adoption if adoption
            response[:handoff] = selected_source_handoff(adoption: adoption) if adoption && %w[selected already_selected].include?(adoption[:status].to_s)
            response
          end

          def selected_source_handoff(adoption:)
            loaded = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded
            active = loaded.is_a?(Hash) && loaded[:loaded] == true && loaded[:pid] == ::Process.pid &&
                     loaded[:generation_id] == adoption[:generation_id]
            status = active ? :active : :restart_required
            log.info "operation=growth_source_handoff status=#{status} generation_id=#{adoption[:generation_id]} " \
                     "selection_id=#{adoption[:selection_id]} verification_id=#{adoption[:verification_id]}"
            adoption.slice(:worker_id, :generation_id, :selection_id, :selected_manifest_sha256, :verification_id).merge(status: status)
          end

          def baseline_verification?
            policy = settings[:local_verification]
            raise ArgumentError, 'local_verification must be a Hash' unless policy.is_a?(Hash)

            policy[:enabled] == true && policy[:request].is_a?(Hash) && policy[:request][:mode] == 'baseline'
          end

          def run_baseline_verification(trace:)
            return failure(trace, :shutting_down) if Legion::Settings.dig(:client, :shutting_down)

            resolved = Legion::Extensions::MindGrowth::Helpers::SelectedGrowthRequest.new.resolve(request: settings[:local_verification][:request])
            return failure(trace, resolved[:reason]) unless resolved[:success]
            return execute_baseline_verification(trace: trace) unless resolved[:selected_baseline]

            trace[:steps] << resolved[:selected_baseline].merge(step: :selected_baseline)
            log.info "operation=run_growth_cycle source_set=#{resolved[:selected_baseline][:source_set_sha256]} pid=#{::Process.pid} status=source_bound"
            Legion::Settings.with_overlay(extensions: { mind_growth: { local_verification: { request: resolved[:request] } } }) do
              execute_baseline_verification(trace: trace)
            end
          end

          def execute_baseline_verification(trace:)
            verification = if settings.dig(:local_verification, :enrollment, :package_root)
                             Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.run_enrolled_baseline(
                               request: settings[:local_verification][:request]
                             )
                           else
                             verify_local_candidate(canary: nil, read_only: repair_input_action == 'preview')
                           end
            return failure(trace, :verification_disabled) unless verification
            return run_native_correction(trace: trace, baseline: verification) if repairable_baseline_replay?(baseline: verification)

            verification_response(trace: trace, verification: verification)
          end

          def repairable_baseline_replay?(baseline:)
            growth = settings
            return false unless growth[:enabled] == true && growth[:autonomous_build] == true
            return false if Legion::Settings.dig(:client, :shutting_down)
            return false unless growth[:local_verification][:enabled] == true && growth[:canary_limits][:max_revisions].eql?(1)

            policy = growth[:local_verification][:repair]
            policy.is_a?(Hash) && policy[:enabled] == true && baseline[:success] == true && baseline[:replayed] == true &&
              baseline[:status].to_s == 'baseline_recorded' && baseline[:assessment_status].to_s == 'failed'
          end

          def run_native_correction(trace:, baseline:)
            trace[:steps] << baseline.merge(step: :local_verification)
            evaluation_id = baseline.fetch(:evaluation_id)
            unless evaluation_id.is_a?(String) && evaluation_id.match?(/\A[0-9a-f]{64}\z/)
              raise ArgumentError, 'native correction requires a saved evaluation identity'
            end

            parent = { kind: 'evaluation', id: evaluation_id }
            correction = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new.advance(parent: parent, **repair_input_options)
            unless correction.is_a?(Hash) && [true, false].include?(correction[:success])
              raise ArgumentError, 'native correction must return an explicit success result'
            end

            correction = correction.except(:generation)
            if correction[:reason] == :repair_already_attempted
              Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.hold_spent_repair(
                root: settings[:base_path], request: settings.dig(:local_verification, :request), parent: parent
              )
            end
            log.info "operation=run_native_correction evaluation=#{evaluation_id} status=#{correction[:status]} reason=#{correction[:reason]}"
            unless correction[:success] == true && correction[:status].to_s == 'revision_ready'
              return verification_response(trace: trace, verification: correction, step: :local_correction)
            end

            write_repair_dispatch_marker
            verify_native_correction(trace: trace, parent: parent, correction: correction)
          end

          def repair_input_options
            repair_input_action == 'preview' ? { inspect_only: true } : {}
          end

          def repair_input_action
            action = settings[:local_verification][:input_action]
            raise ArgumentError, 'local_verification.input_action must be dispatch or preview' unless %w[dispatch preview].include?(action)

            action
          end

          def verify_native_correction(trace:, parent:, correction:)
            generation_id = correction[:generation_id]
            unless generation_id.is_a?(String) && generation_id.match?(/\A[0-9a-f]{64}\z/)
              raise ArgumentError, 'native correction must identify its saved generation'
            end

            trace[:steps] << correction.merge(step: :local_correction)
            verifier = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
            verification = verifier.dispatched_refusal(root: settings[:base_path], **correction) if correction[:replayed]
            verification ||= verifier.verify_repair(parent: parent, generation_id: generation_id)
            unless verification.is_a?(Hash) && [true, false].include?(verification[:success])
              raise ArgumentError, 'native correction verification must return an explicit success result'
            end

            log.info "operation=verify_native_correction generation=#{generation_id} status=#{verification[:status]} reason=#{verification[:reason]}"
            if verification[:reason] == :canonical_baseline_mismatch
              Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.hold_refused_review(root: settings[:base_path], verification: verification)
            elsif verification[:success] == false && settings.dig(:local_verification, :enrollment) &&
                  (verification[:reason] == :review_already_attempted || verification[:verification_id])
              Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.hold_spent_review(
                root: settings[:base_path], request: settings.dig(:local_verification, :request), parent: parent, generation_id: generation_id
              )
            end

            verification_response(trace: trace, verification: verification)
          end

          def write_repair_dispatch_marker
            root = settings[:base_path]
            return unless root.is_a?(String) && !root.empty?

            request = settings.dig(:local_verification, :request)
            path = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.repair_dispatch_path(root: root, request: request)
            File.open(path, 'wx', 0o600) do |f|
              f.write(json_dump({ dispatched_at: Time.now.to_i }))
            end
          rescue Errno::EEXIST => e
            handle_exception(e, level: :warn, operation: :write_repair_dispatch_marker)
            nil
          end

          # The reserved weakness has no executable contract yet. Record why
          # the highest-ranked item is awaiting preparation; the dispatch
          # stays bound to the reservation and no substitute runs.
          def awaiting_preparation(trace:, state:, reason:, diagnostics: nil)
            reserved = state.is_a?(Hash) ? state[:reserved] : nil
            weakness_id = reserved.is_a?(Hash) ? reserved[:id] : nil
            trace[:steps] << { step: :awaiting_preparation, success: false, reason: reason,
                               weakness_id: weakness_id,
                               reservation_id: dispatch_reservation_id(state: state),
                               diagnostics: diagnostics }
            detail = diagnostics.is_a?(String) ? " diagnostics=#{diagnostics[0, 400]}" : ''
            log.info 'operation=run_validated_contract status=awaiting_preparation ' \
                     "reason=#{reason} weakness=#{weakness_id}#{detail}"
            nil
          end

          # The reservation id recorded by the scheduler, recomputed from the
          # recorded hold reference and weakness when the state file predates
          # the field. The dispatch never invents an identity.
          def dispatch_reservation_id(state:)
            reserved = state.is_a?(Hash) ? state[:reserved] : nil
            return nil unless reserved.is_a?(Hash) && reserved[:id].is_a?(String)

            reserved[:reservation_id] ||
              Legion::Extensions::MindGrowth::Helpers::GrowthScheduler.reservation_id(
                reference: Legion::Extensions::MindGrowth::Helpers::GrowthScheduler.origin_reference(state: state), weakness_id: reserved[:id]
              )
          end

          # The dispatch marker is create-once and carries the reservation
          # binding (reservation id, parent hold reference, contract,
          # workspace) so a crash before or after dispatch, a saved reply, a
          # stale verifier or a duplicate delivery all reconcile to the same
          # durable identity without a second generator call.
          def write_dispatch_marker(root:, state:, contract:)
            reservation_id = dispatch_reservation_id(state: state)
            marker = { schema_version: DISPATCH_MARKER_SCHEMA_VERSION, reservation_id: reservation_id,
                       parent:       Legion::Extensions::MindGrowth::Helpers::GrowthScheduler.origin_reference(state: state),
                       contract:     { trial_id: contract[:trial_id], weakness_id: contract[:weakness_id],
                                       feature_set: contract[:feature_set] },
                       weakness_id:  contract[:weakness_id],
                       workspace:    File.realpath(root),
                       generated_at: Time.now.to_i }
            marker[:marker_id] = Digest::SHA256.hexdigest(json_dump(marker.except(:marker_id)))
            File.open(File.join(root, DISPATCH_MARKER), 'wx', 0o600) do |f|
              f.write(json_dump(marker))
            end
            { status: :dispatched, existing: false, marker: marker }
          rescue Errno::EEXIST => e
            handle_exception(e, level: :warn, operation: :write_dispatch_marker)
            existing = read_dispatch_marker(root: root)
            if existing && existing.except(:generated_at, :marker_id) == marker.except(:generated_at, :marker_id)
              { status: :recorded, existing: true, marker: existing }
            else
              log.warn 'operation=run_validated_contract decision=hold ' \
                       "reason=dispatch_marker_conflict root=#{root}"
              { status: :held, existing: true, marker: existing, reason: :dispatch_marker_conflict }
            end
          end

          def read_dispatch_marker(root:)
            path = File.join(root, DISPATCH_MARKER)
            return nil unless File.file?(path) && File.realpath(path) == path

            marker = json_load(File.binread(path))
            return nil unless marker.is_a?(Hash) &&
                              marker[:schema_version] == DISPATCH_MARKER_SCHEMA_VERSION &&
                              marker[:reservation_id].is_a?(String) &&
                              marker[:marker_id].is_a?(String) &&
                              Digest::SHA256.hexdigest(json_dump(marker.except(:marker_id))) == marker[:marker_id]

            marker
          rescue Legion::JSON::ParseError, IOError, SystemCallError, KeyError, TypeError => e
            handle_exception(e, level: :warn, operation: :read_dispatch_marker)
            nil
          end

          def external_verification?
            policy = settings[:local_verification]
            raise ArgumentError, 'local_verification must be a Hash' unless policy.is_a?(Hash)

            policy[:enabled] == true && policy[:request].is_a?(Hash) && %w[operator_control baseline].include?(policy[:request][:mode])
          end

          def local_verification_enabled?
            policy = settings[:local_verification]
            raise ArgumentError, 'local_verification must be a Hash' unless policy.is_a?(Hash)

            policy[:enabled] == true
          end

          def local_verification_requested?
            policy = settings[:local_verification]
            raise ArgumentError, 'local_verification must be a Hash' unless policy.is_a?(Hash)

            policy[:enabled] == true && !policy[:request].nil?
          end

          def local_rollback_requested?
            policy = settings[:local_adoption]
            raise ArgumentError, 'local_adoption must be a Hash' unless policy.is_a?(Hash)
            raise ArgumentError, 'local_adoption.rollback must be a Hash' unless policy[:rollback].is_a?(Hash)

            policy[:rollback][:enabled] == true
          end

          def run_local_rollback(trace:)
            return failure(trace, :shutting_down) if Legion::Settings.dig(:client, :shutting_down)

            growth = settings
            scope = growth[:canary] || growth.dig(:local_verification, :enrollment, :job, :canary)
            return failure(trace, :rollback_scope_required) unless scope.is_a?(Hash) && !scope.empty?
            return failure(trace, :local_adoption_disabled) unless growth[:local_adoption][:enabled] == true

            expected = growth[:local_adoption][:rollback][:expected_generation_id]
            result = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.rollback(expected_generation_id: expected)
            trace[:steps] << result.merge(step: :local_rollback, requested_generation_id: expected)
            trace[:completed_at] = Time.now.utc
            trace[:duration_ms] = ((trace[:completed_at] - trace[:started_at]) * 1000).round
            { success: result[:success] == true, rollback: result, trace: trace }
          end

          def verify_local_candidate(canary:, read_only: false)
            growth = settings
            return unless growth[:enabled] == true && growth[:autonomous_build] == true
            return if Legion::Settings.dig(:client, :shutting_down)

            policy = growth[:local_verification]
            raise ArgumentError, 'local_verification must be a Hash' unless policy.is_a?(Hash)
            return unless local_verification_requested?
            return unless policy[:enabled] == true
            return unless canary&.[](:success) || external_verification?

            options = read_only ? { read_only: true } : {}
            result = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verify(request: policy[:request], canary: canary, **options)
            unless result.is_a?(Hash) && [true, false].include?(result[:success])
              raise ArgumentError, 'local verification must return an explicit success result'
            end

            result
          end

          def select_verified_candidate(verification:)
            return if %w[baseline_recorded revision_generated revision_ready revision_evaluated input_prepared].include?(verification[:status].to_s)

            policy = settings[:local_adoption]
            raise ArgumentError, 'local_adoption must be a Hash' unless policy.is_a?(Hash)
            return unless local_adoption_selection_requested?(policy: policy)
            unless verification[:success] == true && verification[:qualified] == true && verification[:approved] == true
              return { success: false, status: :held, reason: :candidate_not_approved }
            end

            Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.select(verification_id: verification[:verification_id])
          end

          def record_activation(proposal:, target:, result:, **)
            test = result[:integration_test]
            current = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(result[:proposal_id])
            return result.merge(reason: :stale_proposal) unless current.equal?(proposal) && proposal.status == :passing
            return result.merge(reason: :stale_registration) unless activation_target(proposal: proposal) == target

            unless test[:success]
              # A registration can disappear during a reload. Leave the
              # reviewed build eligible for a later explicit check.
              return result.merge(reason: test[:reason]) unless %i[runner_failed invalid_response].include?(test[:reason])

              proposal.transition!(:degraded)
              Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
              return result.merge(reason: test[:reason])
            end

            unless test[:revision] == target[:revision] &&
                   Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.current?(revision: target[:revision])
              return result.merge(reason: :stale_registration)
            end

            proposal.transition!(:wired)
            proposal.transition!(:active)
            Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
            result.merge(activated: true, success: true)
          end

          def local_adoption_selection_requested?(policy:)
            return false unless policy[:enabled] == true
            return false if policy[:worker_id].nil?
            unless policy[:worker_id].is_a?(String) && policy[:worker_id].match?(/\A[a-zA-Z0-9][\w.-]{0,127}\z/)
              raise ArgumentError, 'local_adoption.worker_id must be a valid identifier'
            end

            raise ArgumentError, 'local_adoption.mode must be explicit or verified_scope' unless %w[explicit verified_scope].include?(policy[:mode])

            true
          end

          def activation_target(proposal:, expected_phase: nil, **)
            phase = Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.allocate_phase(
              category: proposal.category, runner_methods: proposal.runner_methods
            )
            target = Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.registration(phase: phase[:phase])
            return target unless target[:success]
            return { success: false, reason: :phase_not_registered } unless expected_phase.nil? || expected_phase.to_s == target[:phase].to_s

            declared = target[:extension_name].delete_prefix('lex-').split('-').map(&:capitalize).join
            methods = proposal.runner_methods
            return { success: false, reason: :phase_not_registered } unless methods.is_a?(Array) && methods.size == 1 && methods.first.is_a?(Hash)

            function = methods.first[:name]
            unless proposal.name == target[:extension_name] && [declared, target[:ext].to_s].include?(proposal.module_name.to_s) &&
                   target[:fn].to_s == function.to_s
              return { success: false, reason: :phase_not_registered }
            end

            target
          end

          def propose_from_priorities(priorities, max)
            priorities.first(max).filter_map do |priority_name|
              name = "lex-#{priority_name.to_s.tr('_', '-')}"
              result = Legion::Extensions::MindGrowth::Runners::Proposer.propose_concept(
                name:        name,
                category:    category_for_requirement(priority_name),
                description: "Cognitive extension for #{priority_name} (recommended by gap analysis)"
              )
              result if result[:success]
            end
          end

          def category_for_requirement(requirement)
            REQUIREMENT_CATEGORIES[requirement.to_sym]
          end

          def classify_and_trace_evaluations(evaluated, trace)
            auto_approved = evaluated.select { |e| e[:auto_approved] }
            approved      = evaluated.select { |e| e[:approved] && !e[:auto_approved] }
            rejected      = evaluated.reject { |e| e[:approved] }
            trace[:steps] << { step: :evaluate, evaluated: evaluated.size,
                               auto_approved: auto_approved.size,
                               approved: approved.size,
                               rejected: rejected.size,
                               held_for_review: approved.size }
          end

          def execute_build_step(trace, base_path, force)
            result = build_autonomous_proposals(
              proposal_ids: proposal_ids_from_trace(trace), base_path: base_path, force: force
            )
            builds = result[:builds]
            trace[:steps] << { step: :build, attempted: builds.size,
                               succeeded: builds.count { |build| build[:success] },
                               failed: builds.count { |build| !build[:success] },
                               held: result[:held].size, decisions: result[:held] }
            return failure(trace, result[:error]) unless result[:success]

            nil
          end

          def proposal_ids_from_trace(trace)
            propose_step = trace[:steps].find { |s| s[:step] == :propose }
            propose_step[:proposals]
          end

          def select_buildable(proposal_ids, force, held)
            proposal_ids.filter_map do |id|
              proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(id)
              unless proposal&.status == :approved
                held << { proposal_id: id, reason: :not_approved }
                next
              end

              risk = Legion::Extensions::MindGrowth::Runners::RiskAssessor.assess_risk(proposal_id: id)
              reason = autonomous_hold_reason(id, risk)
              reason ||= :score_threshold unless force || proposal.auto_approvable?
              if reason
                held << { proposal_id: id, reason: reason, risk: risk }
                log.debug { "operation=select_buildable proposal_id=#{id} decision=hold reason=#{reason} risk=#{risk[:risk_tier]}" }
                next
              end

              { proposal: proposal.to_h }
            end
          end

          def autonomous_hold_reason(proposal_id, risk)
            return :risk_assessment_failed unless risk[:success]

            case risk[:recommendation]
            when :auto_approve, :governance
              tally = Legion::Extensions::MindGrowth::Runners::Governance.tally_votes(proposal_id: proposal_id)
              return :governance_failed unless tally[:success]
              return :governance_rejected if tally[:verdict] == :rejected
              return :governance if risk[:recommendation] == :governance && tally[:verdict] != :approved

              nil
            when :human_required, :blocked
              risk[:recommendation]
            else
              :risk_assessment_failed
            end
          end

          def autonomous_build_path(base_path)
            growth = settings
            return { success: false, error: :autonomous_build_disabled } unless growth[:enabled] == true && growth[:autonomous_build] == true
            return { success: false, error: :canary_only } unless growth[:canary].nil?

            Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve(base_path: base_path)
          end

          def evaluate_proposals(proposals)
            proposals.filter_map do |p|
              result = Legion::Extensions::MindGrowth::Runners::Proposer.evaluate_proposal(proposal_id: p[:proposal][:id])
              result if result[:success]
            end
          end

          def build_proposals(proposals, base_path)
            outcomes = [true, false]
            proposals.map do |a|
              result = Legion::Extensions::MindGrowth::Runners::Builder.build_extension(
                proposal_id:      a[:proposal][:id],
                base_path:        base_path,
                require_verifier: true
              )
              if result.is_a?(Hash) && outcomes.include?(result[:success])
                result
              else
                { success: false, error: :invalid_build_result, proposal_id: a[:proposal][:id] }
              end
            end
          end

          def failure(trace, reason)
            trace[:completed_at] = Time.now.utc
            trace[:duration_ms] = ((trace[:completed_at] - trace[:started_at]) * 1000).round
            trace[:failure_reason] = reason
            if [:autonomous_build_disabled, 'no priorities identified', 'no proposals created'].include?(reason)
              log.debug { "operation=run_growth_cycle decision=skip reason=#{reason.inspect} duration_ms=#{trace[:duration_ms]}" }
            else
              log.warn "operation=run_growth_cycle status=failed reason=#{reason.inspect} duration_ms=#{trace[:duration_ms]}"
            end
            { success: false, trace: trace, error: reason }
          end
        end
      end
    end
  end
end
