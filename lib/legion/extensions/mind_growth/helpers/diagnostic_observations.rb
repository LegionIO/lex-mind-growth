# frozen_string_literal: true

require 'digest/sha2'
require 'tempfile'
require 'time'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/change_operation'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Pending observations are wakeups, not controls, enrollment or attempts.
        # Keep at most one native episode per reader/template, including its
        # matching recovery tombstone so an old report cannot reopen it.
        class DiagnosticObservations
          include Legion::JSON::Helper

          READERS = { review_outcomes: 'technical_outcome', review_workflow: 'workflow_episode', review_changes: 'repository_change' }.freeze
          STATE_FILE = 'diagnostic-observations.json'
          MAX_BYTES = 4_194_304
          MAX_ROW_BYTES = 65_536
          MAX_TEMPLATES = 64
          SHA256 = /\A[0-9a-f]{64}\z/
          SHA1 = /\A[0-9a-f]{40}\z/
          TECHNICAL_FIELDS = %i[runner_class function failures jobs evidence_ids observations attempts latest_at coverage].freeze
          WORKFLOW_FIELDS = %i[runner_class function repository origin_status review_task_id synapse_id relationship_id task_ids jobs
                               failures latest_at episode_signal_id proposal_id challenge_id].freeze
          CHANGE_FIELDS = %i[kind repository number revision head_sha evidence_id source_id case_id task_id parent_id relationship_id
                             origin_status verified score success status checks changed_paths occurred_at].freeze

          def initialize(root:)
            @root = root
            validate_root!
            stat = File.stat(@root)
            @root_identity = digest(value: [@root, stat.dev, stat.ino, stat.uid])
            @path = File.join(@root, STATE_FILE)
          end

          # Only pass the existing Monitor results, never raw external reports.
          # Store failures propagate: callers must report unavailable, not empty.
          def capture(readers:, catalog:, operation_targets:)
            raise ArgumentError, 'invalid diagnostic inputs' unless readers.is_a?(Hash) && catalog.is_a?(Array) &&
                                                                    catalog.size <= MAX_TEMPLATES && operation_targets.is_a?(Array)

            validate_root!
            File.open("#{@path}.lock", File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
              validate_file!(file: lock)
              raise IOError, 'diagnostic lock unavailable' unless lock.flock(File::LOCK_EX)

              previous = read_state
              entries = catalog.each_with_object({}) do |entry, result|
                id = entry.fetch(:id)
                raise ArgumentError, 'invalid diagnostic template ID' unless id.is_a?(String) && id.match?(/\A[a-z][a-z0-9_-]{2,127}\z/)
                raise ArgumentError, 'duplicate diagnostic template' if result.key?(id)

                targets = template_targets(entry: entry, targets: operation_targets)
                binding = digest(value: [entry.slice(:id, :repository, :features), targets])
                prior = previous[id.to_sym]
                slots = prior.is_a?(Hash) && prior[:binding] == binding ? prior.fetch(:slots) : {}
                result[id] = { binding: binding, slots: reconcile(entry: entry, targets: operation_targets, readers: readers, slots: slots) }
              end
              state = { schema_version: 1, root_identity: @root_identity, entries: entries }
              write_state(state: state)
              selected(entries: entries, readers: readers)
            end
          end

          private

          def latest_observation(entry:, targets:, reader:, report:)
            rows = report.fetch(:checks, []).filter_map do |row|
              native_row(row: row, entry: entry, targets: targets, reader: reader)
            end
            grouped = rows.uniq.group_by { |row| evidence_identity(row: row, reader: reader) }
            unique = grouped.values.filter_map { |copies| copies.first if copies.one? }
            unique.max_by { |row| [observed_at(row: row), json_dump(evidence_identity(row: row, reader: reader))] }
          end

          def reconcile(entry:, targets:, readers:, slots:)
            READERS.each_key.with_object({}) do |reader, result|
              report = readers[reader]
              slot = slots[reader]
              slot = nil unless valid_slot?(slot: slot, entry: entry, targets: targets, reader: reader)
              # Explicit withdrawal is not a temporary storage outage.
              next if report.is_a?(Hash) && %i[disabled tenant_mismatch].include?(report[:reason])

              if measured?(report: report)
                current = latest_observation(entry: entry, targets: targets, reader: reader, report: report)
                if current && replace?(slot: slot, row: current, reader: reader)
                  slot = { row: current, resolved: false, observed_status: reader_status(report: report) }
                end
                slot = slot.merge(resolved: true) if slot && recovered?(row: slot.fetch(:row), reader: reader, report: report)
              end
              result[reader] = slot if slot
            end
          end

          def selected(entries:, readers:)
            entries.each_with_object({}) do |(id, entry), result|
              slots = entry.fetch(:slots).reject { |_reader, slot| slot[:resolved] }
              selected = slots.max_by do |reader, slot|
                [observed_at(row: slot.fetch(:row)), -READERS.keys.index(reader)]
              end
              next unless selected

              reader, slot = selected
              row = slot.fetch(:row)
              report = readers[reader]
              current = measured?(report: report) && Array(report[:checks]).any? do |candidate|
                candidate.is_a?(Hash) && candidate.slice(*fields(reader: reader)) == row
              end
              result[id] = row.merge(trigger_type: READERS.fetch(reader), reader: reader,
                                     reader_status: reader_status(report: report), observed_reader_status: observed_status(slot: slot),
                                     carried: !current)
            end
          end

          def native_row(row:, entry:, targets:, reader:)
            return unless row.is_a?(Hash)
            return if row[:recovery_id]
            return if row.key?(:jobs) && !(row[:jobs].is_a?(Integer) && row[:jobs].between?(0, row[:failures].to_i))
            return if row.key?(:latest_at) && !(row[:latest_at].is_a?(Integer) && row[:latest_at].between?(1, Time.now.to_i))

            value = case reader
                    when :review_outcomes then technical_row(row: row, entry: entry)
                    when :review_workflow then workflow_row(row: row, entry: entry)
                    when :review_changes then change_row(row: row, entry: entry, targets: targets)
                    end
            value if value && json_dump(value).bytesize <= MAX_ROW_BYTES
          end

          def technical_row(row:, entry:)
            return unless trigger_operation?(row: row, entry: entry) && positive?(value: row[:failures])

            ids = row[:evidence_ids]
            return unless ids.is_a?(Array) && ids.any? && ids.uniq == ids && ids.all? { |id| checksum?(value: id) }
            return if row.key?(:observations) && !valid_observations?(observations: row[:observations], ids: ids)
            return if row.key?(:attempts) && !(row[:attempts].is_a?(Integer) && row[:attempts] >= row[:failures])
            return if row.key?(:coverage) && !(0..1).cover?(row[:coverage])

            row.slice(*TECHNICAL_FIELDS)
          end

          def valid_observations?(observations:, ids:)
            return false unless observations.is_a?(Array) && observations.any? && observations.size <= ids.size
            return false unless observations.map { |row| row.is_a?(Hash) && row[:id] }.uniq.size == observations.size

            observations.all? do |row|
              next false unless row.is_a?(Hash) && (row.keys - %i[id task_reference outcome_code]).empty? && ids.include?(row[:id])

              next false unless task_reference?(reference: row[:task_reference])

              !row.key?(:outcome_code) || (row[:outcome_code].is_a?(String) && row[:outcome_code].match?(/\A[a-z][a-z0-9_]{0,63}\z/))
            end
          end

          def task_reference?(reference:)
            reference.is_a?(Hash) && reference.keys.sort == %i[attempt_id scope_sha256 task_id] &&
              positive?(value: reference[:task_id]) && checksum?(value: reference[:scope_sha256]) &&
              reference[:attempt_id].is_a?(String) && reference[:attempt_id].match?(/\A[A-Za-z0-9_.:-]{0,128}\z/)
          end

          def workflow_tasks?(row:)
            tasks = row[:task_ids]
            tasks.is_a?(Array) && tasks.any? && tasks.size <= row[:failures] && tasks.uniq == tasks &&
              tasks.all? { |id| positive?(value: id) } && !tasks.include?(row[:review_task_id])
          end

          def workflow_row(row:, entry:)
            return unless positive?(value: row[:failures]) && positive?(value: row[:latest_at])
            return unless row.values_at(:review_task_id, :synapse_id, :relationship_id).all? { |id| positive?(value: id) }
            return unless row.values_at(:episode_signal_id, :proposal_id, :challenge_id).compact.all? { |id| positive?(value: id) }

            return unless workflow_tasks?(row: row)

            if row[:repository]
              return unless row[:origin_status] == 'screened' && feature_operation?(row: row, entry: entry)
            else
              return unless trigger_operation?(row: row, entry: entry) || feature_operation?(row: row, entry: entry, repository: false)
            end

            row.slice(*WORKFLOW_FIELDS)
          end

          def change_row(row:, entry:, targets:)
            return unless row[:number].is_a?(Integer) && row[:number].positive?
            return unless row[:checks].is_a?(Hash) && %i[passed failed pending skipped].all? do |key|
              row[:checks][key].is_a?(Integer) && row[:checks][key] >= 0
            end
            return unless row[:checks][:pending].zero? && row[:checks][:skipped].zero?
            return if row[:occurred_at] && (!row[:occurred_at].is_a?(String) || Time.iso8601(row[:occurred_at]).to_i > Time.now.to_i)

            binding = Legion::Extensions::MindGrowth::Helpers::ChangeOperation.resolve(row: row, targets: targets.uniq)
            return unless binding && feature_operation?(row: binding, entry: entry)

            row.slice(*CHANGE_FIELDS)
          end

          def fields(reader:)
            { review_outcomes: TECHNICAL_FIELDS, review_workflow: WORKFLOW_FIELDS, review_changes: CHANGE_FIELDS }.fetch(reader)
          end

          def trigger_operation?(row:, entry:)
            definition = entry.fetch(:builder).const_get(:DEFINITION, false)
            Array(definition[:diagnostic_triggers]).include?(row.slice(:runner_class, :function))
          end

          def feature_operation?(row:, entry:, repository: true)
            return false if repository && row[:repository] != entry[:repository]

            entry.fetch(:features).values.any? { |feature| row.values_at(:runner_class, :function) == feature.values_at(:owner, :method) }
          end

          def template_targets(entry:, targets:)
            matching = targets.select do |target|
              target.is_a?(Hash) && target[:repository] == entry[:repository] && entry.fetch(:features).values.any? do |feature|
                target.values_at(:owner, :method, :path) == feature.values_at(:owner, :method, :path)
              end
            end
            matching.map { |target| target.slice(:repository, :owner, :method, :path, :revision) }.uniq.sort_by { |target| json_dump(target) }
          end

          def evidence_identity(row:, reader:)
            case reader
            when :review_outcomes then row.values_at(:runner_class, :function, :evidence_ids)
            when :review_workflow then row.values_at(:runner_class, :function, :repository, :relationship_id, :task_ids)
            when :review_changes then row.values_at(:repository, :number, :revision, :evidence_id)
            end
          end

          def replace?(slot:, row:, reader:)
            return true unless slot
            return false if evidence_identity(row: slot[:row], reader: reader) == evidence_identity(row: row, reader: reader)

            observed_at(row: row) >= observed_at(row: slot[:row])
          end

          def recovered?(row:, reader:, report:)
            recoveries = Array(report[:recoveries]).grep(Hash)
            case reader
            when :review_outcomes
              recoveries.any? do |recovery|
                recovery.values_at(:runner_class, :function, :evidence_ids) == row.values_at(:runner_class, :function, :evidence_ids) &&
                  checksum?(value: recovery[:recovery_id]) && !row[:evidence_ids].include?(recovery[:recovery_id])
              end
            when :review_workflow
              recoveries.any? do |recovery|
                recovery.values_at(:runner_class, :function, :repository, :relationship_id, :task_ids) ==
                  row.values_at(:runner_class, :function, :repository, :relationship_id, :task_ids) &&
                  positive?(value: recovery[:recovery_id]) && !row[:task_ids].include?(recovery[:recovery_id]) &&
                  recovery[:latest_at].is_a?(Integer) && recovery[:latest_at].between?(row[:latest_at], Time.now.to_i)
              end
            when :review_changes
              change_recovered?(row: row, report: report)
            end
          end

          def change_recovered?(row:, report:)
            history = Array(report[:historical_checks]).grep(Hash)
            return true if history.any? do |item|
              item.values_at(:repository, :number, :origin_status) == row.values_at(:repository, :number, :origin_status) &&
              Array(item[:episodes]).any? do |episode|
                episode.is_a?(Hash) && Array(episode[:failed_revisions]).include?(row[:head_sha]) &&
                episode[:recovered_revision].is_a?(String) && episode[:recovered_revision].match?(SHA1) &&
                episode[:recovered_revision] != row[:head_sha]
              end
            end

            verified_closure?(row: row, eligibility: report[:eligibility])
          end

          def verified_closure?(row:, eligibility:)
            Array(eligibility).any? do |item|
              item.is_a?(Hash) && item[:status] == 'verified_closure' && item[:revision].is_a?(String) && item[:revision].match?(SHA1) &&
                item.values_at(:repository, :change_number) == row.values_at(:repository, :number)
            end
          end

          def observed_at(row:)
            row[:latest_at] || (row[:occurred_at] ? Time.iso8601(row[:occurred_at]).to_i : 0)
          end

          def measured?(report:)
            report.is_a?(Hash) && report[:measured] == true && report[:success] != false && report[:checks].is_a?(Array)
          end

          # JSON preserves symbol keys, not the original reason enum.
          def observed_status(slot:)
            status = slot.fetch(:observed_status)
            reason = status[:reason].to_s
            { measured: status[:measured] == true, reason: reason.match?(/\A[a-z][a-z0-9_]{0,63}\z/) ? reason.to_sym : :unavailable }
          end

          def reader_status(report:)
            reason = report.is_a?(Hash) ? report[:reason] : :unavailable
            reason = :unavailable unless reason.is_a?(Symbol) && reason.to_s.match?(/\A[a-z][a-z0-9_]{0,63}\z/)
            { measured: measured?(report: report), reason: reason }
          end

          def valid_slot?(slot:, entry:, targets:, reader:)
            slot.is_a?(Hash) && [true, false].include?(slot[:resolved]) && slot[:observed_status].is_a?(Hash) &&
              native_row(row: slot[:row], entry: entry, targets: targets, reader: reader) == slot[:row]
          end

          def positive?(value:) = value.is_a?(Integer) && value.positive?
          def checksum?(value:) = value.is_a?(String) && value.match?(SHA256)
          def digest(value:) = Digest::SHA256.hexdigest(json_dump(value))

          def validate_root!
            raise IOError, 'invalid diagnostic root' unless @root.is_a?(String) && File.expand_path(@root) == @root && File.realpath(@root) == @root

            stat = File.lstat(@root)
            raise IOError, 'unsafe diagnostic root' unless stat.directory? && stat.uid == ::Process.uid && stat.mode.nobits?(0o077)
            return unless @root_identity

            raise IOError, 'diagnostic root changed' unless digest(value: [@root, stat.dev, stat.ino, stat.uid]) == @root_identity
          end

          def validate_file!(file:)
            stat = file.stat
            raise IOError, 'unsafe diagnostic file' unless stat.file? && stat.nlink == 1 && stat.uid == ::Process.uid && stat.mode.nobits?(0o077)
          end

          def read_state
            return {} unless File.exist?(@path) || File.symlink?(@path)

            File.open(@path, File::RDONLY | File::NOFOLLOW) do |file|
              validate_file!(file: file)
              raise IOError, 'oversized diagnostic state' if file.stat.size > MAX_BYTES

              state = json_load(file.read(MAX_BYTES + 1))
              raise IOError, 'invalid diagnostic state' unless state.is_a?(Hash) && state[:schema_version] == 1 &&
                                                               state[:root_identity] == @root_identity && state[:entries].is_a?(Hash) &&
                                                               state[:entries].size <= MAX_TEMPLATES

              state[:entries]
            end
          end

          def write_state(state:)
            bytes = json_dump(state)
            raise IOError, 'oversized diagnostic state' if bytes.bytesize > MAX_BYTES
            return if File.file?(@path) && File.binread(@path, MAX_BYTES + 1) == bytes

            Tempfile.create(['diagnostic-observations-', '.tmp'], @root, mode: File::BINARY) do |file|
              file.write(bytes)
              file.flush
              file.fsync
              File.rename(file.path, @path)
            end
            File.open(@root, File::RDONLY, &:fsync)
          end
        end
      end
    end
  end
end
