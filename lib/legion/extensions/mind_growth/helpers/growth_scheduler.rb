# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'

require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Reconciles a terminally held successor trial against fresh evidence
        # from the three readers. Frees the held trial's slot exactly once by
        # reserving the next eligible distinct weakness in a create-once
        # record. The hold itself is never deleted or modified, registered or
        # closed weaknesses are never re-selected, and a replay, restart or
        # duplicate delivery returns the recorded state instead of starting a
        # new attempt.
        class GrowthScheduler
          include Legion::JSON::Helper
          extend Legion::JSON::Helper
          include Legion::Logging::Helper

          STATE_FILE = 'growth-scheduler.json'
          SCHEMA_VERSION = 1
          RANK_CRITERIA = %i[reproduction jobs harm repair_cost weakness_id].freeze
          FEATURE_SET = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::FEATURE_SET

          def self.reconcile(job:, root:, held:, readers:)
            new(job: job, root: root, held: held, readers: readers).reconcile
          end

          # The reservation identity is a pure function of the recorded hold
          # reference and the reserved weakness, so the dispatch can recompute
          # it from a state file written before the field was recorded.
          def self.reservation_id(reference:, weakness_id:)
            "prep-#{Digest::SHA256.hexdigest(json_dump([reference, weakness_id]))[0, 16]}"
          end

          def initialize(job:, root:, held:, readers:)
            @job = job
            @root = root
            @held = held
            @readers = readers
          end

          def reconcile
            existing = read_state
            return resolve_existing(existing) if existing

            observed = observed_fragments
            ranked = rank_candidates(observed)
            state = build_state(ranked: ranked, candidates: observed)
            return no_eligible(state: state) if ranked.empty?

            written = write_state(state)
            return resolve_existing(read_state) unless written

            log.info "operation=growth_scheduler status=reserved weakness=#{state.dig(:reserved, :id)} " \
                     "rank=#{state.dig(:reserved, :rank)} tie_break=#{state.dig(:reserved, :tie_break)}"
            { success: true, status: :reserved, state: state }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, KeyError, TypeError, ArgumentError,
                 Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :run_growth_scheduler)
            { success: false, status: :held, reason: :scheduler_state_unavailable, error: e.message }
          end

          private

          # A reservation that already exists is the recorded answer. Return
          # it on replay, restart or duplicate delivery; never rewrite it.
          def resolve_existing(state)
            return recorded(state) if state_matches_hold?(state)

            log.warn 'operation=growth_scheduler decision=hold reason=scheduler_state_mismatch'
            { success: false, status: :held, reason: :scheduler_state_mismatch, state: state }
          end

          def recorded(state)
            log.debug "operation=growth_scheduler status=recorded weakness=#{state.dig(:reserved, :id)}"
            { success: true, status: :recorded, state: state }
          end

          def state_matches_hold?(state)
            state[:schema_version] == SCHEMA_VERSION && state[:hold].is_a?(Hash) &&
              state[:hold][:reference] == @held[:reference]
          end

          def no_eligible(state:)
            measured_any = state[:inputs].values.any? { |input| input[:measured] == true }
            reason = if state[:excluded_observed].any? && state[:candidates].zero?
                       :replayed_closed_weakness
                     elsif state[:candidates].zero?
                       measured_any ? :empty_backlog : :missing_evidence
                     else
                       :no_confirmed_unrecovered_weakness
                     end
            log.debug "operation=growth_scheduler status=no_eligible_weakness reason=#{reason} " \
                      "considered=#{state[:candidates]} excluded=#{state[:excluded_observed].size}"
            { success: false, status: :no_eligible_weakness, reason: reason, report: state }
          end

          # Confirmed, unrecovered problems first. Order by strength of
          # reproduction, independent affected jobs, repeated harm, estimated
          # repair cost (unknown cost stays unknown and sorts after known
          # costs), then stable weakness ID.
          def rank_candidates(candidates)
            eligible = candidates.select { |candidate| candidate[:confirmed] == true && candidate[:recovered] == false }
            eligible.sort_by { |candidate| rank_key(candidate) }
          end

          def rank_key(candidate)
            [-candidate[:reproduction], -candidate[:jobs], -candidate[:harm],
             candidate[:cost].nil? ? Float::INFINITY : candidate[:cost], candidate[:id]]
          end

          def observed_fragments
            @observed_fragments ||= begin
              excluded = excluded_identities
              collapse_fragments(all_fragments).reject { |fragment| excluded.include?(fragment[:identity]) }
            end
          end

          def all_fragments
            @all_fragments ||= technical_fragments + workflow_fragments + change_fragments
          end

          def collapse_fragments(fragments)
            merged = {}
            fragments.each do |fragment|
              current = merged[fragment[:identity]]
              merged[fragment[:identity]] = current ? merge_fragments(current, fragment) : fragment
            end

            merged.values
          end

          # One duplicate report of the same weakness must not inflate a
          # metric. Readers union; each metric takes the strongest single
          # observation.
          def merge_fragments(current, fragment)
            {
              identity:     current[:identity],
              id:           current[:id],
              label:        current[:label],
              confirmed:    current[:confirmed] || fragment[:confirmed],
              recovered:    current[:recovered] && fragment[:recovered],
              reproduction: [current[:reproduction], fragment[:reproduction]].max,
              jobs:         [current[:jobs], fragment[:jobs]].max,
              harm:         [current[:harm], fragment[:harm]].max,
              cost:         nil,
              readers:      (current[:readers] + fragment[:readers]).uniq,
              evidence:     current[:evidence].merge(fragment[:evidence])
            }
          end

          def technical_fragments
            result = @readers[:review_outcomes]
            return [] unless result.is_a?(Hash)

            checks = Array(result[:checks]).filter_map do |row|
              operation_fragment(reader: :review_outcomes, row: row, recovered: false, confirmed: true,
                                 reproduction: row[:failures], jobs: Array(row[:evidence_ids]).uniq.size,
                                 harm: row[:failures])
            end
            recoveries = Array(result[:recoveries]).filter_map do |row|
              operation_fragment(reader: :review_outcomes, row: row, recovered: true, confirmed: true,
                                 reproduction: row[:failures], jobs: Array(row[:evidence_ids]).uniq.size,
                                 harm: row[:failures])
            end

            checks + recoveries
          end

          def workflow_fragments
            result = @readers[:review_workflow]
            return [] unless result.is_a?(Hash)

            checks = Array(result[:checks]).filter_map do |row|
              operation_fragment(reader: :review_workflow, row: row, recovered: false, confirmed: true,
                                 reproduction: row[:failures], jobs: Array(row[:task_ids]).uniq.size,
                                 harm: row[:failures])
            end
            recoveries = Array(result[:recoveries]).filter_map do |row|
              operation_fragment(reader: :review_workflow, row: row, recovered: true, confirmed: true,
                                 reproduction: row[:failures], jobs: Array(row[:task_ids]).uniq.size,
                                 harm: row[:failures])
            end

            checks + recoveries
          end

          def change_fragments
            result = @readers[:review_changes]
            return [] unless result.is_a?(Hash)

            checks = Array(result[:checks]).filter_map { |row| change_fragment(row: row, recovered: false) }
            history = Array(result[:historical_checks]).filter_map { |row| change_fragment(row: row, recovered: true) }

            checks + history
          end

          # An open issue alone is a lead, not a confirmed weakness. A
          # historical episode passed on a later commit is a recovery.
          def change_fragment(row:, recovered:)
            return unless row.is_a?(Hash)

            repository = row[:repository]
            number = row[:number]
            return unless repository.is_a?(String) && !repository.empty? && number.is_a?(Integer) && number.positive?

            if recovered
              episodes = Array(row[:episodes])
              reproduction = episodes.size
              harm = episodes.sum { |episode| episode.is_a?(Hash) ? episode[:failures].to_i : 0 }
              confirmed = true
            else
              failed = row.dig(:checks, :failed)
              return unless failed.is_a?(Integer) && failed.positive?

              confirmed = row[:verified] == true
              reproduction = failed
              harm = failed
            end
            return if reproduction.zero?

            identity = ['change', repository, number]
            {
              identity:     identity,
              id:           weakness_id(identity),
              label:        "#{repository}##{number}",
              confirmed:    confirmed,
              recovered:    recovered,
              reproduction: reproduction,
              jobs:         1,
              harm:         harm,
              cost:         nil,
              readers:      [:review_changes],
              evidence:     { review_changes: row }
            }
          end

          def operation_fragment(reader:, row:, recovered:, confirmed:, reproduction:, jobs:, harm:)
            return unless row.is_a?(Hash) && reproduction.is_a?(Integer) && reproduction.positive?

            runner_class = row[:runner_class]
            function = row[:function]
            repository = row[:repository]
            return unless runner_class.is_a?(String) && !runner_class.empty? && function.is_a?(String) && !function.empty?

            owner = runner_class.delete_prefix('::')
            identity = ['operation', owner, function, repository.to_s]
            label = repository.to_s.empty? ? "#{owner}##{function}" : "#{owner}##{function} (#{repository})"
            {
              identity:     identity,
              id:           weakness_id(identity),
              label:        label,
              confirmed:    confirmed,
              recovered:    recovered,
              reproduction: reproduction,
              jobs:         jobs,
              harm:         harm,
              cost:         nil,
              readers:      [reader],
              evidence:     { reader => row }
            }
          end

          # Registered features of the enrolled feature set, plus the closed
          # trial's own target, are covered by existing contracts. They never
          # qualify as a distinct eligible weakness. A fragment of the same
          # owner#method observed from the enrolled repository is the same
          # operation and stays excluded; a fragment from a different
          # repository is a genuinely new failure identity and remains
          # admissible, while the closed episode's own observed forms stay
          # blocked.
          def excluded_identities
            repo = enrolled_repository
            identities = registered_features.values.flat_map do |feature|
              operation_exclusion_forms(feature[:owner], feature[:method], repo)
            end
            closed = closed_identity
            identities.concat(operation_exclusion_forms(closed[:owner], closed[:method], repo)) if closed
            identities
          end

          def operation_exclusion_forms(owner, method, repo)
            forms = [['operation', owner, method, '']]
            forms << ['operation', owner, method, repo] if repo
            forms
          end

          # The closed episode is the observed fragment of the closed target:
          # its exact forms (unmeasured + enrolled repository) stay blocked,
          # and its evidence is recorded distinct from the broader operation.
          def closed_identity
            path = @job.dig(:local_verification, :request, :path)
            return nil unless path.is_a?(String)

            feature = registered_features.values.find { |entry| entry[:path] == path }
            return nil unless feature

            forms = operation_exclusion_forms(feature[:owner], feature[:method], enrolled_repository)
            episodes = all_fragments.select { |fragment| forms.include?(fragment[:identity]) }
            { owner: feature[:owner], method: feature[:method], path: path,
              repositories: episodes.map { |fragment| fragment[:identity][3] }.uniq,
              evidence: episodes.flat_map { |fragment| fragment[:evidence].values }.compact }
          end

          def enrolled_repository
            repository = @job.dig(:canary, :repository)
            repository.is_a?(String) && !repository.empty? ? repository : nil
          end

          def registered_features
            Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: resolved_feature_set)
          end

          # Derive the feature set from the contract package matching the
          # job's trial_id. A registered package directory carries its own
          # manifest with a feature_set field; the v1 constant is the
          # fallback when no package directory matches the trial_id.
          def resolved_feature_set
            trial_id = @job.dig(:local_verification, :request, :trial_id)
            return FEATURE_SET unless trial_id.is_a?(String) && !trial_id.empty?

            controls = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::CONTROLS
            manifest_path = File.join(controls, trial_id, 'manifest.json')
            return FEATURE_SET unless File.file?(manifest_path)

            manifest = json_load(File.binread(manifest_path))
            manifest.fetch(:feature_set) { FEATURE_SET }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, KeyError => e
            handle_exception(e, level: :warn, operation: :resolve_feature_set)
            FEATURE_SET
          end

          def weakness_id(identity)
            Digest::SHA256.hexdigest(json_dump(identity))[0, 16]
          end

          def build_state(ranked:, candidates:)
            { schema_version:    SCHEMA_VERSION,
              hold:              { reason: @held[:reason], reference: @held[:reference] },
              closed_identity:   closed_identity,
              inputs:            reader_inputs,
              candidates:        candidates.size,
              excluded_observed: excluded_from_observed,
              reserved:          reserved_block(ranked),
              reserved_at:       Time.now.to_i }
          end

          def reserved_block(ranked)
            return nil if ranked.empty?

            selected = ranked.first
            reservation_id = GrowthScheduler.reservation_id(reference: @held[:reference], weakness_id: selected[:id])
            { id: selected[:id], label: selected[:label], contract: :preparation, weakness: selected, rank: 1,
              reservation_id: reservation_id, parent: @held[:reference], workspace: @root,
              tie_break: tie_break(ranked), missing_values: missing_values(ranked),
              alternatives: ranked[1, 2].map do |other|
                { id: other[:id], label: other[:label], readers: other[:readers],
                  awaiting_preparation: { reason: :reserved_slot_occupied, blocked_by: selected[:id] } }
              end }
          end

          # Weaknesses that were observed but belong to a closed or registered
          # contract stay visible as replays, never as new attempts.
          def excluded_from_observed
            excluded = excluded_identities
            all_fragments.filter_map do |fragment|
              next unless excluded.include?(fragment[:identity])

              { id: fragment[:id], label: fragment[:label], readers: fragment[:readers] }
            end
          end

          def tie_break(ranked)
            return nil if ranked.size < 2

            first, second = ranked.first(2)
            RANK_CRITERIA.each do |criterion|
              return criterion unless criterion_value(criterion, first) == criterion_value(criterion, second)
            end

            nil
          end

          def criterion_value(criterion, candidate)
            case criterion
            when :repair_cost then candidate[:cost]
            when :weakness_id then candidate[:id]
            else candidate[criterion]
            end
          end

          def missing_values(ranked)
            ranked.all? { |candidate| candidate[:cost].nil? } ? %i[repair_cost] : []
          end

          def reader_inputs
            { review_outcomes: reader_input(:review_outcomes),
              review_workflow: reader_input(:review_workflow),
              review_changes:  reader_input(:review_changes) }
          end

          def reader_input(reader)
            result = @readers[reader]
            return { measured: false, reason: :unavailable, checks: 0 } unless result.is_a?(Hash)

            { measured: result[:measured] == true, reason: result[:reason], checks: Array(result[:checks]).size }
          end

          def read_state
            path = File.join(@root, STATE_FILE)
            return unless File.file?(path) && File.realpath(path) == path

            value = json_load(File.binread(path))
            raise ArgumentError, 'growth scheduler state must be a hash' unless value.is_a?(Hash)

            value
          end

          def write_state(state)
            path = File.join(@root, STATE_FILE)
            return false if File.exist?(path)

            File.open(path, 'wx', 0o600) { |file| file.write(json_dump(state)) }
            true
          rescue Errno::EEXIST => e
            handle_exception(e, level: :warn, operation: :write_growth_scheduler)
            false
          end
        end
      end
    end
  end
end
