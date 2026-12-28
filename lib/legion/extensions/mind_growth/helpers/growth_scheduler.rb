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
        #
        # A weakness no registered feature set covers is unsupported: the
        # framework cannot enroll it, so it is recorded as awaiting
        # preparation with the reason, and the slot yields to the next
        # enrollable weakness. A state file written before the yield may
        # pin the slot on such a weakness; the scheduler progresses it
        # exactly once, marked by the recorded awaiting_preparation. The
        # three readers are recorded separately: an unavailable reader
        # (not connected, no data source) is a different fact from a
        # connected reader that measured an empty backlog.
        class GrowthScheduler
          include Legion::JSON::Helper
          extend Legion::JSON::Helper
          include Legion::Logging::Helper

          STATE_FILE = 'growth-scheduler.json'
          SCHEMA_VERSION = 1
          RANK_CRITERIA = %i[reproduction jobs harm repair_cost weakness_id].freeze
          FEATURE_SET = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::FEATURE_SET

          # A reader result carrying one of these reasons could not be
          # connected, or its data source is inactive: it is UNAVAILABLE.
          # Any other unmeasured result is a connected reader that measured
          # an empty backlog.
          UNAVAILABLE_REASONS = %i[unavailable disabled learning_unavailable synapse_unavailable
                                   eval_unavailable tenant_mismatch inactive_relationship
                                   invalid_report].freeze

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
            return no_eligible(state: state, ranked: ranked) if ranked.empty? || state[:reserved].nil?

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
          # it on replay, restart or duplicate delivery — unless the reserved
          # weakness is unsupported and the state predates the yield logic,
          # in which case the scheduler progresses it exactly once.
          def resolve_existing(state)
            unless state_matches_hold?(state)
              log.warn 'operation=growth_scheduler decision=hold reason=scheduler_state_mismatch'
              return { success: false, status: :held, reason: :scheduler_state_mismatch, state: state }
            end

            return progress_unsupported_reservation(state) if unsupported_reservation?(state)

            recorded(state)
          end

          def recorded(state)
            log.debug "operation=growth_scheduler status=recorded weakness=#{state.dig(:reserved, :id)}"
            { success: true, status: :recorded, state: state }
          end

          def state_matches_hold?(state)
            state[:schema_version] == SCHEMA_VERSION && state[:hold].is_a?(Hash) &&
              state[:hold][:reference] == @held[:reference]
          end

          # A pre-yield state file may pin the slot on a reserved weakness
          # no registered feature set covers. The scheduler progresses that
          # recorded reservation exactly once: the reason the item is
          # awaiting preparation is recorded and the slot yields to ready
          # work when there is any. The recorded awaiting_preparation marks
          # the state as progressed; replays return it unchanged.
          def unsupported_reservation?(state)
            reserved = state[:reserved]
            return false unless reserved.is_a?(Hash) && !reserved.key?(:awaiting_preparation)

            weakness = reserved[:weakness]
            weakness.is_a?(Hash) && !contract_covered?(weakness)
          end

          def progress_unsupported_reservation(state)
            observed = observed_fragments
            ranked = rank_candidates(observed)
            yielded = ranked.any? { |candidate| contract_covered?(candidate) }

            progressed = if yielded
                           build_state(ranked: ranked, candidates: observed)
                         else
                           weakness = state.dig(:reserved, :weakness)
                           rank = state.dig(:reserved, :rank) || 1
                           record = awaiting_record(weakness, rank: rank)
                           state.merge(reserved: state[:reserved].merge(awaiting_preparation: [record]),
                                       inputs:   reader_inputs)
                         end

            return { success: false, status: :held, reason: :scheduler_state_unavailable, state: state } unless write_progressed_state(progressed)

            log.info "operation=growth_scheduler status=progressed weakness=#{progressed.dig(:reserved, :id)} " \
                     "yielded=#{yielded ? 'ready_work' : 'none'}"
            { success: true, status: :progressed, state: progressed }
          end

          def no_eligible(state:, ranked:)
            measured_all = state[:inputs].values.all? { |input| input[:measured] == true }
            reason = if state[:excluded_observed].any? && state[:candidates].zero?
                       :replayed_closed_weakness
                     elsif state[:candidates].zero?
                       measured_all ? :empty_backlog : :missing_evidence
                     elsif ranked.empty?
                       :no_confirmed_unrecovered_weakness
                     else
                       :no_eligible_enrollable_weakness
                     end
            awaiting = awaiting_records(ranked, nil)
            log.debug "operation=growth_scheduler status=no_eligible_weakness reason=#{reason} " \
                      "considered=#{state[:candidates]} excluded=#{state[:excluded_observed].size} " \
                      "awaiting=#{awaiting.size}"
            result = { success: false, status: :no_eligible_weakness, reason: reason, report: state }
            result[:awaiting_preparation] = awaiting unless awaiting.empty?
            result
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

          # A weakness is enrollable only when some registered feature set
          # covers its owner#method — the framework can stage and contract
          # a registered source path, never an unregistered one.
          def contract_covered?(candidate)
            identity = candidate[:identity]
            return false unless identity.is_a?(Array) && identity[0] == 'operation'

            contract_coverage.include?([identity[1], identity[2]])
          end

          def contract_coverage
            @contract_coverage ||= Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::FEATURES
                                   .values.flat_map { |features| features.values.map { |f| [f[:owner], f[:method]] } }
          end

          def unsupported_reason(candidate)
            identity = candidate[:identity]
            repo = identity.is_a?(Array) ? identity[3] : nil
            if repo.is_a?(String) && !repo.empty? && repo != enrolled_repository
              :cross_gem_target_not_enrollable
            else
              :no_contract_for_reserved_weakness
            end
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

            selected_index = ranked.index { |candidate| contract_covered?(candidate) }
            return nil if selected_index.nil?

            selected = ranked[selected_index]
            reservation_id = GrowthScheduler.reservation_id(reference: @held[:reference], weakness_id: selected[:id])
            block = { id: selected[:id], label: selected[:label], contract: :preparation, weakness: selected,
                      rank: selected_index + 1,
                      reservation_id: reservation_id, parent: @held[:reference], workspace: @root,
                      tie_break: tie_break(ranked), missing_values: missing_values(ranked),
                      alternatives: alternatives_for(ranked, selected_index, selected) }
            awaiting = awaiting_records(ranked, selected_index)
            block[:awaiting_preparation] = awaiting unless awaiting.empty?
            block
          end

          def alternatives_for(ranked, selected_index, selected)
            alternatives = []
            ranked.each_with_index do |candidate, index|
              next if index == selected_index
              next unless contract_covered?(candidate)
              break if alternatives.size == 2

              alternatives << { id: candidate[:id], label: candidate[:label], readers: candidate[:readers],
                                awaiting_preparation: { reason: :reserved_slot_occupied, blocked_by: selected[:id] } }
            end
            alternatives
          end

          def awaiting_records(ranked, selected_index)
            ranked.each_with_index.filter_map do |candidate, index|
              next if index == selected_index
              next if contract_covered?(candidate)

              awaiting_record(candidate, rank: index + 1)
            end
          end

          def awaiting_record(candidate, rank:)
            { id: candidate[:id], label: candidate[:label], readers: candidate[:readers], rank: rank,
              awaiting_preparation: { reason: unsupported_reason(candidate) } }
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
            return { measured: false, status: :unavailable, reason: :unavailable, checks: 0 } unless result.is_a?(Hash)

            measured = result[:measured] == true
            reason = result[:reason]
            status = if measured
                       :measured
                     elsif UNAVAILABLE_REASONS.include?(reason)
                       :unavailable
                     else
                       :measured_empty
                     end
            { measured: measured, status: status, reason: reason, checks: Array(result[:checks]).size }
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

          def write_progressed_state(state)
            path = File.join(@root, STATE_FILE)
            File.open(path, 'w', 0o600) { |file| file.write(json_dump(state)) }
            true
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :write_growth_scheduler_progression)
            false
          end
        end
      end
    end
  end
end
