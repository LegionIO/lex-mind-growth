# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # The frozen trial verdict. Eval owns this receipt: it records the
        # scored result of one successor trial against the frozen retention
        # rule, bound to the same parent and exact implementation digests that
        # the durable retention decision later consumes. A verdict is written
        # once and never rewritten; retention cannot change it.
        class TrialVerdict
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          VERDICT_RECEIPT = 'trial-verdict.json'
          OUTCOMES = %w[win no_win].freeze
          DIGEST = /\A[0-9a-f]{64}\z/
          BOOLEANS = [true, false].freeze

          class << self
            include Legion::JSON::Helper
            include Legion::Logging::Helper

            def freeze!(root:, rule_digest:, parent:, subject_implementation_sha256:, # rubocop:disable Metrics/ParameterLists
                        control_implementation_sha256:, case_results:, route:, limits:,
                        winner_panel: nil, assistance_cost: nil, owner: 'eval')
              return rejected(:invalid_rule_digest) unless checksum?(rule_digest)
              return rejected(:invalid_parent) unless parent_reference?(parent)
              return rejected(:invalid_implementation_digest) unless checksum?(subject_implementation_sha256) &&
                                                                     checksum?(control_implementation_sha256)
              return rejected(:invalid_route) unless valid_route?(route)
              return rejected(:invalid_limits) unless valid_limits?(limits)

              native = validate_native(case_results: case_results)
              return native unless native[:success]

              panel = validate_panel(winner_panel: winner_panel)
              return panel unless panel[:success]

              bounds = validate_bounds(assistance_cost: assistance_cost, limits: limits)
              return bounds unless bounds[:success]

              outcome = native[:passed] && panel[:passed] && bounds[:passed] ? 'win' : 'no_win'

              payload = {
                schema_version: 1, owner: owner, rule_digest: rule_digest, parent: parent,
                subject_implementation_sha256: subject_implementation_sha256,
                control_implementation_sha256: control_implementation_sha256,
                case_results: case_results, winner_panel: winner_panel,
                assistance_cost: assistance_cost, route: route, limits: limits, outcome: outcome
              }
              payload[:verdict_id] = Digest::SHA256.hexdigest(json_dump(payload))

              root_path = ::File.realpath(root)
              path = ::File.join(root_path, VERDICT_RECEIPT)
              return rejected(:verdict_already_frozen) if ::File.exist?(path)

              ::File.open(path, ::File::WRONLY | ::File::CREAT | ::File::EXCL | ::File::NOFOLLOW, 0o600) do |file|
                file.write(json_dump(payload))
                file.flush
                file.fsync
              end
              { success: true, status: :frozen, outcome: outcome, verdict_id: payload[:verdict_id],
                verdict_sha256: Digest::SHA256.file(path).hexdigest, path: path }
            rescue Errno::EEXIST => e
              handle_exception(e, level: :warn, operation: :freeze_trial_verdict)
              rejected(:verdict_already_frozen)
            rescue IOError, SystemCallError, Legion::JSON::ParseError, ArgumentError => e
              handle_exception(e, level: :warn, operation: :freeze_trial_verdict)
              rejected(:verdict_unavailable)
            end

            def read(root:)
              root_path = ::File.realpath(root)
              path = ::File.join(root_path, VERDICT_RECEIPT)
              return nil unless ::File.file?(path) && ::File.realpath(path) == path

              payload = json_load(::File.binread(path))
              return nil unless payload.is_a?(Hash) && OUTCOMES.include?(payload[:outcome]) && checksum?(payload[:verdict_id])

              payload.merge(verdict_sha256: Digest::SHA256.file(path).hexdigest)
            rescue IOError, SystemCallError, Legion::JSON::ParseError => _e
              nil
            end

            def intact?(root:, verdict_sha256:)
              return false unless checksum?(verdict_sha256)

              verdict = read(root: root)
              verdict.is_a?(Hash) && verdict[:verdict_sha256] == verdict_sha256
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

            def validate_native(case_results:)
              return rejected(:invalid_case_results) unless case_results.is_a?(Array) && !case_results.empty?

              valid = case_results.all? do |row|
                row.is_a?(Hash) && row[:case_id].is_a?(String) && !row[:case_id].empty? &&
                  BOOLEANS.include?(row[:subject_passed]) &&
                  BOOLEANS.include?(row[:stronger_control_passed]) &&
                  BOOLEANS.include?(row[:prior_positives_preserved])
              end
              return rejected(:invalid_case_results) unless valid

              preserved = case_results.all? { |row| row[:prior_positives_preserved] }
              lead = case_results.count { |row| row[:subject_passed] && !row[:stronger_control_passed] }
              { success: true, passed: preserved && lead >= 1 }
            end

            def validate_panel(winner_panel:) # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
              return { success: true, passed: true } if winner_panel.nil?
              return rejected(:invalid_winner_panel) unless winner_panel.is_a?(Hash) && winner_panel[:status] == 'scored'

              rows = winner_panel[:case_results]
              return rejected(:invalid_winner_panel) unless rows.is_a?(Array) && !rows.empty?

              rows.all? do |row|
                row.is_a?(Hash) && row[:case_id].is_a?(String) &&
                  BOOLEANS.include?(row[:subject_passed]) &&
                  BOOLEANS.include?(row[:g0_passed]) &&
                  BOOLEANS.include?(row[:unchanged_passed]) &&
                  row[:protected_losses].is_a?(Integer) && row[:protected_losses] >= 0
              end

              g0_lead = rows.count { |row| row[:subject_passed] && !row[:g0_passed] }
              unchanged_lead = rows.count { |row| row[:subject_passed] && !row[:unchanged_passed] }
              total_losses = rows.sum { |row| row[:protected_losses] }
              { success: true, passed: g0_lead >= 2 && unchanged_lead >= 2 && total_losses.zero? }
            end

            def validate_bounds(assistance_cost:, limits:)
              return { success: true, passed: true } if assistance_cost.nil?
              return rejected(:invalid_assistance_cost) unless assistance_cost.is_a?(Hash) &&
                                                               assistance_cost[:output_tokens].is_a?(Integer) &&
                                                               assistance_cost[:revisions].is_a?(Integer)

              within = assistance_cost[:output_tokens] <= limits[:output_tokens] &&
                       assistance_cost[:revisions] <= limits[:max_revisions]
              { success: true, passed: within }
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
