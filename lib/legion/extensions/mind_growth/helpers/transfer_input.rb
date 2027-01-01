# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/comparison_baseline'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'
require 'legion/settings/helper'
require 'legion/extensions/mind_growth/helpers/transfer_worker'
require 'legion/extensions/mind_growth/helpers/sibling_transfer_entry'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # The caller has authenticated one implementation, not an arm label.
        # Resolve the selected practice and the case's independent grade here;
        # neither the control catalogue nor the host's policy crosses the pipe.
        class TransferInput
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          extend Legion::Logging::Helper

          FEATURE_SET_FALLBACK = 'mind_growth_context_v1'

          # Match the complete role pair to a native child protocol. A method
          # name alone cannot make an unrelated owner transfer-compatible.
          def self.transfer_compatible?(feature_set:)
            !Legion::Extensions::MindGrowth::Helpers::TransferWorker.contract_version_for_feature_set(feature_set: feature_set).nil?
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :transfer_compatible)
            false
          end

          def initialize(root:)
            @root = root
            @attempt = Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new
          end

          def build(source:, implementation_sha256:, case_id:, baseline:, control:, parent:, current:)
            return held unless source.is_a?(String) && !source.empty? && Digest::SHA256.hexdigest(source) == implementation_sha256

            job = resolve(parent: parent, baseline: baseline, control: control, case_id: case_id, current: current)
            return held unless job

            Legion::Extensions::MindGrowth::Helpers::TransferWorker.new(**job).invoke(source: source, implementation_sha256: implementation_sha256) || held
          rescue ArgumentError, IOError, SystemCallError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :build_transfer_input)
            held
          end

          # Reopen the same native references, including historical selections,
          # without granting another invocation or reloading an implementation.
          def valid?(mechanism:, input_sha256:, implementation_sha256:, case_id:, baseline:, control:, parent:)
            job = resolve(parent: parent, baseline: baseline, control: control, case_id: case_id, current: false)
            return false unless job

            Legion::Extensions::MindGrowth::Helpers::TransferWorker.new(**job).valid?(mechanism: mechanism, input_sha256: input_sha256,
                                                                                      implementation_sha256: implementation_sha256)
          rescue ArgumentError, IOError, SystemCallError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_transfer_input)
            false
          end

          private

          def resolve(parent:, baseline:, control:, case_id:, current:)
            return unless valid_transfer_case?(baseline: baseline, control: control, case_id: case_id, parent: parent)

            target = transfer_parent(parent: parent)
            return unless target

            practice = selected_practice(target: target, current: current)
            return unless practice

            grade, objective = transfer_grade(baseline: baseline, control: control, case_id: case_id, parent: parent, target: target)
            return unless grade

            task = grade.slice(:source, :path, :counts, :failed_checks, :retained_checks, :raw_source_sha256).merge(
              objective: objective, id: grade[:id], method: control[:method]
            )
            job = { practice: practice, input_bytes: target.dig(:limits, :input_bytes), task: task }
            feature_set = target.dig(:selected_baseline, :feature_set)
            unless Legion::Extensions::MindGrowth::Helpers::TransferWorker.contract_version_for_feature_set(feature_set: feature_set) == :codegen_sibling_v1
              return job
            end

            # ComparisonBaseline reopened the pinned scope and independently graded
            # this client. Neither the scope nor the control catalogue crosses stdin.
            task[:public_siblings] = grade[:scope][:public_siblings]
            return unless Legion::Extensions::MindGrowth::Helpers::SiblingTransferEntry.valid_task?(task: task)

            job.merge(protected_paths: sibling_protected_paths(control: control))
          end

          def sibling_protected_paths(control:)
            package = settings.dig(:local_verification, :enrollment, :package_root)
            sealed = control.dig(:sealed_data_file, :path)
            project = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::PROJECT_ROOT
            paths = [@root]
            paths << package if package.is_a?(String)
            paths << File.dirname(sealed) if sealed.is_a?(String)
            # Private contract templates and controls must not be readable by the candidate child.
            # The helpers the child needs (sibling_repair_evidence.rb) are staged in scratch.
            paths << File.join(project, 'lib', 'legion', 'extensions', 'mind_growth', 'contract')
            paths << File.join(project, 'spec', 'support', 'growth_controls')
            home = File.expand_path('~/.legionio')
            paths << home if File.directory?(home)
            paths.select { |p| p.is_a?(String) && File.exist?(p) }.map { |p| File.realpath(p) }.uniq
          end

          def valid_transfer_case?(baseline:, control:, case_id:, parent:)
            control.is_a?(Hash) && control[:case_id] == case_id && control[:method] == 'call' &&
              baseline in { kind: 'comparison_baseline', case_id: ^case_id, parent: ^parent, id: String, **nil }
          end

          def transfer_parent(parent:)
            target = @attempt.authenticated_parent(reference: parent)
            return unless target

            feature_set = contract_feature_set(target.dig(:request, :trial_id))
            return unless feature_set && self.class.transfer_compatible?(feature_set: feature_set)

            selected = target.dig(:selected_baseline, :feature_set)
            if selected != feature_set
              versions = [selected, feature_set].map { |name| Legion::Extensions::MindGrowth::Helpers::TransferWorker.contract_version_for_feature_set(feature_set: name) }
              return if versions.include?(:codegen_sibling_v1)
            end

            expected = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: feature_set).fetch('feedback')[:path]
            target if target.dig(:request, :path) == expected
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected, IOError, SystemCallError, Legion::JSON::ParseError, KeyError => e
            handle_exception(e, level: :warn, operation: :transfer_feature_set)
            nil
          end

          def transfer_grade(baseline:, control:, case_id:, parent:, target:)
            grade = Legion::Extensions::MindGrowth::Helpers::ComparisonBaseline.new(root: @root, parent: parent).read(reference: baseline, control: control)
            return unless grade && grade[:id] == baseline[:id] && grade[:case_id] == case_id && public_grade?(grade: grade)
            return unless grade_pins_match?(grade: grade, target: target)
            return unless grade_source_match?(grade: grade, control: control)

            objective = grade_objective(grade: grade, case_id: case_id)
            objective ? [grade, objective] : nil
          end

          def grade_pins_match?(grade:, target:)
            grade[:reset_sha256] == @attempt.reset_sha256(parent: target) &&
              grade[:common_pins] == @attempt.common_pins(parent: target)
          end

          def grade_source_match?(grade:, control:)
            grade[:path] == control[:source_path] && grade[:raw_source_sha256] == control.dig(:source_file, :sha256) &&
              grade[:source].is_a?(String) && Digest::SHA256.hexdigest(grade[:source]) == grade[:raw_source_sha256]
          end

          def grade_objective(grade:, case_id:)
            scope = grade[:scope]
            return unless scope.is_a?(Hash) && scope[:objective].is_a?(String) && !scope[:objective].strip.empty?
            return if scope.key?(:case_id) && scope[:case_id] != case_id

            scope[:objective]
          end

          def public_grade?(grade:)
            counts = grade[:counts]
            failed = grade[:failed_checks]
            retained = grade[:retained_checks]
            counts.is_a?(Hash) && counts[:examples].is_a?(Integer) && counts[:examples].positive? &&
              counts[:failures].is_a?(Integer) && counts[:failures].positive? &&
              failed.is_a?(Array) && retained.is_a?(Array) && !failed.intersect?(retained) &&
              failed.all? { |id| id.is_a?(String) && !id.empty? } && retained.all? { |id| id.is_a?(String) && !id.empty? }
          end

          def selected_practice(target:, current:)
            reference = target.dig(:request, :selected_baseline)
            return unless reference.is_a?(Hash)

            snapshot = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.snapshot(reference: reference, current: current)
            metadata = Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.metadata(snapshot: snapshot)
            return unless metadata && @attempt.digest(metadata) == @attempt.digest(target[:selected_baseline])

            context, feedback = contract_targets(feature_set: metadata[:feature_set])
            return unless context && feedback
            return unless metadata.dig(:authorities, context[:path], :kind) == 'verified'

            authority = metadata.dig(:authorities, feedback[:path])
            return unless authority == { kind: 'baseline' } || authority&.[](:kind) == 'verified'

            { source: snapshot[:sources].fetch(context[:path]),
              sha256: metadata[:source_digests].fetch(context[:path]),
              a_path: context[:path], a_owner: context[:owner], a_method: context[:method],
              b_path: feedback[:path], b_owner: feedback[:owner], b_method: feedback[:method] }
          end

          # Both roles come from the authenticated selected source set. Feedback
          # can carry a verified gain retained from an earlier trial.
          def contract_targets(feature_set:)
            features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: feature_set)
            [features.fetch('context'), features.fetch('feedback')]
          rescue Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::Rejected => e
            handle_exception(e, level: :warn, operation: :transfer_contract_targets)
            nil
          end

          def held = { success: false, status: :held, reason: :transfer_input_unavailable }

          # Resolve the feature set through the shared authenticated resolver.
          # A prepared enrollment carries package_root + package_sha256 and is
          # authoritative — any mismatch raises (held by caller). Legacy
          # packages in the frozen controls directory are the fallback.
          def contract_feature_set(trial_id)
            return FEATURE_SET_FALLBACK unless trial_id.is_a?(String) && !trial_id.empty?

            enrollment = settings.dig(:local_verification, :enrollment)
            package_trial = enrollment.is_a?(Hash) && enrollment.key?(:trial_id) ? enrollment[:trial_id] : trial_id
            resolved = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.resolve_package(trial_id: package_trial, enrollment: enrollment || {})
            resolved[:feature_set]
          rescue ArgumentError, IOError, SystemCallError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :contract_feature_set)
            # A prepared enrollment that fails validation must hold, not fallback.
            enrollment&.key?(:package_root) ? nil : FEATURE_SET_FALLBACK
          end
        end
      end
    end
  end
end
