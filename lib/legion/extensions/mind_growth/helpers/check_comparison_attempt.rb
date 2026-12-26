# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/growth_source_status'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/helpers/selected_baseline_custody'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Host-only context for the existing repair reservation. The common
        # task parent and the loaded host implementation remain separate.
        class CheckComparisonAttempt
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          ENROLLMENT_FIELDS = %i[arm_id case_id common_pins parent reset_sha256 selected_reference].freeze
          CONTEXT_FIELDS = %i[arm_id case_id common_pins implementation loaded parent producer_pid reset_sha256 schema_version].freeze
          REFERENCE_FIELDS = %i[generation_id manifest_sha256 selection_id worker_id].freeze
          SOURCE_ROW_FIELDS = %i[method owner path sha256].freeze
          SOURCE_ROW_TEXT_FIELDS = %i[method owner path].freeze

          def prepare(enrollment:, **)
            return unless enrollment?(enrollment: enrollment)

            parent = authenticated_parent(reference: enrollment[:parent])
            return unless parent && reset_sha256(parent: parent) == enrollment[:reset_sha256]
            return unless digest(common_pins(parent: parent)) == digest(enrollment[:common_pins])

            reference = enrollment[:selected_reference]
            return unless proposer_reference?(reference: reference, parent: parent)

            state = proposer_snapshot(reference: reference, current: true)
            loaded = reference ? LocalAdoption.loaded : baseline_observation(state: state)
            return unless state && loaded_matches?(state: state, loaded: loaded, pid: ::Process.pid)

            context = enrollment.except(:selected_reference).merge(
              schema_version: 1, implementation: state.except(:sources),
              loaded: loaded.slice(:loaded, :pid, :reference, :source_set_sha256, :loaded_sources),
              producer_pid: ::Process.pid
            )
            immutable(context)
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :prepare_check_comparison_attempt)
            nil
          end

          def valid?(context:, parent:, **)
            return false unless parent.is_a?(Hash)
            return false unless context_shape?(context: context, parent: parent)

            implementation = context[:implementation]
            return false unless implementation.is_a?(Hash) && implementation.key?(:reference)
            return false unless proposer_reference?(reference: implementation[:reference], parent: parent)

            state = proposer_snapshot(reference: implementation[:reference], current: false)
            !state.nil? && digest(state.except(:sources)) == digest(implementation) &&
              loaded_matches?(state: state, loaded: context[:loaded], pid: context[:producer_pid])
          end

          def context_shape?(context:, parent:)
            return false unless context.is_a?(Hash) && context.keys.sort == CONTEXT_FIELDS && context[:schema_version] == 1
            return false unless identifier?(context[:case_id]) && identifier?(context[:arm_id]) && context[:common_pins].is_a?(Hash)
            return false unless parent_reference(parent: parent) == context[:parent] && reset_sha256(parent: parent) == context[:reset_sha256]

            context[:producer_pid].is_a?(Integer) && context[:producer_pid].positive? &&
              digest(common_pins(parent: parent)) == digest(context[:common_pins])
          end

          def authenticated_parent(reference:, **)
            return unless evaluation_reference?(reference: reference)

            proof = CandidateVerification.new.execution_evidence(**reference.slice(:kind, :id))
            return unless proof.is_a?(Hash) && parent_reference(parent: proof) == reference
            return unless proof[:classification] == 'independent_baseline' && proof[:approved] == false
            return unless proof[:limits].is_a?(Hash) && proof[:repair].is_a?(Hash)
            return unless proof.dig(:counts, :failures).is_a?(Integer) && proof[:counts][:failures].positive?
            return unless task_sources?(parent: proof) && ordinary_input?(parent: proof)

            proof
          end

          def reset_sha256(parent:, **)
            return unless parent.is_a?(Hash) && task_sources?(parent: parent)

            value = parent.slice(:request, :scope, :limits, :repair, :review_policy).merge(
              parent: parent_reference(parent: parent), source_digests: parent[:sources].to_h { |path, source| [path.to_s, sha(source)] }
            )
            digest(value)
          end

          def parent_reference(parent:, **) = parent.slice(:kind, :id, :record_sha256)

          def common_pins(parent:, **)
            { limits: parent[:limits], repair: parent[:repair]&.except(:scope), review_policy: parent[:review_policy], runner_sha256: parent[:runner_sha256] }
          end

          def mechanism_bound?(context:, binding:, **)
            observed = context.dig(:loaded, :loaded_sources)
            return false unless observed.is_a?(Hash) && binding[:input_mechanism].is_a?(Hash)

            { LocalAdoption::TARGET => :location_input, LocalAdoption::FEEDBACK_TARGET => :feedback_input }.all? do |path, method|
              loaded = observed[path] || observed[path.to_sym]
              actual = binding[:input_mechanism][method]
              loaded.is_a?(Hash) && actual.is_a?(Hash) && actual[:path] == loaded[:path] && actual[:sha256] == loaded[:sha256]
            end
          end

          def digest(value, **) = sha(json_dump(canonical(value)))

          private

          def enrollment?(enrollment:)
            enrollment.is_a?(Hash) && enrollment.keys.sort == ENROLLMENT_FIELDS &&
              identifier?(enrollment[:case_id]) && identifier?(enrollment[:arm_id]) && enrollment[:common_pins].is_a?(Hash) &&
              evaluation_reference?(reference: enrollment[:parent]) && checksum?(enrollment[:reset_sha256]) &&
              (enrollment[:selected_reference].nil? || reference?(reference: enrollment[:selected_reference]))
          end

          def proposer_reference?(reference:, parent:)
            return true if reference.nil?

            reference?(reference: reference) && (!parent.key?(:selected_baseline) || parent.dig(:selected_baseline, :reference) == reference)
          end

          def proposer_snapshot(reference:, current:)
            reader = LocalAdoption.new
            reference ? reader.snapshot(reference: reference, current: current) : reader.baseline_snapshot
          end

          # A baseline worker may deliberately skip selection. Observe the two
          # bound Ruby methods, not the current pointer of the target worker.
          def baseline_observation(state:)
            return unless state && state[:reference].nil?

            observation = GrowthSourceStatus.new.capture
            return unless observation[:status] == :baseline && observation[:pid] == ::Process.pid

            receipt = observation[:adoption]
            if receipt
              return unless receipt[:loaded] == false && receipt[:pid] == ::Process.pid && receipt[:reference].nil? &&
                            receipt[:generation_id].nil?
              return unless receipt[:status].to_s == 'baseline' && receipt[:source_set_sha256] == state[:source_set_sha256]
            end

            { loaded: false, pid: observation[:pid], reference: nil, source_set_sha256: state[:source_set_sha256],
              loaded_sources: observation[:methods].transform_values { |row| row.slice(*SOURCE_ROW_FIELDS) } }
          end

          def evaluation_reference?(reference:)
            reference.is_a?(Hash) && reference.keys.sort == %i[id kind record_sha256] && reference[:kind] == 'evaluation' &&
              checksum?(reference[:id]) && checksum?(reference[:record_sha256])
          end

          def reference?(reference:)
            reference.is_a?(Hash) && reference.keys.sort == REFERENCE_FIELDS && identifier?(reference[:worker_id]) &&
              %i[generation_id manifest_sha256 selection_id].all? { |key| checksum?(reference[key]) }
          end

          def task_sources?(parent:)
            sources = parent[:sources]
            sources.is_a?(Hash) && sources.size == 1 && sources.values.all? { |source| source.is_a?(String) && !source.empty? } &&
              sources.keys.map(&:to_s) == [parent.dig(:request, :path)]
          end

          def ordinary_input?(parent:)
            request = parent[:request]
            scope = parent.dig(:repair, :scope)
            return false unless request.is_a?(Hash) && scope.is_a?(Hash)
            return false if request.key?(:task_context) || request.key?(:rejected_history)
            return false unless valid_local_context?(parent: parent, request: request, scope: scope)
            return false unless selected_target?(parent: parent, request: request)

            parent.dig(:execution, :stages, :specs) in { passed: false, exit_code: 1 }
          end

          def selected_target?(parent:, request:)
            return !parent.key?(:selected_baseline) unless request.key?(:selected_baseline)
            return false unless request[:mode] == 'baseline' && request[:source_layout] == 'canonical' && reference?(reference: request[:selected_baseline])

            snapshot = LocalAdoption.new.snapshot(reference: request[:selected_baseline], current: false)
            metadata = SelectedBaselineCustody.new.metadata(snapshot: snapshot)
            return false unless metadata && metadata[:reference] == request[:selected_baseline] && digest(metadata) == digest(parent[:selected_baseline])

            snapshot[:sources].fetch(request[:path], nil) == parent[:sources].values.first
          end

          def valid_local_context?(parent:, request:, scope:)
            return true unless scope.key?(:local_context)
            return false unless request[:source_layout] == 'canonical' && request.key?(:selected_baseline)

            points = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new.descriptors(
              sources: parent[:sources].transform_keys(&:to_s), scope: scope
            )
            points.is_a?(Array) && !points.empty? && points.size == scope[:statements].size &&
              points.map { |point| point[:method] }.uniq.one?
          rescue ArgumentError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :validate_comparison_local_context)
            false
          end

          def loaded_matches?(state:, loaded:, pid:)
            return false unless loaded.is_a?(Hash) && loaded[:loaded] == !state[:reference].nil? && loaded[:pid] == pid
            return false unless loaded[:reference] == state[:reference] && loaded[:source_set_sha256] == state[:source_set_sha256]

            observed = loaded[:loaded_sources]
            digests = state[:source_digests]
            return false unless observed.is_a?(Hash) && digests.is_a?(Hash)
            return false unless observed.keys.map(&:to_s).sort == digests.keys.map(&:to_s).sort

            observed.all? do |path, row|
              source_row_matches?(row: row, digests: digests, path: path) && (state[:reference] || baseline_row?(path: path.to_s, row: row))
            end
          end

          def baseline_row?(path:, row:)
            feature = GrowthSourceStatus::FEATURES[path]
            feature && row[:owner] == feature[:owner] && row[:method] == feature[:method].to_s &&
              row[:path] == File.expand_path(File.basename(path), __dir__)
          end

          def source_row_matches?(row:, digests:, path:)
            return false unless row.is_a?(Hash) && row.keys.sort == SOURCE_ROW_FIELDS
            return false unless SOURCE_ROW_TEXT_FIELDS.all? { |key| row[key].is_a?(String) && !row[key].empty? }

            row[:sha256] == (digests[path] || digests[path.to_s])
          end

          def immutable(value)
            copy = json_load(json_dump(value))
            deep_freeze(copy)
          end

          def deep_freeze(value)
            if value.is_a?(Hash)
              value.each do |key, item|
                deep_freeze(key)
                deep_freeze(item)
              end
            end
            value.each { |item| deep_freeze(item) } if value.is_a?(Array)
            value.freeze
          end

          def canonical(value)
            case value
            when Hash then value.to_h { |key, item| [key.to_s, canonical(item)] }.sort.to_h
            when Array then value.map { |item| canonical(item) }
            else value
            end
          end

          def identifier?(value) = value.is_a?(String) && value.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z/)
          def checksum?(value) = value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)
          def sha(value) = Digest::SHA256.hexdigest(value)
        end
      end
    end
  end
end
