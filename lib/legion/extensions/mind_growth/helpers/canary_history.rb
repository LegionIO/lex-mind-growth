# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/practice'
require 'legion/extensions/mind_growth/helpers/candidate_review'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Read-only history of graded proposals in the approved workspace.
        # A fresh decision retains a bounded window of trial metadata. Replay
        # verifies the previously chosen inputs without learning a new strategy.
        module CanaryHistory
          GRADE = /\Aassessment-([0-9a-f]{64})\.json\z/
          HOLD = /\A(?:\w+-)?attempt-[a-f0-9]{64}-failure\.json\z/

          private

          def select_practice
            focus = revision_focus
            return unless focus

            policy = settings[:practice]
            validate_counts!(section: :practice, values: policy, keys: %i[history_limit window_seconds attempt_limit citation_limit min_failures])
            @practice_at = Time.now.utc.to_i
            trials = measured_trials(policy: policy, focus: focus)
            choice = option_for(rows: trials, focus: focus, policy: policy)
            cite_practice(choice: choice, policy: policy).merge(experimental: true) if choice
          end

          # A direct attempt must reproduce the original, independently measured
          # failure. Changing a different criterion cannot justify a larger edit.
          def revision_focus
            return unless @scope[:source] == 'operator' && @scope[:comparison] && @parent
            return unless @parent[:failed_checks].one? && @parent[:baseline_failed_checks] == @parent[:failed_checks]

            name = @parent[:failed_checks].first
            name.to_s unless %i[scope syntax].include?(name)
          end

          def measured_trials(policy:, focus:)
            window = (@practice_at - policy[:window_seconds])..@practice_at
            history = Dir.each_child(@root).lazy.filter_map do |name|
              match = GRADE.match(name)
              next unless match

              row = verified_trial(id: match[1])
              next unless row && window.cover?(row[:at]) && comparable?(trial: row, focus: focus)
              next row if @member_edits

              ending = row[:citation][:failed_checks] == [focus] ? experiment_time(trial: row) : row[:at]
              next row.merge(at: ending, closed: true) if ending

              row
            end
            history.max_by(policy[:history_limit]) { |row| [row[:at], row[:id]] }
          end

          def comparable?(trial:, focus:)
            return false unless trial[:citation][:method] == @scope[:comparison] && trial[:baseline] == [focus]
            return false unless valid_checksum?(value: trial[:fingerprint])

            trial[:fingerprint] != Digest::SHA256.hexdigest(@sources.fetch(@location[:path]))
          end

          def option_for(rows:, focus:, policy:)
            # A recovery or different failure on this criterion ends the episode.
            # Revisions, retries and duplicate source snapshots add no support.
            boundary = rows.find { |row| row[:closed] }&.fetch(:at)
            recent = boundary ? rows.select { |row| row[:at] > boundary } : rows
            selected = recent.uniq { |row| row[:revision_id] }.uniq { |row| row[:fingerprint] }.first(policy[:attempt_limit]).reverse
            return unless selected.size >= 2 && selected.all? { |row| replayable?(trial: row) }

            outcomes = selected.map do |row|
              row.slice(:id, :at).merge(task: 'ruby_edit', method: 'literal', focus: focus, source: :verified, verified: true, success: false)
            end
            result = Legion::Extensions::MindGrowth::Helpers::Practice.recommend(task: 'ruby_edit', outcomes: outcomes, now: @practice_at)
            return unless result[:success] && result[:candidate]

            result[:candidate].merge(selected: selected)
          end

          # An admitted experiment consumes that episode. Its outcome cannot
          # turn the same prior evidence into another recommendation.
          def experiment_time(trial:)
            return if trial[:revision]

            identity = trial[:citation][:case_id]
            original = trial[:id]
            direct = trial[:grade_id]
            %w[revision recovery].filter_map do |prefix|
              marker = read_record(path: File.join(@root, "#{prefix}-attempt-#{identity}.json"))
              next unless marker in { case_id: ^identity, original_candidate_id: ^original, started_at: Integer => at,
                                      decision: { strategy: 'statement', practice: { experimental: true } }, practice_inputs: { direct_grade: ^direct } }

              at if at.between?(trial[:at], @practice_at)
            end.max
          end

          def cite_practice(choice:, policy:)
            selected = choice.fetch(:selected)
            citations = selected.map { |trial| trial[:citation] }
            @practice_inputs = { ids: selected.map { |trial| trial[:id] }, direct_grade: @direct_grade }
            latest = latest_hold(trial: selected.last)
            @practice_inputs[:hold] = latest[:name] if latest
            choice.slice(:target, :focus).merge(
              attempts: citations.size, failures: citations.size, sources: citations.last(policy[:citation_limit]),
              cases: citations.uniq { |row| row[:case_id] }.size, history_id: digest(value: citations),
              last_hold: latest&.except(:name)
            ).compact
          end

          def admitted_practice
            admission = read_record(path: @marker)
            return unless admission in { started_at: Integer, decision: { strategy: 'statement', practice: Hash => saved } }

            @practice_at = admission[:started_at]
            @practice_inputs = admission[:practice_inputs]
            # Earlier receipts can be checked directly from their citations.
            if @practice_inputs.nil? && saved[:sources].is_a?(Array) && saved[:sources].all?(Hash)
              @practice_inputs = { ids: saved[:sources].map { |row| row[:candidate_id] } }
            end
            saved if current_practice?(practice: saved)
          end

          def current_practice?(practice:)
            return false unless @scope[:source] == 'operator' && @practice_inputs.is_a?(Hash)

            ids = @practice_inputs[:ids]
            return false unless ids.is_a?(Array) && ids.size.between?(1, settings[:practice][:attempt_limit]) && ids.uniq == ids

            rows = cited_trials(ids: ids, focus: practice[:focus])
            return false unless rows
            return false if practice[:experimental] && !supported_experiment?(rows: rows, focus: practice[:focus])

            citations = rows.map { |row| row[:citation] }
            return false unless digest(value: citations) == practice[:history_id] && matching_summary?(practice: practice, citations: citations)

            current_hold?(trial: rows.last, saved: practice[:last_hold])
          end

          def cited_trials(ids:, focus:)
            rows = ids.map { |id| verified_trial(id: id) }
            rows if rows.all? { |row| row && row[:citation][:failed_checks].include?(focus) && replayable?(trial: row) }
          end

          # Earlier admissions retain their original citations and grades.
          # Only newly admitted experiments carry this additional constraint.
          def supported_experiment?(rows:, focus:)
            return false unless revision_focus == focus && rows.size >= 2
            return false unless %i[revision_id fingerprint].all? { |key| rows.uniq { |row| row[key] }.size == rows.size }
            return false unless @direct_grade && @practice_inputs[:direct_grade] == @direct_grade

            direct = read_record(path: File.join(@root, "assessment-#{@parent[:candidate_id]}.json"))
            return false unless direct && digest(value: direct) == @direct_grade

            rows.all? { |row| comparable?(trial: row, focus: focus) }
          end

          def matching_summary?(practice:, citations:)
            sources = practice[:sources]
            return false unless sources.is_a?(Array) && sources.any? && citations.last(sources.size) == sources
            return false unless practice[:attempts] == citations.size && practice[:failures] == citations.size

            practice[:target] == 'literal' && practice[:cases] == citations.uniq { |row| row[:case_id] }.size
          end

          # A hold is an observation, never a grade. A later hold cannot
          # change the evidence already selected by an earlier admission.
          def latest_hold(trial:, expected: nil)
            names = Dir.each_child(@root).lazy.grep(HOLD)
            eligible = names.filter_map do |name|
              row = hold_details(name: name, trial: trial)
              row if row && (expected.nil? || row.except(:name) == expected)
            end
            eligible.max_by { |row| [row[:started_at], row[:provenance]] }
          end

          def current_hold?(trial:, saved:)
            name = @practice_inputs[:hold]
            return name.nil? if saved.nil?
            return !latest_hold(trial: trial, expected: saved).nil? if name.nil?
            return false unless name.is_a?(String) && HOLD.match?(name)

            hold_details(name: name, trial: trial)&.except(:name) == saved
          end

          def hold_details(name:, trial:)
            row = read_record(path: File.join(@root, name))
            return unless row.is_a?(Hash) && row[:case_id] == trial[:citation][:case_id]
            return unless row[:revision_candidate_id] == trial[:id] && row[:reason].is_a?(String) && row[:reason].match?(/\A[a-z][a-z0-9_]*\z/)

            marker = read_record(path: File.join(@root, name.sub(/-failure\.json\z/, '.json')))
            return unless marker.is_a?(Hash) && marker[:started_at].is_a?(Integer) && marker[:started_at].between?(trial[:at], @practice_at)

            keys = %i[case_id original_candidate_id revision_candidate_id counterexample_id decision_id]
            return unless marker.slice(*keys) == row.slice(*keys)

            { name: name, reason: row[:reason], candidate_id: trial[:id], started_at: marker[:started_at], provenance: digest(value: [marker, row]) }
          end

          def verified_trial(id:)
            return unless valid_checksum?(value: id)

            grade = read_record(path: File.join(@root, "assessment-#{id}.json"))
            return unless grade.is_a?(Hash) && grade[:candidate_id] == id && grade[:assessment_reason] == grade[:method]

            identity = grade[:case_id]
            return unless valid_checksum?(value: identity) && identity != @case_id

            verified_proposal(grade: grade, identity: identity, id: id)
          rescue Legion::JSON::ParseError => e
            raise unless @member_edits

            handle_exception(e, level: :warn, operation: :read_practice_trial)
            nil
          end

          def verified_proposal(grade:, identity:, id:)
            revision = grade[:original_candidate_id]
            proposal = read_record(path: File.join(@root, "#{revision ? 'revision' : 'candidate'}-#{identity}.json"))
            return unless related_proposal?(proposal: proposal, identity: identity) && proposal[:candidate_id] == id
            return unless proposal[:original_candidate_id] == revision
            return if @member_edits && !revision && !proposal.dig(:decision, :practice)

            parent = verified_parent?(proposal: proposal, grade: grade) if revision
            return if revision && !parent

            marker = trial_marker(proposal: proposal)
            return unless marker

            row = measured_trial(proposal: proposal, grade: grade, admission: marker)
            return row unless @member_edits

            member_result(row: row, parent: parent, proposal: proposal, grade: grade, marker: marker)
          end

          def verified_parent?(proposal:, grade:)
            prior = grade[:original_candidate_id]
            return false unless valid_checksum?(value: prior) && prior != grade[:candidate_id]

            original = read_record(path: File.join(@root, "candidate-#{grade[:case_id]}.json"))
            return false unless related_proposal?(proposal: original, identity: grade[:case_id]) && original[:candidate_id] == prior
            return false unless original[:base_revision] == proposal[:base_revision] && !original[:original_candidate_id]
            return false unless original[:decision] == proposal[:decision]

            initial = read_record(path: File.join(@root, "assessment-#{prior}.json"))
            return false unless initial.is_a?(Hash) && initial[:control_id] == grade[:control_id] && !initial[:original_candidate_id]
            return false unless initial[:method] == grade[:method] && initial[:assessment_status] == 'failed'
            return false unless initial[:failed_checks] == proposal[:original_failed_checks]

            marker = trial_marker(proposal: original)
            marker && measured_trial(proposal: original, grade: initial, admission: marker)
          end

          def trial_marker(proposal:)
            prefix = if proposal[:original_candidate_id]
                       proposal[:recovery] ? 'recovery-' : 'revision-'
                     end
            base = File.join(@root, "#{prefix}attempt-#{proposal[:case_id]}")
            return if File.exist?("#{base}-failure.json")

            marker = read_record(path: "#{base}.json")
            return unless marker.is_a?(Hash) && marker[:case_id] == proposal[:case_id] && marker[:started_at].is_a?(Integer)
            return unless marker[:original_candidate_id] == proposal[:original_candidate_id] && marker[:decision] == proposal[:decision]

            marker
          end

          def related_proposal?(proposal:, identity:)
            return false unless proposal in { case_id: ^identity, status: 'proposed', activated: false, verified: false, evidence: { source: 'operator' } }
            return false unless proposal[:repository] == @scope[:repository] && proposal[:base_revision] != @scope[:base_revision]
            return false unless proposal[:base_revision].is_a?(String) && proposal[:base_revision].match?(/\A[0-9a-f]{40}\z/)

            strategy = @member_edits ? 'member' : 'literal'
            return false if proposal[:decision] && !(proposal[:decision] in { strategy: ^strategy })

            edits = proposal[:edits]
            edits.is_a?(Array) && edits.any? && edits.all? do |edit|
              (edit in { path: String, before: String, after: String, **nil }) && !edit[:before].strip.empty? && edit[:before] != edit[:after]
            end
          end

          def measured_trial(proposal:, grade:, admission:)
            return if @member_edits && !prior_admission?(proposal: proposal, grade: grade, admission: admission)
            return if @member_edits && !member_evidence?(proposal: proposal, grade: grade)

            comparison = proposal.dig(:decision, :comparison)
            contract = Legion::Extensions::MindGrowth::Helpers::CandidateReview.contract(method: comparison)
            return unless contract

            review = Legion::Extensions::MindGrowth::Helpers::CandidateReview.restore(record: grade, case_id: proposal[:case_id],
                                                                                      candidate_id: proposal[:candidate_id], contract: contract,
                                                                                      comparison: comparison)
            return unless %i[passed failed].include?(review[:assessment_status])

            citation = grade.slice(:case_id, :candidate_id, :method, :failed_checks).merge(
              provenance: digest(value: [admission, proposal, grade])
            )
            { id: grade[:candidate_id], at: admission[:started_at], revision: !grade[:original_candidate_id].nil?, citation: citation,
              revision_id: proposal[:base_revision], fingerprint: baseline_fingerprint(proposal: proposal), grade_id: digest(value: grade),
              baseline: review[:baseline_failed_checks]&.map(&:to_s), counts: @member_edits && grade[:measures] }
          end

          def prior_admission?(proposal:, grade:, admission:)
            return !grade.key?(:admission_id) unless proposal.dig(:decision, :assessment)
            return false unless admission[:call_id].is_a?(String) && digest(value: admission) == proposal[:admission_sha256]

            grade[:admission_id] == digest(value: [digest(value: admission), digest(value: proposal)])
          end

          def baseline_fingerprint(proposal:)
            strategy = @member_edits ? 'member' : 'literal'
            return unless proposal in { decision: { strategy: ^strategy, location: { path: String => path, line: Integer => line } }, manifest: Array }
            return unless line.positive? && proposal[:manifest].all? { |row| manifest_entry?(entry: row) }

            proposal[:manifest].find { |row| row[:path] == path }&.fetch(:sha256)
          end

          def replayable?(trial:)
            identity = trial[:citation][:case_id]
            path = File.join(@root, "#{trial[:revision] ? 'revision' : 'candidate'}-#{identity}.json")
            proposal = read_record(path: path)
            return false unless proposal.is_a?(Hash) && proposal[:candidate_id] == trial[:id]

            prior_bytes?(proposal: proposal)
          end

          # Replay literal edits in memory only for the bounded selected trials.
          # Older artifacts listed changed paths only. If those cannot reproduce
          # the complete candidate digest, there is no transferable observation.
          def prior_bytes?(proposal:)
            manifest = proposal[:manifest]
            files = if manifest.nil?
                      original_sources(paths: proposal[:files], directory: 'source')
                    elsif manifest.is_a?(Array) && manifest.all? { |entry| manifest_entry?(entry: entry) }
                      approved_sources(entries: manifest)
                    end
            return false unless files

            updated = @editor.apply_proposal(sources: files, edits: proposal[:edits])
            updated[:success] && digest(value: [proposal[:case_id], updated[:sources]]) == proposal[:candidate_id]
          end
        end
      end
    end
  end
end
