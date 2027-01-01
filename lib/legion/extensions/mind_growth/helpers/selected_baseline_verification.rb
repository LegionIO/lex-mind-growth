# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/selected_baseline_custody'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        module SelectedBaselineVerification
          def selected_baseline_snapshot(request:, current:)
            return unless request.is_a?(Hash) && request.key?(:selected_baseline)

            require 'legion/extensions/mind_growth/helpers/local_adoption'
            reader = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new
            return unless reader.respond_to?(:snapshot)

            reader.snapshot(reference: request[:selected_baseline], current: current)
          end

          def prepare_selected_baseline(execution_sources:)
            @selected_baseline = nil
            return { success: true } unless @request.key?(:selected_baseline)

            snapshot = selected_baseline_snapshot(request: @request, current: true)
            custody = Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new
            return refused(reason: :invalid_selected_baseline) unless custody.sources_match?(sources: execution_sources, snapshot: snapshot)

            @selected_baseline = custody.metadata(snapshot: snapshot)
            { success: true }
          end

          def selected_dependency_sources
            snapshot = selected_baseline_snapshot(request: @request, current: true)
            return unless Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.metadata(snapshot: snapshot)

            sources = snapshot[:sources].except(@request[:path])
            return unless sources.size + @sources.size <= @limits[:max_files]
            return if sources.values.sum(&:bytesize) + @sources.values.sum(&:bytesize) > @limits[:input_bytes]

            sources.to_h { |path, source| [path, { source: source, sha256: snapshot[:source_digests].fetch(path) }] }
          end

          def selected_baseline_current?
            return true unless @request.key?(:selected_baseline)

            snapshot = selected_baseline_snapshot(request: @request, current: true)
            actual = Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.metadata(snapshot: snapshot)
            actual && @selected_baseline && digest(value: actual) == digest(value: @selected_baseline)
          end

          def selected_record_custody?(record:, kind:, current: false)
            request = record.dig(:binding, :request)
            snapshot = selected_baseline_snapshot(request: request, current: current)
            Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.valid?(record: record, kind: kind, snapshot: snapshot)
          end

          def selected_parent_custody?(binding:, parent:)
            Legion::Extensions::MindGrowth::Helpers::SelectedBaselineCustody.new.parent?(binding: binding, parent: parent)
          end
        end
      end
    end
  end
end
