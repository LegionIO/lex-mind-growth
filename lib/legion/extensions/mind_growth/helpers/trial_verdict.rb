# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'
require 'legion/extensions/mind_growth/helpers/successor_outcome'
require 'legion/extensions/mind_growth/helpers/successor_confirmation'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # A retention projection of native receipts, never an alternative Eval
        # scorer. The original three-case result remains a separate immutable
        # outcome even when the additional panel cannot justify retention.
        class TrialVerdict
          VERDICT_RECEIPT = 'trial-verdict.json'
          DIGEST = /\A[0-9a-f]{64}\z/
          BOOLEANS = [true, false].freeze
          PASS_KEYS = %i[subject_passed g0_passed unchanged_passed].freeze

          class << self
            include Legion::JSON::Helper
            include Legion::Logging::Helper

            def freeze!(root:, parent:, enrollment:)
              root = authenticated_root(root: root)
              return rejected(:invalid_workspace) unless root
              return rejected(:verdict_already_frozen) if File.exist?(File.join(root, VERDICT_RECEIPT))

              payload = native_payload(root: root, parent: parent, enrollment: enrollment)
              return rejected(:native_evidence_unavailable) unless payload

              payload[:verdict_id] = digest(value: payload)
              path = File.join(root, VERDICT_RECEIPT)
              File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o400) do |file|
                file.write(json_dump(payload))
                file.flush
                file.fsync
              end
              File.open(root, File::RDONLY, &:fsync)
              payload.merge(success: true, status: :frozen, path: path, verdict_sha256: Digest::SHA256.file(path).hexdigest)
            rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError, KeyError, TypeError => e
              handle_exception(e, level: :warn, operation: :freeze_native_trial_verdict)
              rejected(:verdict_unavailable)
            end

            def read(root:, parent:, enrollment:)
              root = authenticated_root(root: root)
              return unless root

              path = File.join(root, VERDICT_RECEIPT)
              return unless File.file?(path) && File.realpath(path) == path

              bytes = File.binread(path)
              value = json_load(bytes)
              return unless value.is_a?(Hash) && value[:schema_version] == 2 &&
                            checksum?(value[:verdict_id]) && value[:verdict_id] == digest(value: value.except(:verdict_id))

              native = native_payload(root: root, parent: parent, enrollment: enrollment)
              return unless native && value.except(:verdict_id) == native

              value.merge(verdict_sha256: Digest::SHA256.hexdigest(bytes))
            rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError, KeyError, TypeError => e
              handle_exception(e, level: :warn, operation: :read_native_trial_verdict)
              nil
            end

            private

            def authenticated_root(root:)
              path = File.realpath(root)
              workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
              path if workspace[:success] && workspace[:path] == path
            end

            def native_payload(root:, parent:, enrollment:)
              return unless parent.is_a?(Hash) && parent.keys.sort == %i[id kind record_sha256] &&
                            parent[:kind] == 'evaluation' && checksum?(parent[:id]) && checksum?(parent[:record_sha256])

              materials = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.retention_materials(enrollment: enrollment)
              winner = Legion::Extensions::MindGrowth::Helpers::SuccessorOutcome.new(root: root).winner(parent: parent)
              return unless winner[:success] && winner[:promotable] && winner[:status].to_s == 'win'

              panel = Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation.new(root: root).read(parent: parent, enrollment: enrollment)
              return unless panel.is_a?(Hash) && panel[:rule] == materials[:rule] && panel[:rule_pin] == materials[:rule_pin]

              rule = materials.fetch(:rule)
              assessment = assess_panel(panel: panel, materials: materials, winner: winner, parent: parent, enrollment: enrollment)
              return unless assessment

              {
                schema_version: 2, parent: parent, enrollment: enrollment.slice(:trial_id, :package_root, :package_sha256),
                rule: rule, rule_pin: materials.fetch(:rule_pin),
                native_outcome: winner.slice(:plan_id, :scorecard_id, :decision_id, :qualification_id, :reference, :candidate_sha256).merge(status: 'win'),
                confirmation: panel.slice(:reference, :case_results, :implementations, :native, :costs),
                confirmation_status: panel[:status].to_s,
                outcome: assessment.fetch(:outcome), retention_eligible: assessment.fetch(:eligible),
                reason: assessment.fetch(:reason)
              }
            end

            def assess_panel(panel:, materials:, winner:, parent:, enrollment:)
              unless panel[:status].to_s == 'scored'
                return unless %w[unavailable unassessed].include?(panel[:status].to_s)

                return { outcome: 'win', eligible: false, reason: panel[:reason].to_s }
              end
              return unless scored_panel_valid?(panel: panel, winner: winner, parent: parent, enrollment: enrollment)

              rule = materials.fetch(:rule)
              return unless valid_panel_rows?(panel: panel, rule: rule)

              score_panel(panel: panel, rule: rule)
            end

            def scored_panel_valid?(panel:, winner:, parent:, enrollment:)
              panel[:success] == true && panel[:parent] == parent && panel[:trial_id] == enrollment[:trial_id] &&
                valid_panel_reference?(panel: panel) && valid_implementations?(panel: panel, winner: winner) &&
                valid_panel_native_ids?(panel: panel, winner: winner)
            end

            def valid_panel_reference?(panel:)
              ref = panel[:reference]
              ref.is_a?(Hash) && ref[:kind] == 'successor_confirmation' &&
                checksum?(ref[:id]) && checksum?(ref[:record_sha256])
            end

            def valid_panel_native_ids?(panel:, winner:)
              native = panel[:native]
              native.is_a?(Hash) && %w[win tie loss].include?(native[:status].to_s) &&
                %i[plan_id scorecard_id decision_id].all? { |key| checksum?(native[key]) && native[key] != winner[key] }
            end

            def score_panel(panel:, rule:)
              rows = panel.fetch(:case_results)
              subject = rows.count { |row| row[:subject_passed] }
              margin = [2, rule.dig(:winner_confirmation, :min_case_lead_per_control)].max
              net = %i[g0_passed unchanged_passed].all? { |key| subject - rows.count { |row| row[key] } >= margin }
              reason = panel_failure_reason(rows: rows, net: net, panel: panel, rule: rule)
              { outcome: reason ? 'no_win' : 'win', eligible: reason.nil?, reason: reason || 'both_stages_verified' }
            end

            def panel_failure_reason(rows:, net:, panel:, rule:)
              if rows.any? { |row| row[:protected_losses].positive? }
                'regression'
              elsif !net || panel.dig(:native, :status).to_s != 'win'
                'margin_missed'
              else
                cost_reason(costs: panel[:costs], bounds: rule[:assistance_cost_bounds])
              end
            end

            def valid_implementations?(panel:, winner:)
              implementations = panel[:implementations]
              implementations.is_a?(Hash) && implementations.keys.sort == %i[g0 subject unchanged] &&
                implementations.values.all? { |row| row.is_a?(Hash) && row[:reference].is_a?(Hash) && checksum?(row[:sha256]) } &&
                implementations[:subject] == { reference: winner[:reference], sha256: winner[:candidate_sha256] }
            end

            def valid_panel_rows?(panel:, rule:)
              rows = panel[:case_results]
              return false unless valid_panel_rule_shape?(rule: rule, rows: rows)
              return false unless rows.all? { |row| valid_panel_row?(row: row) }

              expected = rule.dig(:winner_confirmation, :additional_case_ids)
              rows.map { |row| row[:case_id] }.sort == expected.sort
            end

            def valid_panel_rule_shape?(rule:, rows:)
              expected = rule.dig(:winner_confirmation, :additional_case_ids)
              native = rule.dig(:native_path, :sealed_case_ids)
              rule.dig(:winner_confirmation, :planned) == true &&
                expected.is_a?(Array) && expected.size == 20 && expected.uniq.size == 20 &&
                native.is_a?(Array) && native.size == 3 && native.uniq.size == 3 &&
                !expected.intersect?(native) && rows.is_a?(Array) && rows.size == 20 &&
                rule.dig(:winner_confirmation, :min_case_lead_per_control).is_a?(Integer) &&
                rule.dig(:winner_confirmation, :protected_losses_allowed).zero? &&
                rule.dig(:winner_confirmation, :blind_assignment) == true
            end

            def valid_panel_row?(row:)
              row.is_a?(Hash) && row[:case_id].is_a?(String) &&
                PASS_KEYS.all? { |key| BOOLEANS.include?(row[key]) } &&
                row[:protected_losses].is_a?(Integer) && row[:protected_losses] >= 0
            end

            def cost_reason(costs:, bounds:)
              return 'incomplete_evidence' unless costs.is_a?(Hash) && bounds.is_a?(Hash)
              return 'incomplete_evidence' unless %i[output_tokens max_output_tokens max_revisions provider_calls].all? do |key|
                costs[key].is_a?(Integer) && costs[key] >= 0
              end
              return 'incomplete_evidence' unless %i[max_output_tokens max_revisions].all? { |key| bounds[key].is_a?(Integer) && bounds[key] >= 0 }

              'bounds_exceeded' if costs[:output_tokens] > bounds[:max_output_tokens] ||
                                   costs[:max_revisions] > bounds[:max_revisions]
            end

            def checksum?(value) = value.is_a?(String) && value.match?(DIGEST)
            def digest(value:) = Digest::SHA256.hexdigest(json_dump(value))
            def rejected(reason) = { success: false, status: :rejected, reason: reason }
          end
        end
      end
    end
  end
end
