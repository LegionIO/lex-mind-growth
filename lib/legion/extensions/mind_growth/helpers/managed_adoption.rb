# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/project_custody'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Uses the existing exact verification pin and publication lock.
        # A ready descriptor contains inert bytes; Exec alone invokes them.
        module ManagedAdoption
          include Legion::Extensions::MindGrowth::Helpers::ProjectCustody

          private

          def managed_policy_requested?(policy:, **)
            return false unless policy.is_a?(Hash) && policy[:mode] == 'explicit' && policy[:feature_set].is_a?(String)
            return false unless checksum?(value: policy[:verification_id])

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return false unless workspace[:success]

            path = File.join(workspace[:path], "verification-record-#{policy[:verification_id]}.json")
            return false unless File.file?(path)

            record = json_load(read!(path: path))
            record.is_a?(Hash) && record[:schema_version] == 2 && record[:record_kind] == 'managed_qualification' &&
              record[:verification_id] == policy[:verification_id] &&
              Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.canonical_digest(value: record.except(:verification_id)) == policy[:verification_id]
          end

          def unavailable_managed_descriptor(policy:, reason: :owner_context_unavailable, **)
            result = { success: false, loaded: false, descriptor_ready: false, status: :held, reason: reason,
                       worker_id: policy[:worker_id], pid: ::Process.pid }
            self.class.record_loaded(result: result)
            result
          end

          def managed_policy_record(policy:, recovery:, **)
            return unless policy.is_a?(Hash) && policy[:mode] == 'explicit' && policy[:feature_set].is_a?(String)
            return unless checksum?(value: policy[:verification_id])

            verifier = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
            record = if recovery
                       verifier.source_verification(verification_id: policy[:verification_id])
                     else
                       verifier.source_verified(verification_id: policy[:verification_id])
                     end
            record if record.is_a?(Hash) && record[:record_kind] == 'managed_qualification' && record[:qualified] == true
          end

          def managed_owner_context?(**)
            project_request_reader[:success] == true
          end

          def rejected_managed_descriptor(error:, policy:, **)
            handle_exception(error, level: :warn, operation: :load_managed_generation)
            unavailable_managed_descriptor(policy: policy, reason: :managed_source_unavailable)
          end

          def managed_release_policy?(**)
            @managed_record.is_a?(Hash) && @managed_record[:record_kind] == 'managed_qualification' &&
              @policy[:mode] == 'explicit' && @managed_record[:verification_id] == @policy[:verification_id]
          end

          def managed_generation?(manifest:, **)
            manifest.dig(:source_set, :schema_version) == 2 && manifest.dig(:source_set, :execution_descriptor).is_a?(Hash)
          end

          def load_selected_source_set(managed:, **)
            if managed && !current_managed_parent?(state: current_source_set(pointer: selection))
              return unavailable_managed_descriptor(policy: @policy, reason: :current_qualification_unavailable)
            end

            result = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.deep_freeze(load_source_set)
            self.class.record_loaded(result: result)
            result
          end

          def load_managed_descriptor(pointer:, state:, selected_pointer:, **)
            manifest = source_set_manifest(pointer: pointer)
            descriptor = manifest[:source_set][:execution_descriptor]
            source_set_reject!('The selected execution descriptor is invalid') unless managed_execution_descriptor?(descriptor: descriptor)
            source_set_reject!('The selected generation changed before descriptor publication') unless selection == selected_pointer

            source_set_evidence(pointer: pointer, state: state, status: :descriptor_ready).merge(
              loaded: false, descriptor_ready: true, execution_descriptor: descriptor,
              execution_source_set_digest: descriptor[:source_set_digest], pid: ::Process.pid
            )
          end

          def managed_execution_descriptor?(descriptor:, **)
            require 'legion/extensions/exec/helpers/source_manifest'
            return false unless descriptor.is_a?(Hash) && descriptor[:manifest].is_a?(Hash) && descriptor[:runtime].is_a?(Hash)

            limits = descriptor[:limits]
            required = %i[max_files source_bytes input_bytes timeout_seconds output_bytes]
            return false unless limits.is_a?(Hash) && required.all? { |key| limits[key].is_a?(Integer) && limits[key].positive? }

            source = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: descriptor[:manifest])
            source.valid?(limits: limits, adapter: descriptor[:runtime][:adapter]) && source.source_set_digest == descriptor[:source_set_digest]
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :read_managed_execution_descriptor)
            false
          end

          def current_managed_parent?(state:, **)
            state[:authorities].values.all? do |descriptor|
              descriptor[:kind] == 'baseline' || source_set_authority.verified(verification_id: descriptor[:verification_id], recovery: false)
            end
          end
        end
      end
    end
  end
end
