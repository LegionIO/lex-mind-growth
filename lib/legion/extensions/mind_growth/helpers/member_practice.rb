# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Only the existing operator workspace can support a new tactic. The
        # caller never receives an earlier operation, source, count or outcome.
        module MemberPractice
          OPERATOR_FIELDS = %i[repository base_revision files objective source comparison location feedback_id
                               member_choices member_projection retain_checks assessment_sha256].freeze

          private

          def member_practice
            policy = settings[:practice]
            return if @scope[:retain_checks] == false || (@scope.keys - OPERATOR_FIELDS).any?
            return unless Legion::Extensions::Eval::Helpers::InterfaceEvidence.respond_to?(:measure_changes)
            return unless member_limits?(policy: policy)

            if File.exist?(@marker)
              saved = read_record(path: @marker)
              return unless saved in { decision: { practice: Hash => prior }, practice_inputs: Hash => inputs }

              @practice_inputs = inputs
              return prior
            end
            @practice_at = Time.now.utc.to_i
            trials = measured_trials(policy: policy, focus: 'public_interface')
            boundary = trials.find { |row| !row[:preserved] }&.fetch(:at)
            recent = boundary ? trials.select { |row| row[:at] > boundary } : trials
            rows = recent.uniq { |row| row[:revision_id] }.uniq { |row| row[:fingerprint] }
            selected = rows.first([policy[:attempt_limit], policy[:citation_limit]].min)
            return if selected.size < policy[:min_failures]

            @practice_inputs = { ids: selected.map { |row| row[:id] } }
            member_summary(selected)
          end

          def member_limits?(policy:)
            keys = %i[history_limit attempt_limit citation_limit window_seconds min_failures]
            policy.is_a?(Hash) && policy.values_at(*keys).all? { |v| v.is_a?(Integer) && v.positive? } &&
              policy[:attempt_limit].between?(policy[:min_failures], policy[:history_limit])
          end

          def member_summary(rows)
            { target: 'member', focus: 'preserve_passing_requirements', reason: 'prior_verified_recovery',
              cases: rows.size, experimental: true, history_id: digest(value: rows.map { |row| row[:citation] }) }
          end

          def current_member_practice?(practice:)
            return false unless @practice_inputs in { ids: Array => ids, **nil }

            policy = settings[:practice]
            @practice_at = Time.now.utc.to_i
            return false unless member_limits?(policy: policy)
            return false unless ids.uniq == ids && ids.size.between?(policy[:min_failures],
                                                                     [policy[:history_limit], policy[:attempt_limit], policy[:citation_limit]].min)

            rows = ids.map { |id| verified_trial(id: id) }
            rows.all? { |row| row && row[:preserved] } && rows.uniq { |row| row[:revision_id] } == rows &&
              rows.uniq { |row| row[:fingerprint] } == rows && member_summary(rows) == practice
          end

          def member_result(row:, parent:, proposal:, grade:, marker:)
            # A result influenced by this experiment can stop the tactic.
            # It cannot become its own independent reason to repeat it.
            if proposal.dig(:decision, :practice)
              return row.merge(preserved: false) if row && grade[:assessment_status] == 'failed'

              return
            end

            return unless row && parent && @practice_at && proposal[:decision][:retain_checks] == true
            return unless measured_revision?(row: row, parent: parent, proposal: proposal, marker: marker)

            changes = Legion::Extensions::Eval::Helpers::InterfaceEvidence.measure_changes(before: parent[:counts], after: grade[:measures])
            return unless changes
            # A full repair from zero matches says nothing about preserving a passing count.
            return if grade[:assessment_status] == 'passed' && changes[:retained].empty?

            success = changes[:retained].any? && changes[:resolved].any? && changes[:regressed].empty? && changes[:unresolved].empty?
            row.merge(preserved: success, citation: row[:citation].merge(parent: parent[:citation][:provenance]))
          end

          def measured_revision?(row:, parent:, proposal:, marker:)
            return false unless parent[:baseline] == ['public_interface'] && parent[:citation][:failed_checks] == ['public_interface']
            return false unless parent[:at].between?(@practice_at - settings[:practice][:window_seconds], row[:at]) && row[:at] <= @practice_at
            return false unless [marker, proposal].all? { |record| record[:feedback_digest] == parent[:grade_id] }
            return false unless marker[:failed_checks] == ['public_interface'] && !proposal[:recovery]

            parent[:fingerprint] == row[:fingerprint] && comparable?(trial: row, focus: 'public_interface')
          end

          def member_evidence?(proposal:, grade:)
            decision = proposal[:decision]
            return false unless decision.is_a?(Hash) && decision.except(:practice, :retain_checks, :assessment) in {
              comparison: 'measured_public_interface', strategy: 'member',
              feedback_id: String => approved, choices_sha256: String, location: { path: String => path, line: Integer }, **nil
            }
            return false unless decision[:choices_sha256] == @decision[:choices_sha256] && approved != @decision[:feedback_id]
            return false unless valid_checksum?(value: approved) && grade[:measurement_binding] == measurement_binding(record: grade, approved: approved)
            return false unless member_outcome?(proposal: proposal, grade: grade, approved: approved)

            member_replay?(proposal: proposal, grade: grade, decision: decision, path: path)
          end

          def member_replay?(proposal:, grade:, decision:, path:)
            return false unless proposal[:files] == [path] && decision[:location] != @location && baseline_fingerprint(proposal: proposal)
            return false unless proposal[:manifest].size == 2 && proposal[:evidence] == { source: 'operator' }

            files = approved_sources(entries: proposal[:manifest])
            return false unless files && files.except(path) == @sources.except(@location[:path])

            choices = @editor.member_edits(sources: files, names: @scope[:member_choices][:names], **decision[:location])
            return false unless choices[:success] && proposal[:edits].one?

            operation = choices[:choices].key(proposal[:edits].first)
            return false unless operation
            return false if grade[:measures] && operation != grade[:measures][:attempted_operation]
            return false if decision.key?(:assessment) && !prior_control?(proposal: proposal, grade: grade, sources: files, operation: operation)

            prior_bytes?(proposal: proposal)
          end

          def member_outcome?(proposal:, grade:, approved:)
            # Direct experiments can run with a zero revision budget and
            # therefore without a counterexample. Only a failure can count.
            if proposal[:decision][:practice]
              return false unless grade[:assessment_status] == 'failed'
              return true unless grade.key?(:measures)
            elsif !proposal[:original_candidate_id]
              return false unless bound_feedback(record: grade, approved: approved)
            end
            return false unless grade[:measures].is_a?(Hash)

            grade[:measures][:evidence_id] == approved &&
              Legion::Extensions::Eval::Helpers::InterfaceEvidence.valid_measures?(measures: grade[:measures], failures: grade[:failed_checks])
          end
        end
      end
    end
  end
end
