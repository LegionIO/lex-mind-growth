# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/candidate_review'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # This path consumes a measured discrepancy on an existing revision.
        # It cannot create a missing baseline or revision.
        module Diagnostic
          private

          def diagnose(state:, generate:)
            return state unless state[:success]
            return hold(reason: :invalid_diagnostic) unless diagnostic_scope?(state: state)
            return state.merge(diagnostic_status: :not_failed) unless state[:assessment_status] == :failed

            @context = approved_sources(entries: @selection[:context], directory: 'context')
            return hold(reason: :invalid_context) unless @context

            @target = state[:candidate_id]
            @observation_file = File.join(@root, "observation-#{@target}.json")
            return state.merge(diagnostic_status: :awaiting_measurement) unless File.exist?(@observation_file)

            record = read_record(path: @observation_file)
            evidence = measured_record(record: record, failed: state[:failed_checks])
            return hold(reason: :invalid_observation) unless evidence

            diagnostic_attempt(state: state, evidence: evidence, generate: generate)
          end

          def diagnostic_scope?(state:)
            return false unless @selection.is_a?(Hash) && @selection[:candidate_id] == state[:candidate_id]
            return false unless state[:original_candidate_id] && @limits[:max_revisions] == 1

            editable = @selection[:editable]
            context = @selection[:context]
            return false unless editable.is_a?(Array) && editable.any? && editable.uniq == editable && (editable - @sources.keys).empty?
            return false unless context.is_a?(Array) && context.size.between?(1, @limits[:max_files])
            return false unless context.all? { |entry| manifest_entry?(entry: entry) }

            names = context.map { |entry| entry[:path] }
            names.uniq == names && !names.intersect?(@sources.keys)
          end

          def record_observation(report:, assessment:)
            return unless @target && !@diagnostic && @measurements && assessment[:assessment_status] == :failed

            proof = report[:counterexample]
            observation = normalize_observation(proof: proof, failed: assessment[:failed_checks])
            return unless observation && current_context?

            identity = observation_id(observation: observation)
            record = { case_id: @case_id, candidate_id: @target, counterexample_id: identity,
                       selection_id: digest(value: @selection), observation: observation }.merge(proof.slice(:source, :measured, :evidence_id))
            if File.exist?(@observation_file)
              saved = read_record(path: @observation_file)
              return unless measured_record(record: saved, failed: assessment[:failed_checks]) == observation
            else
              File.open(@observation_file, 'wx', 0o600) { |file| file.write(json_dump(record)) }
              log.info "operation=growth_observation candidate_id=#{@target} counterexample_id=#{identity} criterion=#{observation[:criterion]}"
            end
            identity
          end

          def normalize_observation(proof:, failed:)
            return unless proof in { source: 'trusted_host_control', measured: true, evidence_id: String, criterion: String, control: String }
            return unless failed.map(&:to_s).include?(proof[:criterion]) && proof[:control].match?(/\A[a-z][a-z0-9_]*\z/)
            return unless proof[:evidence_id].match?(/\A[\w.:-]+\z/)
            return unless proof.values_at(:baseline_count, :expected_count, :observed_count).all? { |n| n.is_a?(Integer) && !n.negative? }
            return unless proof[:baseline_count] == proof[:expected_count] && proof[:observed_count] != proof[:expected_count]

            input = proof[:observed_input]
            return unless observation_input?(input: input)

            proof.slice(:criterion, :control, :baseline_count, :expected_count, :observed_count).merge(observed_input: input.sort.to_h)
          end

          def observation_input?(input:)
            input.is_a?(Hash) && input.any? && input.all? do |key, value|
              key.to_s.match?(/\A[a-z][a-z0-9_]*\z/) && (value.nil? || value.is_a?(Integer) || [true, false].include?(value))
            end
          end

          def observation_id(observation:)
            # Replaying the same counterexample under a new timestamp, host
            # version or proposal ID cannot earn a second intervention.
            digest(value: [@case_id, observation])
          end

          def measured_record(record:, failed:)
            return unless record.is_a?(Hash) && record[:case_id] == @case_id && record[:candidate_id] == @target
            return unless record[:selection_id] == digest(value: @selection) && record[:observation].is_a?(Hash)

            proof = record[:observation].merge(record.slice(:source, :measured, :evidence_id))
            observation = normalize_observation(proof: proof, failed: failed)
            observation if observation && record[:counterexample_id] == observation_id(observation: observation)
          end

          def diagnostic_attempt(state:, evidence:, generate:)
            identity = observation_id(observation: evidence)
            artifact = File.join(@root, "intervention-#{identity}.json")
            marker = File.join(@root, "intervention-attempt-#{identity}.json")
            if !generate && @scope[:correction].nil? && !File.exist?(artifact) && !File.exist?(marker)
              return state.merge(diagnostic_status: :ready, counterexample_id: identity)
            end

            @diagnostic = { revision_candidate_id: @target, counterexample_id: identity }
            @basis = @candidate
            @editable = @basis.slice(*@selection[:editable])
            @observation = evidence
            @previous_checks = state[:failed_checks]
            @artifact = artifact
            @marker = marker
            @recovery = false
            unless @scope[:correction].nil?
              denied = prepare_correction
              return denied if denied

              unless generate || File.exist?(@artifact) || File.exist?(@marker)
                reason = @statements ? 'invalid_syntax' : 'ambiguous_edit'
                return state.merge(@diagnostic, correction_status: :ready, diagnostic_status: :held, attempt_reason: reason)
              end
            end

            diagnostic_result(state: state, result: attempt(generate: generate), generate: generate)
          end

          def diagnostic_result(state:, result:, generate:)
            result[:correction_status] = result[:success] ? :proposed : :held if @regions
            # An attempted edit cannot close an independently measured issue.
            # Keep the original citation until a fresh verdict supersedes it.
            if !generate && state[:technical_question] && (result[:success] || result[:reason] == :already_attempted)
              result[:technical_question] = state[:technical_question]
            end
            return assessed(state: result).merge(diagnostic_status: :proposed) if result[:success]

            result.merge(@diagnostic, diagnostic_status: :held, effect: :unassessed, original_candidate_id: state[:original_candidate_id])
          end

          def current_context?
            return true unless @target
            return false unless @restored.all? { |path, checksum| digest(value: read_record(path: path)) == checksum }
            return false unless @context == approved_sources(entries: @selection[:context], directory: 'context')
            return false unless current_correction?
            return true unless @diagnostic

            record = read_record(path: @observation_file)
            @observation == measured_record(record: record, failed: @previous_checks)
          end
        end
      end
    end
  end
end
