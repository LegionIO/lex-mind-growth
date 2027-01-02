# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/check_comparison_attempt'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/helpers/selected_baseline_custody'
require 'legion/extensions/mind_growth/helpers/sibling_comparison_input'
require 'legion/extensions/mind_growth/helpers/transfer_worker'
require 'legion/extensions/mind_growth/helpers/assessment_input'
require 'legion/extensions/mind_growth/helpers/managed_construction_input'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Pin the source that this fresh worker actually loaded to a new normal
        # job. A selection is not a new delivery of its producer's spent job.
        class SelectedGrowthRequest
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::JSON::Helper
          include Legion::Extensions::MindGrowth::Helpers::ManagedConstructionInput

          def resolve(request:, **)
            return held(:invalid_selected_job_request) unless request.is_a?(Hash)
            return unchanged(request) unless enrolled? || request.key?(:selected_baseline)
            return held(:selected_source_policy_required) unless enrolled?

            loaded = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded
            return unchanged(request) if baseline_worker?(loaded: loaded) && !request.key?(:selected_baseline)
            return held(:selected_source_not_loaded) unless selected_worker?(loaded: loaded)

            reference = loaded[:reference]
            return held(:selected_source_reference_mismatch) unless reference_matches?(request: request, reference: reference)

            snapshot = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.snapshot(reference: reference, current: true)
            metadata = Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.metadata(snapshot: snapshot)
            return held(:selected_source_changed) unless metadata && loaded_matches?(loaded: loaded, metadata: metadata)
            return held(:selected_producer_job_completed) unless fresh_job?(request: request, metadata: metadata)

            effective = json_load(json_dump(request.merge(selected_baseline: reference)))
            return held(:selected_job_request_changed) unless existing_job_matches?(request: effective)

            { success: true, request: effective, selected_baseline: metadata }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError => e
            handle_exception(e, level: :warn, operation: :resolve_selected_growth_request)
            held(:selected_source_unavailable)
          end

          # Build the next native baseline from the cold selected source. This
          # returns settings only; the controller owns the overlay and dispatch.
          def successor(policy:, loaded:, **)
            return held(:successor_policy_required) unless valid_successor_policy?(policy: policy)

            pid = ::Process.pid
            return held(:selected_source_not_loaded) unless loaded in { loaded: true, pid: ^pid, reference: Hash }
            return held(:selected_source_changed) unless loaded == Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded

            snapshot = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.snapshot(reference: loaded[:reference], current: true)
            custody = Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new
            metadata = custody.metadata(snapshot: snapshot)
            return held(:selected_source_changed) unless metadata && custody.successor_source?(loaded: loaded, metadata: metadata)
            return held(:selected_source_changed) unless loaded_matches?(loaded: loaded, metadata: metadata)

            if policy.key?(:input_comparison)
              version = Legion::Extensions::MindGrowth::Helpers::TransferWorker.contract_version_for_feature_set(feature_set: metadata[:feature_set])
              return held(:unsupported_successor_comparison) unless version == :codegen_sibling_v1
            end

            request = successor_request(policy: policy, loaded: loaded, metadata: metadata)
            return held(:invalid_successor_request) unless request

            resolved = resolve(request: request)
            return held(resolved[:reason]) unless resolved[:success]
            return held(:selected_source_changed) unless resolved[:selected_baseline] == metadata

            request = resolved[:request]

            canary = policy[:canary]
            repair = policy[:repair]
            return held(:unsupported_successor_scope) unless Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new.feedback_scope?(
              metadata: metadata, request: request, canary: canary, scope: repair[:scope], sources: snapshot[:sources]
            )

            verifier = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
            return held(:invalid_successor_request) unless verifier.send(:valid_request?, request: request)

            { success: true, job: { canary: canary, local_verification: { enabled: true, input_action: 'dispatch',
                                                                          request: request, repair: repair } } }
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected, KeyError, TypeError, ArgumentError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :successor_selected_growth_request)
            held(:invalid_successor_request)
          end

          private

          def valid_successor_policy?(policy:)
            return false unless policy.is_a?(Hash) && (policy.keys - [:input_comparison]).sort == %i[canary cases repair request]

            if policy.key?(:input_comparison)
              comparison = policy[:input_comparison]
              return false unless comparison in { mechanism: String, **nil }
              return false unless Legion::Extensions::MindGrowth::Helpers::SiblingComparisonInput.for_mechanism(mechanism: comparison[:mechanism])
            end

            canary_policy?(canary: policy[:canary]) && policy[:request].is_a?(Hash) &&
              repair_policy?(repair: policy[:repair]) && policy[:cases].is_a?(Array)
          end

          def canary_policy?(canary:)
            canary.is_a?(Hash) && canary[:source] == 'operator' && canary[:repository].is_a?(String) &&
              canary[:base_revision].is_a?(String) && canary[:objective].is_a?(String) &&
              canary[:files].is_a?(Array) && canary[:files].size == 1 && canary[:files].first.is_a?(Hash) &&
              canary[:comparison] == 'static_public_interface'
          end

          def repair_policy?(repair:)
            return false unless repair.is_a?(Hash) && repair.keys.sort == %i[enabled instance model provider scope seed temperature top_p]
            return false unless repair[:enabled] == true && repair[:scope].is_a?(Hash)

            %i[provider instance model].all? { |key| repair[key].nil? || (repair[key].is_a?(String) && !repair[key].empty?) } &&
              optional_sampling?(value: repair[:temperature], upper: 2) &&
              optional_sampling?(value: repair[:top_p], upper: 1, positive: true) &&
              (repair[:seed].nil? || repair[:seed].is_a?(Integer))
          end

          def optional_sampling?(value:, upper:, positive: false)
            return true if value.nil?
            return false unless value.is_a?(Numeric) && value.real? && value.finite?

            value.between?(0, upper) && (!positive || value.positive?)
          end

          def successor_request(policy:, loaded:, metadata:)
            template = policy[:request]
            forbidden = %i[edits proposal proposal_path proposal_sha256 candidate candidate_sources]
            return if template.keys.any? { |key| forbidden.include?(key) }

            target = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: metadata[:feature_set]).fetch('feedback').fetch(:path)
            return unless policy[:canary][:files].first[:path] == target && template.fetch(:path, target) == target
            return unless template.fetch(:selected_baseline, metadata[:reference]) == metadata[:reference]

            pins = settings.dig(:local_adoption, :source_scopes)
            return if pins && (!pins.is_a?(Hash) || !pins.key?(:feedback) || pins[:feedback] != template[:scope_sha256])

            source_root = selected_source_root(loaded: loaded, target: target, metadata: metadata)
            return unless source_root

            identity = Digest::SHA256.hexdigest(json_dump([template, loaded[:reference]]))
            request = template.merge(mode: 'baseline', source_layout: 'canonical', source_root: source_root,
                                     path: target, selected_baseline: loaded[:reference],
                                     trial_id: "b-#{identity[0, 32]}", run_id: "b-#{identity[32, 32]}")
            json_load(json_dump(request))
          end

          def selected_source_root(loaded:, target:, metadata:)
            observed = loaded[:loaded_sources]
            row = observed.fetch(target)
            path = row.fetch(:path)
            return unless path.end_with?("/#{target}") && row[:sha256] == metadata[:source_digests][target]

            root = path.delete_suffix("/#{target}")
            return unless root == File.expand_path(root)
            return unless metadata[:source_digests].keys.all? { |key| observed.fetch(key)[:path] == File.join(root, key) }

            root
          end

          def enrolled?
            policy = settings[:local_adoption]
            policy.is_a?(Hash) && policy[:enabled] == true && policy[:mode] == 'verified_scope' && policy[:feature_set].is_a?(String)
          end

          def baseline_worker?(loaded:)
            loaded.is_a?(Hash) && loaded[:status].to_s == 'baseline' && loaded[:generation_id].nil? &&
              loaded[:reference].nil? && loaded[:loaded] == false && loaded[:pid] == ::Process.pid
          end

          def selected_worker?(loaded:)
            loaded.is_a?(Hash) && loaded[:loaded] == true && loaded[:pid] == ::Process.pid
          end

          def reference_matches?(request:, reference:)
            !request.key?(:selected_baseline) || request[:selected_baseline] == reference
          end

          def loaded_matches?(loaded:, metadata:)
            settings.dig(:local_adoption, :feature_set) == metadata[:feature_set] && metadata.all? { |key, value| loaded[key] == value }
          end

          def fresh_job?(request:, metadata:)
            requests = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.producer_requests(reference: metadata[:reference])
            requests&.all? { |prior| request.values_at(:trial_id, :run_id) != prior.values_at(:trial_id, :run_id) }
          end

          def existing_job_matches?(request:)
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return false unless workspace[:success]

            reader = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
            Dir.glob(File.join(workspace[:path], 'evaluation-record-*.json')).all? do |path|
              id = File.basename(path).delete_prefix('evaluation-record-').delete_suffix('.json')
              next true unless id.match?(/\A[0-9a-f]{64}\z/)

              proof = reader.execution_evidence(kind: 'evaluation', id: id)
              next true unless proof && proof[:request].is_a?(Hash)
              next true unless proof[:request].values_at(:trial_id, :run_id) == request.values_at(:trial_id, :run_id)

              proof[:request] == request
            end
          end

          def unchanged(request) = { success: true, request: request }
          def held(reason) = { success: false, reason: reason }
        end
      end
    end
  end
end
