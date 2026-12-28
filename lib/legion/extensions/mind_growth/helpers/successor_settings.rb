# frozen_string_literal: true

require 'legion/extensions/mind_growth/settings'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module SuccessorSettings
          extend Legion::Settings::Helper

          # A nil layer breaks recursive hash merging and array union between
          # jobs. Keep enrollment, adoption and actor controls in the outer scope
          # unless the job carries its own authenticated contract policy.
          def self.with_job(job:)
            policy = job.fetch(:local_verification).slice(:enabled, :input_action, :request, :repair)
            projection = { canary: job.fetch(:canary), local_verification: policy }
            reset = { canary: nil, local_verification: { request: nil, repair: nil } }

            # A contract-prepared job (from for_contract) carries its own
            # enrollment, successor and local_adoption.  Reset the outer
            # entries so deep_merge cannot union stale v3 arrays/hashes
            # into the per-trial policy, then project the job's copies.
            contract_job = job.dig(:local_verification, :enrollment).is_a?(Hash)
            if contract_job
              reset[:local_verification][:enrollment] = nil
              reset[:local_verification][:successor] = nil
              reset[:local_adoption] = nil
              policy.merge!(job.fetch(:local_verification).slice(:enrollment, :successor))
              projection[:local_adoption] = job.fetch(:local_adoption)
              projection[:local_verification] = policy
              projection[:base_path] = job[:base_path] if job.key?(:base_path)
              projection[:canary_limits] = job[:canary_limits] if job.key?(:canary_limits)
            end

            Legion::Settings.with_overlay(extensions: { mind_growth: reset }) do
              Legion::Settings.with_overlay(extensions: { mind_growth: projection },
                                            llm:        { structured_output: { retry_on_parse_failure: false, max_retries: 0 } }) do
                # The loader is merged again on every read. Never execute a job
                # contaminated by a host-level canary, request or repair scope.
                active = settings
                repair_scope = policy.fetch(:repair).fetch(:scope)
                unless active[:canary] == projection[:canary] && active.dig(:local_verification, :request) == policy.fetch(:request) &&
                       active.dig(:local_verification, :repair, :scope) == repair_scope
                  raise ArgumentError, 'Growth job scopes must be request-local settings'
                end

                if contract_job && !(active.dig(:local_verification, :enrollment) == policy[:enrollment] &&
                         active.dig(:local_verification, :successor) == policy[:successor] &&
                         active.dig(:local_adoption, :feature_set) == projection[:local_adoption][:feature_set])
                  raise ArgumentError, 'Growth contract policy must not inherit outer enrollment'
                end

                yield
              end
            end
          end
        end
      end
    end
  end
end
