# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'
require 'legion/extensions/mind_growth/helpers/trial_verdict'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # The durable retention decision. Growth owns this receipt: it decides
        # whether an approved, drilled successor becomes the durable parent.
        # The decision is bound to the frozen trial verdict (Eval-owned) and
        # the frozen retention rule. A retention decision cannot rewrite the
        # verdict.
        class RetentionDecision
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          DEFAULT_RULE_PATH = ::File.join(
            Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::CONTROLS,
            'retention_rule.json'
          ).freeze
          DEFAULT_MANIFEST_PATH = ::File.join(
            Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment::CONTROLS,
            'manifest.json'
          ).freeze
          DECISION_RECEIPT    = 'retention-decision.json'
          ACTIVATION_RECEIPT  = 'retention-activation.json'
          USE_RECEIPT         = 'retention-use-confirmed.json'
          DECISIONS           = %w[retained deferred declined].freeze
          REASON_PATTERN      = /\A[a-z][a-z0-9_]{0,63}\z/
          DIGEST              = /\A[0-9a-f]{64}\z/

          class << self
            include Legion::JSON::Helper
            include Legion::Logging::Helper

            # ── Frozen retention rule ──────────────────────────────────────

            def rule(rule_path: DEFAULT_RULE_PATH)
              path = ::File.expand_path(rule_path)
              return rejected(:retention_rule_unavailable) unless ::File.file?(path) && ::File.realpath(path) == path

              content = json_load(::File.binread(path))
              return rejected(:retention_rule_unavailable) unless content.is_a?(Hash) && valid_rule?(content)

              { success: true, rule: content, rule_digest: Digest::SHA256.file(path).hexdigest, rule_path: path }
            rescue IOError, SystemCallError, Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :load_retention_rule)
              rejected(:retention_rule_unavailable)
            end

            # ── Package sealed cases ───────────────────────────────────────

            def package_cases(manifest_path: DEFAULT_MANIFEST_PATH) # rubocop:disable Metrics/CyclomaticComplexity
              path = ::File.expand_path(manifest_path)
              return rejected(:package_manifest_unavailable) unless ::File.file?(path) && ::File.realpath(path) == path

              content = json_load(::File.binread(path))
              return rejected(:package_manifest_unavailable) unless content.is_a?(Hash)

              cases = content[:cases]
              return rejected(:package_cases_unavailable) unless cases.is_a?(Array) && !cases.empty?

              ids = cases.map { |c| c[:case_id] }
              return rejected(:package_cases_unavailable) unless ids.all? { |id| id.is_a?(String) && !id.empty? } && ids.uniq.size == ids.size

              sealed = cases.to_h { |c| [c[:case_id], c.dig(:sealed_data_file, :sha256)] }
              return rejected(:sealed_case_unavailable) unless sealed.values.all? { |v| v.is_a?(String) && v.match?(DIGEST) }

              { success: true, case_ids: ids, sealed: sealed, manifest_digest: Digest::SHA256.file(path).hexdigest, manifest_path: path }
            rescue IOError, SystemCallError, Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :load_package_cases)
              rejected(:package_manifest_unavailable)
            end

            # ── Record decision ────────────────────────────────────────────

            def record(root:, decision:, reason:, parent:, subject_implementation_sha256:, # rubocop:disable Metrics/ParameterLists,Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity,Metrics/AbcSize,Metrics/MethodLength
                       route:, limits:, verdict_sha256: nil, approval_ref: nil,
                       cold_execution_ref: nil, recovery_ref: nil, package_manifest_path: nil)
              root_path = ::File.realpath(root)
              path = ::File.join(root_path, DECISION_RECEIPT)
              return rejected(:decision_already_recorded) if ::File.exist?(path)

              frozen_rule = rule
              return frozen_rule unless frozen_rule[:success]

              return rejected(:invalid_decision) unless DECISIONS.include?(decision.to_s)
              return rejected(:invalid_reason) unless reason.is_a?(String) && REASON_PATTERN.match?(reason)
              return rejected(:invalid_parent) unless parent_reference?(parent)
              return rejected(:invalid_implementation_digest) unless checksum?(subject_implementation_sha256)
              return rejected(:invalid_route) unless valid_route?(route)
              return rejected(:invalid_limits) unless valid_limits?(limits)

              verdict = nil
              if verdict_sha256
                return rejected(:invalid_verdict_digest) unless checksum?(verdict_sha256)

                verdict = Legion::Extensions::MindGrowth::Helpers::TrialVerdict.read(root: root_path)
                return rejected(:verdict_missing) unless verdict
                return rejected(:verdict_altered) unless verdict[:verdict_sha256] == verdict_sha256
                return rejected(:rule_mismatch) unless verdict[:rule_digest] == frozen_rule[:rule_digest]
                return rejected(:parent_mismatch) unless verdict[:parent] == parent
                return rejected(:implementation_mismatch) unless verdict[:subject_implementation_sha256] == subject_implementation_sha256
                return rejected(:route_or_limits_mismatch) unless verdict[:route] == route && verdict[:limits] == limits
              end

              policy = policy_check(
                frozen_rule: frozen_rule, decision: decision, reason: reason, verdict: verdict,
                root: root_path, approval_ref: approval_ref,
                cold_execution_ref: cold_execution_ref, recovery_ref: recovery_ref,
                package_manifest_path: package_manifest_path
              )
              return policy unless policy[:allowed]

              payload = {
                schema_version: 1, owner: 'growth', decision: decision, reason: reason,
                rule_digest: frozen_rule[:rule_digest], verdict_sha256: verdict_sha256,
                parent: parent, subject_implementation_sha256: subject_implementation_sha256,
                route: route, limits: limits, approval_ref: approval_ref,
                cold_execution_ref: cold_execution_ref, recovery_ref: recovery_ref,
                decided_at: ::Time.now.utc.iso8601
              }
              payload[:decision_id] = Digest::SHA256.hexdigest(json_dump(payload))
              ::File.open(path, ::File::WRONLY | ::File::CREAT | ::File::EXCL | ::File::NOFOLLOW, 0o600) do |file|
                file.write(json_dump(payload))
                file.flush
                file.fsync
              end
              { success: true, status: :recorded, decision: decision, reason: reason,
                decision_id: payload[:decision_id], path: path }
            rescue Errno::EEXIST => e
              handle_exception(e, level: :warn, operation: :record_retention_decision)
              rejected(:decision_already_recorded)
            rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError => e
              handle_exception(e, level: :warn, operation: :record_retention_decision)
              rejected(:retention_decision_unavailable)
            end

            # ── Read decision ──────────────────────────────────────────────

            def read(root:)
              root_path = ::File.realpath(root)
              path = ::File.join(root_path, DECISION_RECEIPT)
              return nil unless ::File.file?(path) && ::File.realpath(path) == path

              payload = json_load(::File.binread(path))
              return nil unless payload.is_a?(Hash) && DECISIONS.include?(payload[:decision])

              payload
            rescue IOError, SystemCallError, Legion::JSON::ParseError => _e
              nil
            end

            # ── Activate (retained only) ───────────────────────────────────

            def activate(root:, verification_id:)
              root_path = ::File.realpath(root)
              decision = read(root: root_path)
              return rejected(:decision_not_recorded) unless decision
              return rejected(:decision_not_retained) unless decision[:decision] == 'retained'
              return rejected(:invalid_verification_id) unless checksum?(verification_id)

              receipt_path = ::File.join(root_path, ACTIVATION_RECEIPT)
              if ::File.exist?(receipt_path)
                receipt = json_load(::File.binread(receipt_path))
                return { success: true, status: :already_activated, **receipt }
              end

              require 'legion/extensions/mind_growth/helpers/local_adoption'
              adoption = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new
              selected = adoption.select(verification_id: verification_id)
              return rejected(:adoption_failed) unless selected[:success] == true && %i[selected already_selected].include?(selected[:status])

              require 'legion/extensions/mind_growth/helpers/recovery_lineage'
              event = Legion::Extensions::MindGrowth::Helpers::RecoveryLineage.reselection_event(
                root: root_path, reselected_generation_id: selected[:generation_id],
                selection_ref: selected[:selected_manifest_sha256].to_s, approval_ref: verification_id
              )
              return rejected(:activation_lineage_unavailable) unless event[:success] == true

              receipt = {
                success: true, status: :activated, decision: 'retained',
                generation_id: selected[:generation_id], selection_id: selected[:selection_id],
                manifest_sha256: selected[:selected_manifest_sha256],
                ledger_event_hash: event[:event_hash], activated_at: ::Time.now.utc.iso8601
              }
              ::File.open(receipt_path, 'wx', 0o600) do |file|
                file.write(json_dump(receipt))
                file.flush
                file.fsync
              end
              receipt
            rescue IOError, SystemCallError, Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :activate_retention)
              rejected(:activation_unavailable)
            end

            # ── Confirm use in next repair ─────────────────────────────────

            def confirm_use(root:, next_repair:) # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
              root_path = ::File.realpath(root)
              decision = read(root: root_path)
              return rejected(:decision_not_recorded) unless decision
              return rejected(:decision_not_retained) unless decision[:decision] == 'retained'

              activation = read_receipt(root: root_path, name: ACTIVATION_RECEIPT)
              return rejected(:activation_missing) unless activation

              next_repair = {} unless next_repair.is_a?(Hash)
              return rejected(:invalid_next_repair) unless checksum?(next_repair[:generation_id]) &&
                                                           checksum?(next_repair[:parent_generation_id])
              return rejected(:next_repair_parent_mismatch) unless next_repair[:parent_generation_id] == activation[:generation_id]

              invocation = next_repair[:invocation]
              invocation_sha256 = next_repair[:invocation_sha256]
              return rejected(:use_invocation_missing) unless invocation.is_a?(String) && !invocation.empty? && checksum?(invocation_sha256)

              invocation_path = ::File.join(root_path, invocation)
              return rejected(:use_invocation_unverified) unless ::File.file?(invocation_path) &&
                                                                 ::File.realpath(invocation_path) == invocation_path
              return rejected(:use_invocation_unverified) unless Digest::SHA256.file(invocation_path).hexdigest == invocation_sha256

              artifact = json_load(::File.binread(invocation_path))
              return rejected(:use_invocation_unverified) unless artifact.is_a?(Hash) &&
                                                                 artifact.dig(:reference, :generation_id) == activation[:generation_id]

              path = ::File.join(root_path, USE_RECEIPT)
              return rejected(:use_already_confirmed) if ::File.exist?(path)

              payload = {
                success: true, status: 'confirmed',
                retained_generation_id: activation[:generation_id],
                next_repair_generation_id: next_repair[:generation_id],
                next_repair_parent_generation_id: next_repair[:parent_generation_id],
                invocation: invocation, invocation_sha256: invocation_sha256,
                confirmed_at: ::Time.now.utc.iso8601
              }
              ::File.open(path, 'wx', 0o600) do |file|
                file.write(json_dump(payload))
                file.flush
                file.fsync
              end
              payload
            rescue IOError, SystemCallError, Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :confirm_retention_use)
              rejected(:confirm_use_unavailable)
            end

            def gain_reported?(root:)
              root_path = ::File.realpath(root)
              decision = read(root: root_path)
              return { success: true, reported: false, reason: :no_decision } unless decision
              return { success: true, reported: false, reason: :not_retained } unless decision[:decision] == 'retained'

              activation = read_receipt(root: root_path, name: ACTIVATION_RECEIPT)
              return { success: true, reported: false, reason: :not_activated } unless activation

              use = read_receipt(root: root_path, name: USE_RECEIPT)
              return { success: true, reported: false, reason: :use_not_confirmed } unless use

              ok = use[:retained_generation_id] == activation[:generation_id] &&
                   use[:next_repair_parent_generation_id] == activation[:generation_id]
              { success: true, reported: ok, reason: ok ? :confirmed : :use_receipt_invalid }
            rescue IOError, SystemCallError, Legion::JSON::ParseError => _e
              { success: true, reported: false, reason: :unavailable }
            end

            private

            def checksum?(value) = value.is_a?(String) && value.match?(DIGEST)

            def parent_reference?(value)
              value.is_a?(Hash) && value[:kind] == 'evaluation' && checksum?(value[:id]) && checksum?(value[:record_sha256])
            end

            def valid_route?(route)
              route.is_a?(Hash) && route[:provider].is_a?(String) && !route[:provider].empty? &&
                route[:instance].is_a?(String) && !route[:instance].empty? &&
                route[:model].is_a?(String) && !route[:model].empty?
            end

            def valid_limits?(limits)
              limits.is_a?(Hash) && limits[:output_tokens].is_a?(Integer) && limits[:output_tokens].positive? &&
                limits[:max_revisions].is_a?(Integer) && limits[:max_revisions].positive?
            end

            def valid_rule?(content)
              content[:schema_version] == 1 &&
                content[:native_path].is_a?(Hash) &&
                content[:winner_confirmation].is_a?(Hash) &&
                content[:assistance_cost_bounds].is_a?(Hash) &&
                content[:decisions].is_a?(Hash)
            end

            def policy_check(frozen_rule:, decision:, reason:, verdict:, root:, # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity,Metrics/ParameterLists
                             approval_ref:, cold_execution_ref:, recovery_ref:, package_manifest_path: nil)
              rule_data = frozen_rule[:rule]
              case decision
              when 'retained'
                return rejected(:retention_requires_verdict) unless verdict
                return rejected(:retention_requires_win) unless verdict[:outcome] == 'win'
                return rejected(:retention_requires_both_stages) unless rule_data.dig(:winner_confirmation, :planned) && verdict[:winner_panel].is_a?(Hash)
                unless nonempty_string?(approval_ref) && nonempty_string?(cold_execution_ref) && nonempty_string?(recovery_ref)
                  return rejected(:retention_evidence_missing)
                end
                return rejected(:recovery_not_verified) unless recovery_verified?(root: root, reference: recovery_ref)

                evidence = verify_evidence(rule_data: rule_data, verdict: verdict, package_manifest_path: package_manifest_path)
                return evidence unless evidence[:allowed]
              when 'declined'
                return rejected(:decline_requires_verdict) unless verdict
                return rejected(:decline_requires_loss) unless verdict[:outcome] == 'no_win'

                decline_reasons = Array(rule_data.dig(:decisions, :decline_reasons))
                return rejected(:invalid_decline_reason) unless decline_reasons.include?(reason)
              when 'deferred'
                defer_reasons = Array(rule_data.dig(:decisions, :defer_reasons))
                return rejected(:invalid_defer_reason) unless defer_reasons.include?(reason)

                if reason == 'panel_unavailable_at_freeze'
                  return rejected(:defer_requires_verdict) unless verdict
                  return rejected(:defer_requires_win) unless verdict[:outcome] == 'win'
                  return rejected(:defer_requires_missing_panel) if verdict[:winner_panel].is_a?(Hash)
                end
              end
              { allowed: true }
            end

            def verify_evidence(rule_data:, verdict:, package_manifest_path:) # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity,Metrics/AbcSize
              pkg = package_manifest_path ? package_cases(manifest_path: package_manifest_path) : package_cases
              return rejected(:sealed_case_unavailable) unless pkg[:success]

              native_ids = verdict[:case_results].map { |r| r[:case_id] }.sort
              return rejected(:case_mapping_mismatch) unless native_ids == pkg[:case_ids].sort

              min_lead = rule_data.dig(:native_path, :min_case_lead) || 1
              preserved = verdict[:case_results].all? { |r| r[:prior_positives_preserved] }
              lead = verdict[:case_results].count { |r| r[:subject_passed] && !r[:stronger_control_passed] }
              return rejected(:native_lead_below_rule) unless preserved && lead >= min_lead

              panel = verdict[:winner_panel]
              panel_rows = panel[:case_results]
              additional = Array(rule_data.dig(:winner_confirmation, :additional_case_ids)).sort
              panel_ids = panel_rows.map { |r| r[:case_id] }.sort
              return rejected(:panel_case_mismatch) unless panel_ids == additional
              return rejected(:panel_not_disjoint) if panel_ids.intersect?(pkg[:case_ids])

              per_control = rule_data.dig(:winner_confirmation, :min_case_lead_per_control) || 2
              max_losses = rule_data.dig(:winner_confirmation, :protected_losses_allowed) || 0
              g0_lead = panel_rows.count { |r| r[:subject_passed] && !r[:g0_passed] }
              unchanged_lead = panel_rows.count { |r| r[:subject_passed] && !r[:unchanged_passed] }
              total_losses = panel_rows.sum { |r| r[:protected_losses] }
              return rejected(:panel_lead_below_rule) unless g0_lead >= per_control && unchanged_lead >= per_control
              return rejected(:panel_losses_exceed_rule) unless total_losses <= max_losses

              bounds = rule_data[:assistance_cost_bounds]
              if bounds.is_a?(Hash) && verdict[:assistance_cost].is_a?(Hash)
                cost = verdict[:assistance_cost]
                return rejected(:cost_bounds_exceeded) if cost[:output_tokens].is_a?(Integer) && bounds[:max_output_tokens].is_a?(Integer) &&
                                                          cost[:output_tokens] > bounds[:max_output_tokens]
                return rejected(:cost_bounds_exceeded) if cost[:revisions].is_a?(Integer) && bounds[:max_revisions].is_a?(Integer) &&
                                                          cost[:revisions] > bounds[:max_revisions]
              end

              { allowed: true }
            end

            def nonempty_string?(value) = value.is_a?(String) && !value.strip.empty?

            def recovery_verified?(root:, reference:)
              path = ::File.join(root, reference.to_s)
              return false unless ::File.file?(path) && ::File.realpath(path) == path

              value = json_load(::File.binread(path))
              value.is_a?(Hash) && value[:status].to_s == 'recovered' && value[:terminal] == true
            rescue IOError, SystemCallError, Legion::JSON::ParseError => _e
              false
            end

            def read_receipt(root:, name:)
              path = ::File.join(root, name)
              return nil unless ::File.file?(path) && ::File.realpath(path) == path

              json_load(::File.binread(path))
            rescue IOError, SystemCallError, Legion::JSON::ParseError => _e
              nil
            end

            def rejected(reason)
              { success: false, status: :rejected, reason: reason }
            end
          end
        end
      end
    end
  end
end
