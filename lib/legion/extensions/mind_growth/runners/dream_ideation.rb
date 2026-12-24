# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/runners/proposer'
require 'legion/extensions/mind_growth/runners/monitor'
require 'legion/extensions/mind_growth/runners/orchestrator'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module DreamIdeation
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::MindGrowth::Helpers::Validation

          extend self

          def generate_dream_proposals(existing_extensions: nil, max_proposals: nil, **)
            dream = settings[:dream_ideation]
            validate_dream!(dream: dream)
            max_proposals = dream[:max_proposals] if max_proposals.nil?
            gap_result = Legion::Extensions::MindGrowth::Runners::Proposer.analyze_gaps(existing_extensions: existing_extensions)
            unless gap_result[:success]
              log.warn "operation=generate_dream_proposals status=failed reason=#{gap_result[:error] || :gap_analysis_failed}"
              return { success: false, error: :gap_analysis_failed }
            end

            recommendations = gap_result[:recommendations] || []
            proposals       = []

            recommendations.first(max_proposals).each do |rec|
              name   = rec.is_a?(Hash) ? rec[:name] : rec.to_s
              result = Legion::Extensions::MindGrowth::Runners::Proposer.propose_concept(
                name:        "lex-dream-#{name.to_s.downcase.gsub(/[^a-z0-9]/, '-')}",
                description: "Dream-originated proposal for #{name} cognitive capability",
                enrich:      false
              )
              next unless result[:success]

              proposal_id = result[:proposal][:id]
              proposal    = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
              proposal.origin = :dream

              # Apply novelty bonus to the proposal's scores for dream-originated concepts
              apply_novelty_bonus(proposal: proposal, bonus: dream[:novelty_bonus])

              Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
              proposals << proposal.to_h
            end

            log.debug { "operation=generate_dream_proposals gaps=#{recommendations.size} limit=#{max_proposals} proposed=#{proposals.size}" }
            { success: true, proposals: proposals, count: proposals.size,
              gaps_analyzed: recommendations.size }
          end

          def dream_agenda_items(existing_extensions: nil, technical_only: false, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            growth = settings
            return { success: true, items: [], recoveries: [], count: 0, reason: :disabled } unless growth[:enabled] == true

            dream = growth[:dream_ideation]
            validate_dream!(dream: dream)
            if technical_only
              return { success: false, reason: :conflicting_inputs, items: [], recoveries: [], count: 0 } unless existing_extensions.nil?

              return technical_agenda(dream: dream)
            end

            validate_proposals!(proposals: growth[:proposals])
            analysis = Legion::Extensions::MindGrowth::Runners::Proposer.analyze_gaps(existing_extensions: existing_extensions)
            unless analysis[:success]
              log.warn "operation=dream_agenda_items status=failed reason=#{analysis[:error] || :gap_analysis_failed}"
              return { success: false, error: :gap_analysis_failed }
            end

            # An explicit inventory is a self-contained assessment. Do not mix
            # a simulation or another installation's inventory with local work.
            review = existing_extensions.nil? ? observed_agenda(dream: dream) : { items: [], recoveries: [] }
            items = review.fetch(:items)
            checks = items.size
            items.concat(inventory_items(analysis: analysis, targets: growth[:proposals][:target_distribution], dream: dream))
            items.select! { |item| item[:weight].positive? }
            reason = if items.any?
                       :architectural_gap
                     elsif review[:recoveries].any?
                       :verified_recovery
                     elsif analysis[:inventory_source] == :unavailable
                       :inventory_unavailable
                     elsif analysis[:models].any? { |model| model[:unverified]&.any? }
                       :unverified_operations
                     else
                       :no_measured_gap
                     end
            log.debug do
              elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
              gaps = items.map { |item| item[:content][:gap_name] }
              "operation=dream_agenda_items models=#{analysis[:models].size} checks=#{checks} items=#{items.size} " \
                "reason=#{reason} categories=#{gaps.join(',')} duration_ms=#{elapsed.round(2)}"
            end
            { success: true, items: items, count: items.size, recoveries: review[:recoveries], reason: reason }
          end

          def enrich_from_dream_context(proposal_id:, dream_context: {}, **)
            proposal = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
            unless proposal
              log.debug { "operation=enrich_from_dream_context proposal_id=#{proposal_id} decision=skip reason=not_found" }
              return { success: false, error: :not_found }
            end

            if dream_context && !dream_context.empty?
              existing  = proposal.rationale.to_s
              additions = dream_context.map { |k, v| "#{k}: #{v}" }.join('; ')
              new_rationale = existing.empty? ? additions : "#{existing}. Dream context: #{additions}"
              proposal.rationale = new_rationale
              Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
              log.debug { "operation=enrich_from_dream_context proposal_id=#{proposal_id} fields=#{dream_context.size}" }
              { success: true, proposal_id: proposal_id, enriched: true }
            else
              log.debug { "operation=enrich_from_dream_context proposal_id=#{proposal_id} decision=skip reason=no_context" }
              { success: true, proposal_id: proposal_id, enriched: false }
            end
          end

          private

          def validate_dream!(dream:)
            unless dream.is_a?(Hash) && dream[:max_proposals].is_a?(Integer) && dream[:max_proposals] >= 0
              raise ArgumentError, 'dream_ideation.max_proposals must be a nonnegative integer'
            end
            raise ArgumentError, 'dream_ideation.novelty_bonus must be in 0..1' unless unit?(value: dream[:novelty_bonus])
            return if unit?(value: dream[:min_agenda_weight]) && unit?(value: dream[:max_agenda_weight]) &&
                      dream[:min_agenda_weight] <= dream[:max_agenda_weight]

            raise ArgumentError, 'dream_ideation requires 0 <= min_agenda_weight <= max_agenda_weight <= 1'
          end

          def apply_novelty_bonus(proposal:, bonus:)
            current_novelty = proposal.scores[:novelty] || 0.0
            boosted = (current_novelty + bonus).clamp(0.0, 1.0).round(3)
            proposal.scores[:novelty] = boosted
          end

          def technical_agenda(dream:)
            review = Legion::Extensions::MindGrowth::Runners::Monitor.review_outcomes
            items = review.fetch(:checks).map { |check| technical_item(check: check, dream: dream) }
            items.select! { |item| item[:weight].positive? }
            review.slice(:success, :measured, :reason, :recoveries).merge(items: items, count: items.size)
          end

          # Only the full dream reads workflow reports. A synchronous GAIA
          # decision keeps using the local technical receipts above.
          def observed_agenda(dream:)
            review = operational_agenda(dream: dream)
            # Imagination removes previously reviewed signatures before it
            # applies its own agenda limit. A display page would starve later checks.
            changes = Legion::Extensions::MindGrowth::Runners::Monitor.review_changes(
              limit: settings[:technical_review][:history_limit], independent_only: true
            )
            items = review.fetch(:items)
            changes.fetch(:checks).each do |row|
              # One failed check may also be cited in a Synapse prediction.
              # Attach it to that question instead of counting the job twice.
              route = items.find do |item|
                source = item.dig(:content, :evidence)
                item.dig(:content, :model) == :workflow_execution && source[:repository] == row[:repository] &&
                  source[:relationship_id] == row[:relationship_id] && source[:task_ids].include?(row[:task_id])
              end
              if route
                attach_change(content: route.fetch(:content), row: row)
              else
                items << change_item(row: row, dream: dream)
              end
            end
            changes.fetch(:historical_checks).each { |row| items << history_item(row: row, dream: dream, research: changes[:research]) }
            review
          end

          def attach_change(content:, row:)
            evidence = content.fetch(:evidence)
            (evidence[:changes] ||= []) << row.slice(:number, :evidence_id, :head_sha)
            advice = row[:recurring_checks]
            return unless advice && (advice[:task_ids] - evidence[:task_ids]).empty?

            evidence[:recurring_checks] = advice
            content[:question] = recurring_question(advice: advice)
          end

          # External labels stay in the receipt. The question can distinguish
          # jobs with the same result without turning their text into instructions.
          def check_subject(check:, **)
            kind = case check[:check_name]
                   when %r{\A(?:ci / )?RuboCop\z}i then 'Ruby lint check'
                   when %r{\A(?:ci / )?RSpec(?: \(Ruby \d{1,2}\.\d{1,2}\))?\z}i then 'Ruby test suite'
                   when %r{\A(?:version-changelog / )?Version Bump Check\z}i then 'version check'
                   else 'required check'
                   end
            id = Digest::SHA256.hexdigest(json_dump(check.values_at(:workflow_id, :check_name)))[0, 12]
            "#{kind} #{id}"
          end

          def recurring_question(advice:)
            checks = advice.fetch(:checks)
            subject = checks.map { |check| check_subject(check: check) }.join(', ')
            if checks.all? { |check| check[:conclusion] == 'TIMED_OUT' }
              return "Which step exceeded its time limit for #{subject} on each pull request head, and can it finish in time on the next change?"
            end

            "What minimal test can reproduce the failure of #{subject} on each pull request head, and does it pass on the next independent change?"
          end

          def operational_agenda(dream:)
            local = technical_agenda(dream: dream)
            workflow = Legion::Extensions::MindGrowth::Runners::Monitor.review_workflow(independent_only: true)
            return local unless workflow[:measured]

            # Prefer the confirmed route over a duplicate generic observation.
            affected = workflow[:checks].map { |row| operation_key(row: row) }
            recovered = workflow[:recoveries].map { |row| operation_key(row: row) }
            items = local[:items].reject { |item| affected.include?(operation_key(row: item.dig(:content, :evidence))) }
            # A standalone invocation can complete while a route to the same
            # operation is still broken. Only a correlated delivery settles it.
            reviewed = affected + recovered
            closed = local[:recoveries].reject { |row| reviewed.include?(operation_key(row: row)) }
            items.concat(workflow[:checks].map { |row| workflow_item(row: row, dream: dream) })
            closed.concat(workflow[:recoveries].map { |row| workflow_recovery(row: row, another_open: affected.include?(operation_key(row: row))) })
            { items: items, recoveries: closed }
          end

          def operation_key(row:)
            [row[:runner_class].delete_prefix('::'), row[:function], row[:repository]]
          end

          def change_item(row:, dream:)
            label = "#{row[:repository]}##{row[:number]}"
            if row[:kind] == 'open_issue'
              description = "Open issue #{label} reports #{row[:title].inspect}. No failing check has been verified."
              question = "Which smallest reproducible case would confirm or disprove the report in #{label}?"
            else
              description = "Required checks for #{label} recorded #{row[:checks][:failed]} failures on pull request head #{row[:head_sha]}."
              question = "What would reproduce the failed checks for #{label}, and does a later independent run pass them?"
              question = recurring_question(advice: row[:recurring_checks]) if row[:recurring_checks]
            end
            evidence = row.slice(:repository, :number, :kind, :source_id, :evidence_id, :revision, :head_sha, :verified, :checks)
            # A replay with a new Tasker ID represents the same source observation.
            evidence[:recurring_checks] = row[:recurring_checks].except(:task_ids) if row[:recurring_checks]
            content = { gap_name: label, model: :repository_change, description: description, question: question, evidence: evidence }
            { type: :architectural_gap, content: content, weight: row[:verified] ? dream[:max_agenda_weight] : dream[:min_agenda_weight] }
          end

          def history_item(row:, dream:, research:)
            label = "#{row[:repository]}##{row[:number]}"
            count = row[:episodes].size
            checks = count == 1 ? 'one required check' : "#{count} required checks"
            content = {
              model: :repository_history, gap_name: label, evidence: row.except(:origin_status),
              description: "Earlier in #{label}, #{checks} failed. Each passed on a later commit.",
              question: "Which regression test would catch the earlier failure in #{label} and pass on the first recovery?"
            }
            attach_research(content: content, research: research) if research && research.dig(:sample, :evidence_id) == row[:evidence_id]
            frequency = row[:episodes].map { |record| record[:failures] }.max.fdiv(row[:examined])
            { type: :architectural_gap, content: content, weight: agenda_weight(deficit: frequency, dream: dream) }
          end

          # A new comparison can inform the existing question once. Replayed
          # task and signal IDs must not manufacture new journal signatures.
          def attach_research(content:, research:)
            sample = research.fetch(:sample)
            other = research.fetch(:comparison)
            content[:evidence] = content[:evidence].merge(comparison: other.except(:parent_id, :task_id))
            content[:description] = "One required check failed on #{sample[:failures]} commits in #{content[:gap_name]} and " \
                                    "#{other[:failures]} commits in ##{other[:number]} in the same workflow. Both later passed."
            subject = check_subject(check: research.fetch(:check))
            content[:question] = "For #{content[:gap_name]}, compare #{sample[:failed_revision][0, 8]} with #{sample[:recovered_revision][0, 8]}. " \
                                 "Would the failure of #{subject} recur under fixed tests and policy, or did the checks change?"
          end

          def workflow_item(row:, dream:)
            return repository_item(row: row, dream: dream) if row[:repository]

            target = "#{row[:runner_class]}##{row[:function]}"
            question = if row[:challenge_outcome] == 'correct'
                         "The next delivery failed as predicted. Which precondition should be checked before retrying #{target}?"
                       elsif row[:challenge_id]
                         "Does the next independent delivery to #{target} confirm the proposal's prediction of another failure?"
                       elsif row[:proposal_id]
                         "What evidence from the next delivery to #{target} would test the workflow proposal?"
                       else
                         "What changed on the route to #{target}, and which successful delivery would confirm recovery?"
                       end
            count = row[:failures]
            # An open episode has no verified recovery. Repeated reads of the
            # same failures must keep their identity across review jobs.
            content = {
              gap_name:    target,
              model:       :workflow_execution,
              coverage:    0.0,
              description: "The route to #{target} has #{count} failed #{count == 1 ? 'delivery' : 'deliveries'} without a confirmed recovery.",
              question:    question,
              evidence:    row.except(:review_task_id, :latest_at)
            }
            { type: :architectural_gap, content: content, weight: agenda_weight(deficit: 1.0, dream: dream) }
          end

          def repository_item(row:, dream:)
            repository = row[:repository]
            description = "Required checks failed for #{row[:failures]} independently measured changes in #{repository}."
            description << ' The next change also failed as predicted.' if row[:challenge_outcome] == 'correct'
            content = {
              gap_name: repository, model: :workflow_execution, coverage: 0.0,
              description: description, evidence: row.except(:review_task_id, :latest_at, :origin_status),
              question: "Which checks failed in common, and will the next independent change in #{repository} pass them?"
            }
            { type: :architectural_gap, content: content, weight: agenda_weight(deficit: 1.0, dream: dream) }
          end

          def workflow_recovery(row:, another_open:)
            target = "#{row[:runner_class]}##{row[:function]}"
            receipt = [:workflow_execution, row[:relationship_id], row[:synapse_id], target, row[:recovery_id]]
            receipt << row[:repository] if row[:repository]
            count = row[:failures]
            description = "A later delivery to #{target} completed on the same route after #{count} failed #{count == 1 ? 'attempt' : 'attempts'}."
            if row[:repository]
              description = "A later change in #{row[:repository]} passed its required checks after #{count} failures. " \
                            'This leaves the causes of the earlier failures unresolved.'
            end
            case row[:challenge_outcome]
            when 'incorrect' then description << ' The next independent delivery disproved the prediction of another failure.'
            when 'correct' then description << ' The predicted failure occurred before the route recovered.'
            end
            description << ' A separate route to this operation still needs a recovery check.' if another_open
            row.except(:review_task_id, :latest_at).merge(
              recovery_id:      Digest::SHA256.hexdigest(json_dump(receipt)),
              recovery_task_id: row[:recovery_id],
              description:      description
            )
          end

          def technical_item(check:, dream:)
            target = "#{check[:runner_class]}##{check[:function]}"
            failures = check[:failures]
            content = {
              gap_name:    target,
              model:       :technical_execution,
              coverage:    check[:coverage],
              description: "The last #{failures} tracked #{failures == 1 ? 'call' : 'calls'} to #{target} failed.",
              question:    "What changed before #{target} failed, and which result would demonstrate recovery?",
              evidence:    check.slice(:runner_class, :function, :attempts, :failures, :evidence_ids)
            }
            { type: :architectural_gap, content: content, weight: agenda_weight(deficit: 1.0 - check[:coverage], dream: dream) }
          end

          def inventory_items(analysis:, targets:, dream:)
            models = analysis.fetch(:models)
            missing = models.flat_map { |model| model.fetch(:missing) }.uniq
            return [] if missing.empty?

            categories = Legion::Extensions::MindGrowth::Runners::Orchestrator::REQUIREMENT_CATEGORIES
            measured = models.flat_map do |model|
              requirements = Legion::Extensions::MindGrowth::Helpers::CognitiveModels::MODELS.fetch(model[:model])[:required]
              requirements - Array(model[:unverified])
            end
            total = targets.values.sum
            measured.uniq.group_by { |name| categories.fetch(name) }.filter_map do |category, required|
              absent = required & missing
              next if absent.empty?

              target = targets.fetch(category).fdiv(total)
              coverage = (1.0 - absent.size.fdiv(required.size)).round(3)
              next unless coverage < target

              content = {
                gap_name:    category,
                model:       :target_distribution,
                coverage:    coverage,
                missing:     absent,
                description: "The #{category} inventory lists #{required.size - absent.size} of #{required.size} expected capabilities.",
                question:    "Which registered operations, if any, cover #{absent.join(', ')}?",
                evidence:    { inventory_source: analysis[:inventory_source], required: required }
              }
              { type: :architectural_gap, content: content, weight: agenda_weight(deficit: (target - coverage).fdiv(target), dream: dream) }
            end
          end

          def agenda_weight(deficit:, dream:)
            (deficit * dream[:max_agenda_weight]).clamp(dream[:min_agenda_weight], dream[:max_agenda_weight]).round(3)
          end
        end
      end
    end
  end
end
