# frozen_string_literal: true

require 'legion/logging'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/helpers/validation'
require 'legion/extensions/mind_growth/runners/proposer'
require 'legion/extensions/mind_growth/runners/orchestrator'
require 'legion/extensions/mind_growth/runners/integration_tester'
require 'legion/extensions/mind_growth/runners/validator'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module SwarmBuilder
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          extend self

          ACTIVITY_ROLES = {
            concept_exploration: %i[finder reviewer coordinator].freeze,
            parallel_build:      %i[fixer validator coordinator].freeze,
            adversarial_review:  %i[reviewer fixer coordinator].freeze,
            integration_sweep:   %i[validator fixer coordinator].freeze
          }.freeze

          CHARTER_TYPES = ACTIVITY_ROLES.keys.freeze

          def create_build_swarm(charter_type:, objective:, proposal_ids: [], **)
            charter_type_sym = CHARTER_TYPES.find { |type| type.to_s == charter_type.to_s }
            unless charter_type_sym
              log.warn 'operation=create_build_swarm reason=invalid_charter_type'
              return { success: false, reason: :invalid_charter_type }
            end

            unless swarm_available?
              log.warn "operation=create_build_swarm type=#{charter_type} reason=swarm_unavailable"
              return { success: false, reason: :swarm_unavailable }
            end

            roles = ACTIVITY_ROLES[charter_type_sym]

            result = Legion::Extensions::Swarm::Runners::Swarm.create_swarm(
              name:      "mind-growth-#{charter_type_sym}",
              objective: objective,
              roles:     roles
            )

            charter_id = result[:charter_id] || result.dig(:charter, :id)
            if result[:error] || result[:success] == false || charter_id.to_s.empty?
              log.warn "operation=create_build_swarm charter_type=#{charter_type_sym} reason=#{result[:reason] || result[:error] || :swarm_creation_failed}"
              return { success: false, reason: :swarm_creation_failed }
            end

            saved = Legion::Extensions::Swarm::Runners::Workspace.workspace_put(
              charter_id: charter_id,
              key:        'proposals',
              value:      proposal_ids.dup,
              author:     'mind-growth'
            )
            unless saved[:success] == true
              log.warn "operation=create_build_swarm charter_id=#{charter_id} reason=workspace_write_unconfirmed"
              return { success: false, charter_id: charter_id, reason: :workspace_write_unconfirmed }
            end

            log.info "operation=create_build_swarm charter_id=#{charter_id} type=#{charter_type_sym} roles=#{roles.size}"
            { success: true, charter_id: charter_id, charter_type: charter_type_sym, roles: roles }
          end

          def join_build_swarm(charter_id:, agent_id:, role:, **)
            unless swarm_available?
              log.warn "operation=join_build_swarm charter_id=#{charter_id} reason=swarm_unavailable"
              return { success: false, reason: :swarm_unavailable }
            end

            result = Legion::Extensions::Swarm::Runners::Swarm.join_swarm(
              charter_id: charter_id,
              agent_id:   agent_id,
              role:       role.is_a?(String) ? role.to_sym : role
            )
            result = result.merge(success: result[:joined] == true) unless result.key?(:success)
            if result[:success]
              log.info "operation=join_build_swarm charter_id=#{charter_id} agent_id=#{agent_id} role=#{role} status=joined"
            else
              reason = result[:reason] || result[:error]
              log.warn "operation=join_build_swarm charter_id=#{charter_id} agent_id=#{agent_id} role=#{role} reason=#{reason || :join_failed}"
            end
            result
          end

          def execute_swarm_build(charter_id:, **)
            unless swarm_available?
              log.warn "operation=execute_swarm_build charter_id=#{charter_id} reason=swarm_unavailable"
              return { success: false, reason: :swarm_unavailable }
            end

            charter = charter_details(charter_id: charter_id)
            charter_type = CHARTER_TYPES.find { |type| charter[:name] == "mind-growth-#{type}" } if charter
            unless charter_type
              log.warn "operation=execute_swarm_build charter_id=#{charter_id} reason=unknown_charter_type"
              return { success: false, reason: :unknown_charter_type }
            end

            return { success: false, reason: :closed_swarm, charter_id: charter_id } unless %i[forming active].include?(charter[:status])

            ids = []
            unless charter_type == :concept_exploration
              record = Legion::Extensions::Swarm::Runners::Workspace.workspace_get(charter_id: charter_id, key: 'proposals')
              return { success: false, reason: :workspace_unavailable, charter_id: charter_id, results: [] } unless record[:success]

              ids = record.dig(:entry, :value)
              return { success: false, reason: :invalid_proposals, charter_id: charter_id, results: [] } unless ids.is_a?(Array)
            end

            key, results, summary = run_activity(charter_type: charter_type, proposal_ids: ids)
            stored = Legion::Extensions::Swarm::Runners::Workspace.workspace_put(
              charter_id: charter_id, key: key, value: summary, author: 'mind-growth'
            )
            success = results.all? { |row| row[:success] == true && row[:compatible] != false }
            log.debug { "operation=execute_swarm_build charter_id=#{charter_id} type=#{charter_type} results=#{results.size} stored=#{stored[:success]}" }
            report = { success: success, charter_id: charter_id, charter_type: charter_type, results: results }
            return report if stored[:success] == true

            report.merge(success: false, reason: :workspace_write_unconfirmed)
          end

          def complete_build_swarm(charter_id:, outcome: :success, **)
            unless swarm_available?
              log.warn "operation=complete_build_swarm charter_id=#{charter_id} reason=swarm_unavailable"
              return { success: false, reason: :swarm_unavailable }
            end

            result = Legion::Extensions::Swarm::Runners::Swarm.complete_swarm(
              charter_id: charter_id,
              outcome:    outcome == 'success' ? :success : outcome
            )
            result = result.merge(success: result[:completed] == true) unless result.key?(:success)
            if result[:success]
              log.info "operation=complete_build_swarm charter_id=#{charter_id} outcome=#{outcome} status=completed"
            else
              reason = result[:reason] || result[:error]
              log.warn "operation=complete_build_swarm charter_id=#{charter_id} outcome=#{outcome} reason=#{reason || :completion_failed}"
            end
            result
          end

          def swarm_build_status(charter_id:, **)
            unless swarm_available?
              log.debug { "operation=swarm_build_status charter_id=#{charter_id} reason=swarm_unavailable" }
              return { success: false, reason: :swarm_unavailable }
            end

            status_result = charter_details(charter_id: charter_id)
            return { success: false, reason: :not_found } unless status_result

            workspace_result = Legion::Extensions::Swarm::Runners::Workspace.workspace_list(charter_id: charter_id)

            return { success: false, reason: :workspace_unavailable, status: status_result[:status] } unless workspace_result[:success]

            workspace_keys = workspace_result.fetch(:entries).keys
            log.debug { "operation=swarm_build_status charter_id=#{charter_id} status=#{status_result[:status]} workspace_keys=#{workspace_keys.size}" }

            { success: true, status: status_result[:status], workspace_keys: workspace_keys }
          end

          def active_build_swarms(**)
            unless swarm_available?
              log.debug { 'operation=active_build_swarms reason=swarm_unavailable' }
              return { success: false, reason: :swarm_unavailable }
            end

            all_swarms = Legion::Extensions::Swarm::Runners::Swarm.active_swarms
            swarms = Array(all_swarms[:charters] || all_swarms[:swarms]).select { |swarm| mind_growth_swarm?(swarm: swarm) }
            log.debug { "operation=active_build_swarms count=#{swarms.size}" }

            { success: true, swarms: swarms, count: swarms.size }
          end

          private

          # The Swarm plugin is optional. The host supplies the runner methods.
          def swarm_available?
            defined?(Legion::Extensions::Swarm::Runners::Swarm) && defined?(Legion::Extensions::Swarm::Runners::Workspace)
          end

          def mind_growth_swarm?(swarm:)
            CHARTER_TYPES.any? { |type| swarm[:name] == "mind-growth-#{type}" }
          end

          def charter_details(charter_id:)
            result = Legion::Extensions::Swarm::Runners::Swarm.get_swarm(charter_id: charter_id)
            result.fetch(:charter) if result[:found] == true
          end

          def run_activity(charter_type:, proposal_ids:)
            case charter_type
            when :concept_exploration
              proposals = execute_concept_exploration
              ['explored_proposals', proposals, proposals.filter_map { |row| row.dig(:proposal, :id) if row[:success] }]
            when :parallel_build
              builds = execute_parallel_build(proposal_ids: proposal_ids)
              ['build_results', builds, builds.map { |row| row.slice(:success, :proposal_id, :error) }]
            when :adversarial_review
              reviews = proposal_ids.map do |id|
                Legion::Extensions::MindGrowth::Runners::Validator.validate_proposal(proposal_id: id).merge(proposal_id: id)
              end
              ['review_results', reviews, reviews]
            when :integration_sweep
              checks = proposal_ids.each_cons(2).map { |pair| compare_proposals(pair: pair) }
              ['integration_results', checks, checks]
            end
          end

          def execute_concept_exploration
            gaps = Legion::Extensions::MindGrowth::Runners::Proposer.analyze_gaps
            return [gaps] unless gaps[:success]

            policy = settings[:proposals]
            validate_proposals!(proposals: policy)
            gaps[:recommendations].first(policy[:max_proposals]).map do |requirement|
              Legion::Extensions::MindGrowth::Runners::Proposer.propose_concept(
                name:     "lex-#{requirement.to_s.tr('_', '-')}",
                category: Legion::Extensions::MindGrowth::Runners::Orchestrator::REQUIREMENT_CATEGORIES[requirement],
                enrich:   false
              )
            end
          end

          def execute_parallel_build(proposal_ids:)
            return [] if proposal_ids.empty?

            batch = Legion::Extensions::MindGrowth::Runners::Orchestrator.build_autonomous_proposals(proposal_ids: proposal_ids)
            results = batch[:builds] + batch[:held].map do |held|
              { success: false, proposal_id: held[:proposal_id], error: held[:reason] }
            end
            return results if batch[:success] || results.any?

            proposal_ids.map { |id| { success: false, proposal_id: id, error: batch[:error] } }
          end

          def compare_proposals(pair:)
            left, right = pair.map { |id| Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(id) }
            return { success: false, reason: :proposal_not_found, proposal_ids: pair } unless left && right

            Legion::Extensions::MindGrowth::Runners::IntegrationTester.test_cross_extension(extension_a: left.to_h, extension_b: right.to_h)
          end
        end
      end
    end
  end
end
