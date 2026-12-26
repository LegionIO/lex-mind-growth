# frozen_string_literal: true

require 'legion/extensions/mind_growth/settings'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module SuccessorSettings
          extend Legion::Settings::Helper

          # A nil layer breaks recursive hash merging and array union between
          # jobs. Keep enrollment, adoption and actor controls in the outer scope.
          def self.with_job(job:)
            policy = job.fetch(:local_verification).slice(:enabled, :input_action, :request, :repair)
            projection = { canary: job.fetch(:canary), local_verification: policy }
            reset = { canary: nil, local_verification: { request: nil, repair: nil } }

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

                yield
              end
            end
          end
        end
      end
    end
  end
end
