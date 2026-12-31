# frozen_string_literal: true

require 'legion/extensions/mind_growth/settings'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module SuccessorSettings
          extend Legion::Settings::Helper

          # Pinned generation needs the native logical route and terminal
          # receipt API. Ordinary unpinned model work keeps its existing API.
          def self.pinned_generation_supported?(route:)
            return true unless Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.pinned_route?(
              route: route, policy: 'enrollment_pinned_v1'
            )

            producer = Gem.loaded_specs['legion-llm']
            producer && producer.version >= Gem::Version.new('0.16.91')
          end

          # A host that enables review but specifies no reviewer can use the
          # enrolled lane. Never replace an explicit, incompatible review policy.
          def self.review_policy(route:, limit:)
            validation = Legion::Settings.dig(:codegen, :self_generate, :validation)
            enrollment = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment
            return validation if enrollment.review_pinned?(validation: validation, route: route, limit: limit)
            return unless validation in { run_specs: true, llm_review: true }
            return if validation.key?(:review_models) || validation.fetch(:review_k, 1) != 1
            return unless enrollment.pinned_route?(route: route, policy: 'enrollment_pinned_v1') && limit.is_a?(Integer) && limit.positive?

            validation.merge(review_k: 1, review_models: [route.merge(maximum_attempts: 1, max_tokens: limit)])
          end

          # A nil layer breaks recursive hash merging and array union between
          # jobs. Keep enrollment, adoption and actor controls in the outer scope
          # unless the job carries its own authenticated contract policy.
          def self.with_job(job:)
            policy = job.fetch(:local_verification).slice(:enabled, :input_action, :request, :repair)
            projection = { canary: job.fetch(:canary), local_verification: policy }
            reset = { canary: nil, local_verification: { request: nil, repair: nil } }
            controls = { llm: { structured_output: { retry_on_parse_failure: false, max_retries: 0 } } }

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
              validation = review_policy(route: policy.dig(:enrollment, :route), limit: job.dig(:canary_limits, :output_tokens))
              controls[:codegen] = { self_generate: { validation: validation } } if validation
            end

            Legion::Settings.with_overlay(extensions: { mind_growth: reset }) do
              Legion::Settings.with_overlay(extensions: { mind_growth: projection }, **controls) do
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
