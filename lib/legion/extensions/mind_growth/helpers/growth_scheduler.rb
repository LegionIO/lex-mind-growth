# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'

require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'
require 'legion/extensions/mind_growth/helpers/change_operation'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # The original trial's hold stays immutable. Its scheduler owns one
        # reservation at a time and records why each yielded. Closed work
        # never reopens; holds and preparation gaps last only while their
        # producer reports them. A different ranking alone cannot preempt
        # an occupied slot.
        class GrowthScheduler
          include Legion::JSON::Helper
          extend Legion::JSON::Helper
          include Legion::Logging::Helper

          STATE_FILE = 'growth-scheduler.json'
          SCHEMA_VERSION = 1
          RANK_CRITERIA = %i[reproduction jobs harm repair_cost weakness_id].freeze
          FEATURE_SET = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::FEATURE_SET
          DISPOSITIONS = %i[closed held awaiting_preparation].freeze

          # Reader failures are not measurements of an empty backlog. Unknown
          # unmeasured reasons fail closed too; only known empty observations
          # establish that a connected reader completed its read.
          EMPTY_REASONS = %i[insufficient_evidence observed].freeze
          AVAILABLE_STATUSES = %i[measured measured_empty].freeze
          UNAVAILABLE_REASONS = %i[unavailable disabled learning_unavailable synapse_unavailable
                                   eval_unavailable tenant_mismatch inactive_relationship invalid_report
                                   storage_error invalid_history conflicting_outcomes data_unavailable
                                   task_results_unavailable invalid_scope].freeze

          def self.reconcile(job:, root:, held:, readers:, dispositions: {}, registered_ids: nil, operation_targets: [])
            new(job: job, root: root, held: held, readers: readers, dispositions: dispositions,
                registered_ids: registered_ids, operation_targets: operation_targets).reconcile
          end

          # Preparation uses the same ranking and exclusion rules as dispatch.
          # Reading observations does not reserve or consume a model attempt.
          def self.observations(job:, held:, readers:, operation_targets: [], root: nil)
            new(job: job, root: root, held: held, readers: readers, operation_targets: operation_targets).preparation_candidates
          end

          # The reservation identity is a pure function of the recorded hold
          # reference and the reserved weakness, so the dispatch can recompute
          # it from a state file written before the field was recorded.
          def self.reservation_id(reference:, weakness_id:)
            "prep-#{Digest::SHA256.hexdigest(json_dump([reference, weakness_id]))[0, 16]}"
          end

          # Both origin forms use the same reservation authority. Never choose
          # one when a state claims both a historical hold and an unseeded origin.
          def self.origin_reference(state:)
            raise ArgumentError, 'ambiguous growth scheduler origin' unless state.is_a?(Hash) && (state.key?(:hold) ^ state.key?(:origin))

            origin = state.fetch(state.key?(:origin) ? :origin : :hold)
            raise ArgumentError, 'invalid growth scheduler origin' unless origin.is_a?(Hash)

            if state.key?(:origin)
              reference = origin[:reference]
              valid = origin[:reason].to_s == 'contract_preparation' &&
                      reference.is_a?(Hash) && reference[:kind] == 'contract_preparation' &&
                      reference.size == 2 &&
                      reference[:id].is_a?(String) && reference[:id].ascii_only? &&
                      reference[:id].match?(/\A[0-9a-f]{64}\z/)
              raise ArgumentError, 'invalid contract preparation origin' unless valid
            end

            origin[:reference]
          end

          def initialize(job:, root:, held:, readers:, dispositions: {}, registered_ids: nil, operation_targets: [])
            @job = job
            @root = root
            @held = held
            @readers = readers
            @dispositions = dispositions.select do |id, event|
              id.is_a?(String) && event.is_a?(Hash) && DISPOSITIONS.include?(event[:status])
            end
            @registered_ids = registered_ids.is_a?(Array) ? registered_ids : nil
            @operation_targets = operation_targets
          end

          # A running trial can still change the next edit base. Do not freeze
          # another package against the installed tree while it owns the slot.
          def preparation_state
            @path = File.join(@root, STATE_FILE)
            state = read_state
            raise ArgumentError, 'growth scheduler state does not match the preparation hold' if state && !state_matches_hold?(state)

            disposition_history(state)
            @previous = state
            { reserved_id: state&.dig(:reserved, :id), dispositions: @dispositions }
          end

          def preparation_candidates
            preparation_state if @root
            rank_candidates(scheduling_fragments(@previous))
          end

          def reconcile
            @path = File.join(@root, STATE_FILE)
            File.open("#{@path}.lock", File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
              raise IOError, 'invalid scheduler lock' unless lock.stat.file? && lock.stat.nlink == 1 && lock.flock(File::LOCK_EX)

              resolve_existing(read_state)
            end
          rescue Legion::JSON::ParseError, IOError, SystemCallError, KeyError, TypeError, ArgumentError,
                 Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :run_growth_scheduler)
            { success: false, status: :held, reason: :scheduler_state_unavailable, error: e.message }
          end

          private

          def resolve_existing(state)
            if state && !state_matches_hold?(state)
              log.warn 'operation=growth_scheduler decision=hold reason=scheduler_state_mismatch'
              return { success: false, status: :held, reason: :scheduler_state_mismatch, state: state }
            end

            history = disposition_history(state)
            reserved = state&.dig(:reserved)
            if reserved && !@dispositions.key?(reserved[:id])
              return progress_unsupported_reservation(state, history) if unsupported_reservation?(state)
              return schedule(state, history) if awaiting_enrollable_work?(state)

              return recorded(with_history(state, history))
            end

            schedule(state, history)
          end

          # Keep the original reservation and root hold together. A closure
          # is authoritative even if a later delivery predates its receipt.
          def disposition_history(state)
            history = state ? state.fetch(:history, []).dup : []
            latest = history.to_h { |entry| [entry.fetch(:weakness_id), entry.fetch(:disposition)] }
            latest.each do |id, event|
              @dispositions[id] = event.merge(status: :closed) if event.fetch(:status).to_s == 'closed'
            end
            @dispositions.keys.sort.each do |id|
              event = @dispositions.fetch(id)
              previous = state&.dig(:reserved, :id) == id
              next if !previous && latest.key?(id) && json_dump(latest[id]) == json_dump(event)

              history << history_entry(state, id, event)
            end
            history
          end

          def history_entry(state, id, event)
            reserved = state&.dig(:reserved) if state&.dig(:reserved, :id) == id
            origin_key = @job.nil? ? :origin : :hold
            { weakness_id: id, disposition: event, origin_key => state ? state[origin_key] : @held.slice(:reason, :reference),
              reserved: reserved, reserved_at: reserved && state[:reserved_at] }
          end

          def with_history(state, history)
            return state if history.size == state.fetch(:history, []).size

            updated = state.merge(history: history)
            write_state(updated)
            updated
          end

          def schedule(previous, history)
            observed = scheduling_fragments(previous)
            ranked = rank_candidates(observed)
            state = build_state(ranked: ranked, candidates: observed)
            state[:history] = history unless history.empty?
            deferred = ranked.select { |candidate| transient?(candidate[:id]) }
            state[:deferred] = deferred unless deferred.empty?
            unless state[:reserved]
              result = no_eligible(state: state, ranked: ranked)
              state[:waiting] = result.slice(:reason, :awaiting_preparation)
              write_state(state) unless json_dump(state.except(:reserved_at)) == json_dump(previous&.except(:reserved_at))
              return result
            end

            write_state(state)

            status = previous ? :progressed : :reserved
            log.info "operation=growth_scheduler status=#{status} weakness=#{state.dig(:reserved, :id)} " \
                     "rank=#{state.dig(:reserved, :rank)} tie_break=#{state.dig(:reserved, :tie_break)}"
            { success: true, status: status, state: state }
          end

          # A hold can clear while its reader is unavailable. Keep its last
          # confirmed observation, but always prefer new evidence (including
          # recovery) for that exact identity.
          def scheduling_fragments(previous)
            observed = observed_fragments
            return observed unless previous

            deferred = previous.fetch(:deferred, [])
            reserved = previous[:reserved]
            deferred += [reserved[:weakness]] if reserved && transient?(reserved[:id]) && reserved.dig(:weakness, :id)
            return observed if deferred.empty?

            ids = observed.to_h { |candidate| [candidate[:id], true] }
            excluded = excluded_identities
            observed + deferred.reject { |candidate| ids.key?(candidate[:id]) || excluded.include?(candidate[:identity]) }
          end

          def transient?(id)
            %i[held awaiting_preparation].include?(@dispositions.dig(id, :status))
          end

          def recorded(state)
            log.debug "operation=growth_scheduler status=recorded weakness=#{state.dig(:reserved, :id)}"
            { success: true, status: :recorded, state: state }
          end

          def state_matches_hold?(state)
            return false unless state[:schema_version] == SCHEMA_VERSION
            return false unless state.key?(@job.nil? ? :origin : :hold)

            GrowthScheduler.origin_reference(state: state) == GrowthScheduler.origin_reference(state: scheduler_origin)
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

          # An already-progressed unsupported reservation (awaiting_preparation
          # marked) stays recorded on replay. But when a newly enrollable
          # candidate arrives, the scheduler must wake and re-evaluate.
          def awaiting_enrollable_work?(state)
            reserved = state[:reserved]
            return false unless reserved.is_a?(Hash) && reserved.key?(:awaiting_preparation)

            weakness = reserved[:weakness]
            return false if weakness.is_a?(Hash) && enrollable?(weakness)

            rank_candidates(observed_fragments).any? { |c| enrollable?(c) }
          end

          def progress_unsupported_reservation(state, history)
            observed = observed_fragments
            ranked = rank_candidates(observed)
            yielded = ranked.any? { |candidate| enrollable?(candidate) }

            progressed = if yielded
                           build_state(ranked: ranked, candidates: observed)
                         else
                           weakness = state.dig(:reserved, :weakness)
                           rank = state.dig(:reserved, :rank) || 1
                           record = awaiting_record(weakness, rank: rank)
                           state.merge(reserved: state[:reserved].merge(awaiting_preparation: [record]),
                                       inputs:   reader_inputs)
                         end
            progressed[:history] = history unless history.empty?

            write_state(progressed)

            log.info "operation=growth_scheduler status=progressed weakness=#{progressed.dig(:reserved, :id)} " \
                     "yielded=#{yielded ? 'ready_work' : 'none'}"
            { success: true, status: :progressed, state: progressed }
          end

          def no_eligible(state:, ranked:)
            measured_all = state[:inputs].values.all? { |input| AVAILABLE_STATUSES.include?(input[:status]) }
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
            eligible = candidates.select do |candidate|
              candidate[:confirmed] == true && candidate[:recovered] == false && @dispositions.dig(candidate[:id], :status) != :closed
            end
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
            @all_fragments ||= technical_fragments + workflow_fragments + change_fragments + diagnostic_fragments
          end

          def diagnostic_fragments
            result = @readers[:review_diagnostics]
            return [] unless result.is_a?(Hash) && result[:measured] == true

            Array(result[:checks]).filter_map do |row|
              operation_fragment(reader: :review_diagnostics, row: row, recovered: false, confirmed: true,
                                 reproduction: 1, jobs: 1, harm: row[:failures])
            end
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
                                 reproduction: row[:failures], jobs: technical_jobs(row),
                                 harm: row[:failures])
            end
            recoveries = Array(result[:recoveries]).filter_map do |row|
              operation_fragment(reader: :review_outcomes, row: row, recovered: true, confirmed: true,
                                 reproduction: row[:failures], jobs: technical_jobs(row),
                                 harm: row[:failures])
            end

            checks + recoveries
          end

          def technical_jobs(row)
            count = row[:jobs]
            count.is_a?(Integer) && count >= 0 ? count : 0
          end

          def workflow_jobs(row)
            count = row[:jobs]
            return count if count.is_a?(Integer) && count >= 0

            Array(row[:task_ids]).select { |id| id.is_a?(Integer) && id.positive? }.uniq.size
          end

          def workflow_fragments
            result = @readers[:review_workflow]
            return [] unless result.is_a?(Hash)

            checks = Array(result[:checks]).filter_map do |row|
              operation_fragment(reader: :review_workflow, row: row, recovered: false, confirmed: true,
                                 reproduction: row[:failures], jobs: workflow_jobs(row),
                                 harm: row[:failures])
            end
            recoveries = Array(result[:recoveries]).filter_map do |row|
              operation_fragment(reader: :review_workflow, row: row, recovered: true, confirmed: true,
                                 reproduction: row[:failures], jobs: workflow_jobs(row),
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

            unless recovered
              binding = Legion::Extensions::MindGrowth::Helpers::ChangeOperation.resolve(row: row, targets: @operation_targets)
              if binding
                return operation_fragment(reader: :review_changes, row: row.merge(binding), recovered: false,
                                          confirmed: confirmed, reproduction: reproduction, jobs: 1, harm: harm)
              end
            end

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
            if row.key?(:failure_episode)
              return unless reader == :review_diagnostics && @root

              require 'legion/extensions/mind_growth/helpers/contract_preparation'
              identity = Legion::Extensions::MindGrowth::Helpers::ContractPreparation.new(root: @root).verified_episode_identity(row: row)
              return unless identity
            end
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
            return [] if @job.nil?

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
            return nil if @job.nil?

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
            repository = @job&.dig(:canary, :repository)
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
            @contract_coverage ||= Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.feature_sets.flat_map do |feature_set|
              Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: feature_set).values.map do |feature|
                [feature[:owner], feature[:method]]
              end
            end
          end

          # A weakness is enrollable when its feature set covers it AND
          # either no registry constraint exists or the weakness ID is in
          # the registry. An active in-flight reservation is never re-
          # evaluated against the registry — only dispositions displace it.
          def enrollable?(candidate)
            contract_covered?(candidate) && registered?(candidate[:id]) && !transient?(candidate[:id])
          end

          def registered?(weakness_id)
            @registered_ids.nil? || @registered_ids.include?(weakness_id)
          end

          def unsupported_reason(candidate)
            disp = @dispositions[candidate[:id]]
            if disp && %i[held awaiting_preparation].include?(disp[:status])
              disp[:reason] || disp[:status]
            elsif contract_covered?(candidate) && !registered?(candidate[:id])
              :awaiting_contract_registration
            else
              identity = candidate[:identity]
              repo = identity.is_a?(Array) ? identity[3] : nil
              if repo.is_a?(String) && !repo.empty? && repo != enrolled_repository
                :cross_gem_target_not_enrollable
              else
                :no_contract_for_reserved_weakness
              end
            end
          end

          # Derive the feature set from the contract package matching the
          # job's trial_id. A registered package directory carries its own
          # manifest with a feature_set field; the v1 constant is the
          # fallback when no package directory matches the trial_id.
          def resolved_feature_set
            feature_set = @job.dig(:local_adoption, :feature_set)
            return feature_set if feature_set.is_a?(String)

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

          def scheduler_origin
            origin = { reason: @held[:reason], reference: @held[:reference] }
            { (@job.nil? ? :origin : :hold) => origin }
          end

          def build_state(ranked:, candidates:)
            origin = scheduler_origin
            GrowthScheduler.origin_reference(state: origin)
            origin.merge(schema_version:    SCHEMA_VERSION,
                         inputs:            reader_inputs,
                         candidates:        candidates.size,
                         excluded_observed: excluded_from_observed,
                         reserved:          reserved_block(ranked),
                         reserved_at:       Time.now.to_i).tap do |state|
              state[:closed_identity] = closed_identity unless @job.nil?
            end
          end

          def reserved_block(ranked)
            return nil if ranked.empty?

            selected_index = ranked.index { |candidate| enrollable?(candidate) }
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
              next unless enrollable?(candidate)
              break if alternatives.size == 2

              alternatives << { id: candidate[:id], label: candidate[:label], readers: candidate[:readers],
                                awaiting_preparation: { reason: :reserved_slot_occupied, blocked_by: selected[:id] } }
            end
            alternatives
          end

          def awaiting_records(ranked, selected_index)
            ranked.each_with_index.filter_map do |candidate, index|
              next if index == selected_index
              next if enrollable?(candidate)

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
            inputs = { review_outcomes: reader_input(:review_outcomes),
                       review_workflow: reader_input(:review_workflow),
                       review_changes:  reader_input(:review_changes) }
            inputs[:review_diagnostics] = reader_input(:review_diagnostics) if @readers.key?(:review_diagnostics)
            inputs
          end

          def reader_input(reader)
            result = @readers[reader]
            return { measured: false, status: :unavailable, reason: :unavailable, checks: 0 } unless result.is_a?(Hash)

            reason = result[:reason]
            unavailable = UNAVAILABLE_REASONS.include?(reason)
            measured = !unavailable && result[:measured] == true
            empty = !unavailable && !measured && EMPTY_REASONS.include?(reason)
            status = if measured
                       :measured
                     elsif empty
                       :measured_empty
                     else
                       :unavailable
                     end
            { measured: measured, status: status, reason: reason, checks: Array(result[:checks]).size }
          end

          def read_state
            return unless File.exist?(@path) || File.symlink?(@path)
            raise IOError, 'growth scheduler state is unavailable' unless File.file?(@path) && !File.symlink?(@path) && File.realpath(@path) == @path

            value = File.open(@path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              raise IOError, 'invalid growth scheduler state file' unless file.stat.file? && file.stat.nlink == 1

              json_load(file.read)
            end
            raise ArgumentError, 'growth scheduler state must be a hash' unless value.is_a?(Hash)

            value
          end

          def write_state(state)
            temp = "#{@path}.#{::Process.pid}.tmp"
            File.open(temp, 'w', 0o600) do |file|
              file.write(json_dump(state))
              file.flush
              file.fsync
            end
            File.rename(temp, @path)
            true
          ensure
            File.unlink(temp) if temp && File.exist?(temp)
          end
        end
      end
    end
  end
end
