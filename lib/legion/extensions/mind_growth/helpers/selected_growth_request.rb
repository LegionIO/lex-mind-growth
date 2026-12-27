# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/helpers/selected_baseline_custody'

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

          def resolve(request:, **)
            return held(:invalid_selected_job_request) unless request.is_a?(Hash)
            return unchanged(request) unless enrolled? || request.key?(:selected_baseline)
            return held(:selected_source_policy_required) unless enrolled?

            loaded = LocalAdoption.loaded
            return unchanged(request) if baseline_worker?(loaded: loaded) && !request.key?(:selected_baseline)
            return held(:selected_source_not_loaded) unless selected_worker?(loaded: loaded)

            reference = loaded[:reference]
            return held(:selected_source_reference_mismatch) unless reference_matches?(request: request, reference: reference)

            snapshot = LocalAdoption.new.snapshot(reference: reference, current: true)
            metadata = SelectedBaselineCustody.new.metadata(snapshot: snapshot)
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
            return held(:selected_source_not_loaded) unless loaded.is_a?(Hash) && loaded[:loaded] == true &&
                                                            loaded[:pid] == ::Process.pid && loaded[:reference].is_a?(Hash)

            snapshot = LocalAdoption.new.snapshot(reference: loaded[:reference], current: true)
            custody = SelectedBaselineCustody.new
            metadata = custody.metadata(snapshot: snapshot)
            return held(:selected_source_changed) unless metadata && custody.successor_source?(loaded: loaded, metadata: metadata)
            return held(:selected_source_changed) unless loaded_matches?(loaded: loaded, metadata: metadata)

            request = successor_request(policy: policy, loaded: loaded, metadata: metadata)
            return held(:invalid_successor_request) unless request

            resolved = resolve(request: request)
            return held(resolved[:reason]) unless resolved[:success]

            request = resolved[:request]

            canary = policy[:canary]
            repair = policy[:repair]
            source = snapshot[:sources].fetch(request[:path])
            points = CandidateRepairScope.new.descriptors(sources: { request[:path] => source }, scope: repair[:scope])
            return held(:unsupported_successor_scope) unless successor_scope?(canary: canary, request: request,
                                                                              scope: repair[:scope], points: points)

            verifier = CandidateVerification.new
            return held(:invalid_successor_request) unless verifier.send(:valid_request?, request: request)

            { success: true, job: { canary: canary, local_verification: { enabled: true, input_action: 'dispatch',
                                                                          request: request, repair: repair } } }
          rescue KeyError, TypeError, ArgumentError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :successor_selected_growth_request)
            held(:invalid_successor_request)
          end

          private

          def valid_successor_policy?(policy:)
            return false unless policy.is_a?(Hash) && policy.keys.sort == %i[canary cases repair request]

            canary = policy[:canary]
            request = policy[:request]
            repair = policy[:repair]
            canary.is_a?(Hash) && canary[:source] == 'operator' && canary[:repository].is_a?(String) &&
              canary[:base_revision].is_a?(String) && canary[:objective].is_a?(String) &&
              canary[:files].is_a?(Array) && canary[:files].size == 1 && canary[:files].first.is_a?(Hash) &&
              canary[:comparison] == 'static_public_interface' && request.is_a?(Hash) && repair_policy?(repair: repair) &&
              policy[:cases].is_a?(Array)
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

            target = policy[:canary][:files].first[:path]
            feedback_target = contract_feedback_target(feature_set: metadata[:feature_set])
            return unless feedback_target && target == feedback_target && metadata[:source_digests].key?(target)

            source_root = selected_source_root(loaded: loaded, target: target, metadata: metadata)
            return unless source_root

            identity = Digest::SHA256.hexdigest(json_dump([template, loaded[:reference]]))
            request = template.merge(mode: 'baseline', source_layout: 'canonical', source_root: source_root,
                                     path: target, selected_baseline: loaded[:reference],
                                     trial_id: "b-#{identity[0, 32]}", run_id: "b-#{identity[32, 32]}")
            json_load(json_dump(request))
          end

          def contract_feedback_target(feature_set:)
            return unless feature_set.is_a?(String)

            ApprovedSourceSet.features(feature_set: feature_set).fetch('feedback')[:path]
          rescue ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :debug, operation: :contract_feedback_target)
            nil
          end

          def selected_source_root(loaded:, target:, metadata:)
            row = loaded[:loaded_sources]&.[](target) || loaded[:loaded_sources]&.[](target.to_sym)
            path = row.is_a?(Hash) ? row[:path] : nil
            return unless path.is_a?(String) && path.end_with?("/#{target}") &&
                          row[:sha256] == metadata[:source_digests][target]

            path.delete_suffix("/#{target}")
          end

          def successor_scope?(canary:, request:, scope:, points:)
            return false unless canary[:files] == [{ path: request[:path], sha256: scope[:source_sha256] }]
            return false unless scope[:path] == request[:path] && scope[:task] == canary[:objective]
            return false unless points.is_a?(Array) && points.any?

            points.all? { |point| point[:method] == 'feedback_input' }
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
            metadata.all? { |key, value| loaded[key] == value }
          end

          def fresh_job?(request:, metadata:)
            ids = metadata[:authorities].values.filter_map { |entry| entry[:verification_id] }.uniq
            return false if ids.empty?

            ids.all? do |id|
              record = CandidateVerification.new.verified(verification_id: id)
              prior = record&.dig(:binding, :request)
              prior.is_a?(Hash) && request.values_at(:trial_id, :run_id) != prior.values_at(:trial_id, :run_id)
            end
          end

          def existing_job_matches?(request:)
            workspace = BuildWorkspace.new.resolve
            return false unless workspace[:success]

            reader = CandidateVerification.new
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
