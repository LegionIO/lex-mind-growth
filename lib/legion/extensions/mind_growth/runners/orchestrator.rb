# frozen_string_literal: true

require 'timeout'
require 'digest/sha2'
require 'legion/logging'

require 'legion/extensions/mind_growth/helpers/growth_cycle'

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

# Developer is optional for ordinary Growth. A selected Developer bundle
# supplies the existing fixed origin resolver before native registration.
require 'legion/extensions/developer/helpers/project_request' if Gem.loaded_specs.key?('lex-developer')

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Orchestrator
          include Legion::Extensions::MindGrowth::Helpers::GrowthCycle
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          # rubocop:disable-next Style/ModuleFunction -- Runner discovery requires public instance methods.
          extend self

          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :run_growth_cycle,
                       desc: 'Review growth opportunities or prepare a locally scoped candidate.',
                       remote_invocable: false, mcp_exposed: false,
                       entry_binding: if defined?(Legion::Extensions::Developer::Helpers::ProjectRequest)
                                        { required: false, scope_kind: :project, selector: :request_kind,
                                          chains: { construct: 'developer.construct.v1', consume: 'developer.consume.v1',
                                                    consequence: 'developer.consequence.v1' },
                                          origin_resolver: Legion::Extensions::Developer::Helpers::ProjectRequest }
                                      end,
                       inputs: {
                         existing_extensions: { type: :array, required: false }, base_path: { type: :string, required: false },
                         max_proposals: { type: :integer, required: false }, force: { type: :boolean, required: false },
                         source_root: { type: :string, required: false, desc: 'An actual source project for source-edit preparation.' },
                         project_ref: { type: :string, required: false }, request_ref: { type: :string, required: false }
                       },
                       outputs: { success: { type: :boolean }, status: { type: :string }, trace: { type: :object }, canary: { type: :object },
                                  verification: { type: :object }, adoption: { type: :object }, rollback: { type: :object },
                                  assessment: { type: :object }, project_ref: { type: :string }, request_ref: { type: :string },
                                  request_revision: { type: :integer }, request_digest: { type: :string },
                                  task_id: { type: :integer, persist: true }, next: { type: :object, persist: true },
                                  reason: { type: :string, persist: true } }
            definition :run_approved_build,
                       desc: 'Consume one explicitly reviewed local operator build request.',
                       remote_invocable: false, mcp_exposed: false, inputs: {},
                       outputs: { success: { type: :boolean }, status: { type: :string }, proposal_id: { type: :string },
                                  request_id: { type: :string } }
          end

          def run_growth_cycle(existing_extensions: nil, base_path: nil, max_proposals: nil, force: false, source_root: nil,
                               project_ref: nil, request_ref: nil, **)
            trace = { started_at: Time.now.utc, steps: [] }
            if project_ref || request_ref
              return run_managed_cycle(trace: trace, project_ref: project_ref, request_ref: request_ref,
                                       legacy: { existing_extensions: existing_extensions, base_path: base_path,
                                                 max_proposals: max_proposals, source_root: source_root, force: force })
            end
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

          REQUIREMENT_CATEGORIES = Legion::Extensions::MindGrowth::Helpers::GrowthCycle::REQUIREMENT_CATEGORIES

          DISPATCH_MARKER = Legion::Extensions::MindGrowth::Helpers::GrowthCycle::DISPATCH_MARKER
          DISPATCH_MARKER_SCHEMA_VERSION = Legion::Extensions::MindGrowth::Helpers::GrowthCycle::DISPATCH_MARKER_SCHEMA_VERSION

          def growth_status(**)
            stats = Legion::Extensions::MindGrowth::Runners::Proposer.proposal_stats
            profile = Legion::Extensions::MindGrowth::Runners::Analyzer.cognitive_profile
            log.debug { "operation=growth_status proposals=#{stats.dig(:stats, :total)} coverage=#{profile[:overall_coverage]}" }

            report = { success:        true,
                       proposals:      stats[:stats],
                       coverage:       profile[:overall_coverage],
                       model_coverage: profile[:model_coverage]&.map { |m| { model: m[:model], coverage: m[:coverage] } } }
            report[:source_status] = current_growth_source
            report[:assessments] = retained_assessment_status
            report[:managed_requests] = managed_assessment_status(records: report[:assessments][:records]) if report[:assessments].is_a?(Hash)
            report[:reactor] = reactor_status if reactor_observation_requested?(growth: settings)
            report[:enrollment] = configured_enrollment_status(growth: settings) if settings.dig(:local_verification, :enrollment).is_a?(Hash)
            report[:canary] = retained_canary_status unless settings[:canary].nil?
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
        end
      end
    end
  end
end
