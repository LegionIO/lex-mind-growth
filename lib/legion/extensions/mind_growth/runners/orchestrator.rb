# frozen_string_literal: true

require 'pathname'

require 'legion/extensions/mind_growth/helpers/analysis_settings'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Orchestrator
          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)

          extend self

          def run_growth_cycle(existing_extensions: nil, base_path: nil,
                               max_proposals: Legion::Extensions::MindGrowth::Helpers::AnalysisSettings.proposals[:max_proposals], force: false, **)
            trace = { started_at: Time.now.utc, steps: [] }

            # Step 1: Analyze gaps in the cognitive ecosystem
            gaps = Runners::Analyzer.recommend_priorities(existing_extensions: existing_extensions)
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

            trace[:completed_at] = Time.now.utc
            trace[:duration_ms] = ((trace[:completed_at] - trace[:started_at]) * 1000).round

            log_cycle_summary(trace)
            { success: true, trace: trace }
          rescue StandardError => e
            log.error "[mind_growth:orchestrator] growth cycle failed: #{e.message}"
            { success: false, error: e.message, trace: trace }
          end

          REQUIREMENT_CATEGORIES = {
            attention:           :perception,
            global_workspace:    :cognition,
            broadcasting:        :communication,
            working_memory:      :memory,
            consciousness:       :introspection,
            prediction:          :cognition,
            free_energy:         :cognition,
            predictive_coding:   :cognition,
            belief_revision:     :cognition,
            active_inference:    :cognition,
            error_monitoring:    :safety,
            intuition:           :cognition,
            dual_process:        :cognition,
            inhibition:          :safety,
            executive_function:  :cognition,
            cognitive_control:   :cognition,
            emotion:             :introspection,
            somatic_marker:      :introspection,
            interoception:       :perception,
            appraisal:           :introspection,
            embodied_simulation: :perception,
            episodic_buffer:     :memory,
            cognitive_load:      :introspection
          }.freeze

          def growth_status(**)
            stats = Runners::Proposer.proposal_stats
            profile = Runners::Analyzer.cognitive_profile

            { success:        true,
              proposals:      stats[:stats],
              coverage:       profile[:overall_coverage],
              model_coverage: profile[:model_coverage]&.map { |m| { model: m[:model], coverage: m[:coverage] } } }
          end

          def build_autonomous_proposals(proposal_ids:, base_path: nil, force: false, **)
            configuration = autonomous_build_path(base_path)
            return configuration.merge(builds: [], held: []) unless configuration[:success]

            held = []
            buildable = select_buildable(proposal_ids, force, held)
            builds = build_proposals(buildable, configuration[:path])
            { success: true, builds: builds, held: held, base_path: configuration[:path] }
          end

          def post_build_pipeline(proposal_id:, **)
            proposal = Runners::Proposer.get_proposal_object(proposal_id)
            return { success: false, skipped: true, reason: 'proposal not found' } unless proposal
            return { success: false, skipped: true, reason: "not in :passing state (is #{proposal.status})" } unless proposal.status == :passing

            result = { proposal_id: proposal_id }

            log.info "[orchestrator] wiring proposal #{proposal_id}"
            wire_result = wire_proposal(proposal)
            result[:wire] = wire_result

            gaia_wire_skip = wire_result[:reason] == :gaia_not_available
            wire_failed    = !gaia_wire_skip && wire_result[:success] == false

            if wire_failed
              log.warn "[orchestrator] wiring failed for #{proposal_id}: #{wire_result[:reason]}"
              result[:activated] = false
              result[:success]   = false
              result[:reason]    = :wire_failed
              return result
            end

            if gaia_wire_skip
              log.info "[orchestrator] wiring skipped for #{proposal_id} (GAIA unavailable)"
            else
              proposal.transition!(:wired)
              Runners::Proposer.persist_proposal(proposal)
            end

            log.info "[orchestrator] testing proposal #{proposal_id}"
            test_result = test_proposal(proposal)
            result[:integration_test] = test_result

            if test_result[:reason] == :gaia_not_available
              log.info "[orchestrator] integration test skipped for #{proposal_id} (GAIA unavailable)"
              result[:success]   = false
              result[:activated] = false
              result[:reason]    = :gaia_not_available
              return result
            end

            if test_result[:success] == false
              proposal.transition!(:degraded)
              Runners::Proposer.persist_proposal(proposal)
              result[:activated] = false
              result[:success]   = false
              log.info "[orchestrator] proposal #{proposal_id} degraded after integration test"
            else
              proposal.transition!(:active)
              Runners::Proposer.persist_proposal(proposal)
              result[:activated] = true
              result[:success]   = true
              log.info "[orchestrator] proposal #{proposal_id} activated"
            end

            result
          rescue StandardError => e
            log.error "[orchestrator] post_build_pipeline failed for #{proposal_id}: #{e.message}"
            { success: false, error: e.message }
          end

          private

          def wire_proposal(proposal)
            phase = Helpers::PhaseAllocator.allocate_phase(
              category:       proposal.category,
              runner_methods: proposal.runner_methods
            )
            log.info "[orchestrator] wiring #{proposal.name} into tick phase #{phase[:phase]}"
            Runners::Wirer.wire_extension(
              extension_name: proposal.name,
              ext_module:     proposal.module_name,
              runner_module:  "#{proposal.module_name}::Runners",
              fn:             proposal.runner_methods&.first&.dig(:name) || 'status',
              phase:          phase[:phase]
            )
          rescue StandardError => e
            log.error "[orchestrator] wire_proposal failed for #{proposal.name}: #{e.message}"
            { success: false, reason: e.message }
          end

          def test_proposal(proposal)
            log.info "[orchestrator] running integration test for #{proposal.name}"
            phase = Helpers::PhaseAllocator.allocate_phase(
              category:       proposal.category,
              runner_methods: proposal.runner_methods
            )
            Runners::IntegrationTester.test_extension_in_tick(
              ext_module:    proposal.module_name,
              runner_module: "#{proposal.module_name}::Runners",
              fn:            proposal.runner_methods&.first&.dig(:name) || 'status',
              phase:         phase[:phase]
            )
          rescue StandardError => e
            log.error "[orchestrator] test_proposal failed for #{proposal.name}: #{e.message}"
            { success: false, reason: e.message }
          end

          def propose_from_priorities(priorities, max)
            priorities.first(max).filter_map do |priority_name|
              name = "lex-#{priority_name.to_s.tr('_', '-')}"
              result = Runners::Proposer.propose_concept(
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
            return { success: false, error: :autonomous_build_disabled } unless Legion::Settings.dig(:mind_growth, :autonomous_build) == true

            configured = Legion::Settings.dig(:mind_growth, :base_path)
            return { success: false, error: :base_path_required } unless configured.is_a?(String) && !configured.strip.empty?

            configured_path = Pathname.new(configured).realpath
            target = base_path ? Pathname.new(base_path).realpath : configured_path
            working_directory = Pathname.pwd.realpath
            working_tree = working_directory.ascend.find { |directory| directory.join('.git').exist? } || working_directory
            unless configured_path.directory? && target.directory? && target.ascend.include?(configured_path)
              return { success: false, error: :invalid_base_path }
            end
            if configured_path.ascend.include?(working_tree) || target.ascend.include?(working_tree)
              return { success: false, error: :base_path_in_working_tree }
            end

            { success: true, path: target.to_s }
          rescue StandardError => e
            log.warn "[mind_growth:orchestrator] invalid autonomous build path: #{e.message}"
            { success: false, error: :invalid_base_path }
          end

          def evaluate_proposals(proposals)
            proposals.filter_map do |p|
              result = Runners::Proposer.evaluate_proposal(proposal_id: p[:proposal][:id])
              result if result[:success]
            end
          end

          def build_proposals(proposals, base_path)
            proposals.map do |a|
              Legion::Extensions::MindGrowth::Runners::Builder.build_extension(
                proposal_id: a[:proposal][:id],
                base_path:   base_path
              )
            end
          end

          def failure(trace, reason)
            trace[:completed_at] = Time.now.utc
            trace[:duration_ms] = ((trace[:completed_at] - trace[:started_at]) * 1000).round
            trace[:failure_reason] = reason
            { success: false, trace: trace, error: reason }
          end

          def log_cycle_summary(trace)
            build_step = trace[:steps].find { |s| s[:step] == :build }
            succeeded = build_step ? build_step[:succeeded] : 0
            log.info "[mind_growth:orchestrator] cycle complete: #{succeeded} extensions built"
          end
        end
      end
    end
  end
end
