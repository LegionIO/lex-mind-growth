# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/settings/helper'
require 'legion/extensions/mind_growth/helpers/canonical_eval_handoff'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # A rejected attempt is information, never permission to retry its job.
        # Every identity is restored through the native execution reader before
        # its pinned archive bytes are projected into a later episode's input.
        class RejectedRepairHistory
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          REQUEST_PINS = %i[mode path source_layout scope_sha256 spec_sha256 prelude_sha256 suite_sha256
                            verification_dependencies_sha256].freeze

          def read(reference:, parent:, **)
            require 'legion/extensions/mind_growth/helpers/candidate_verification'

            return unless reference?(reference: reference) && identity?(identity: parent, kind: 'evaluation')

            @reference = json_load(json_dump(reference))
            @identity = json_load(json_dump(parent))
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return unless workspace[:success]

            @root = workspace[:path]
            @limits = settings[:canary_limits].dup
            return unless restore_evidence && compatible_episode? && rejected_outcome?

            edits = approved_edits
            return unless edits

            facts = projection(edits: edits)
            return if json_dump(facts).bytesize > @limits[:input_bytes]

            deep_freeze(facts)
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_rejected_repair_history)
            nil
          end

          private

          def reference?(reference:)
            reference.is_a?(Hash) && reference.keys.sort == %i[id kind record_sha256] &&
              identity?(identity: reference.except(:record_sha256), kind: 'verification') && checksum?(reference[:record_sha256])
          end

          def identity?(identity:, kind:)
            identity.is_a?(Hash) && identity.keys.sort == %i[id kind] && identity[:kind] == kind && checksum?(identity[:id])
          end

          def restore_evidence
            @reader = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new
            @fresh = @reader.execution_evidence(**@identity)
            @prior = @reader.execution_evidence(**@reference.slice(:kind, :id))
            return false unless @fresh && @prior && @prior[:record_sha256] == @reference[:record_sha256]

            @record = archived(name: "verification-record-#{@reference[:id]}.json", expected: @reference[:record_sha256])
            return false unless @record && @record[:verification_id] == @reference[:id]

            admission = @record.dig(:binding, :admission)
            return false unless admission.is_a?(Hash) && identity?(identity: admission[:parent], kind: 'evaluation')

            @original = @reader.execution_evidence(**admission[:parent])
            return false unless @original

            @proposal = archived(name: "repair-#{admission[:parent][:id]}.json", expected: admission[:artifact_sha256])
            @proposal.is_a?(Hash) && @proposal[:generation_id] == admission[:generation_id]
          end

          def archived(name:, expected:)
            return unless checksum?(expected)

            path = File.join(@root, name)
            return unless File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              next unless file.stat.file? && file.stat.nlink == 1

              bytes = file.read((@limits[:input_bytes] * 8) + 1) || ''
              next if bytes.bytesize > @limits[:input_bytes] * 8 || Digest::SHA256.hexdigest(bytes) != expected

              json_load(bytes)
            end
          end

          def compatible_episode?
            return false unless @fresh[:classification] == 'independent_baseline' && @original[:classification] == 'independent_baseline'
            return false unless @prior[:classification] == 'model_generated_repair' && @fresh[:approved] == false
            return false if @identity[:id] == @original[:id] || @identity[:id] == @reference[:id]
            return false if @original[:request].key?(:rejected_history) || @prior[:request].key?(:rejected_history)
            return false unless @fresh[:request][:rejected_history] == @reference
            return false if @fresh[:request][:run_id] == @original[:request][:run_id]
            return false unless same_contract? && same_controls?

            Legion::Extensions::MindGrowth::Helpers::CanonicalEvalHandoff.new.matches_before?(
              actual: @fresh[:execution], expected: @original[:execution]
            )
          end

          def same_contract?
            fresh = @fresh[:request]
            return false unless fresh[:mode] == 'baseline' && fresh[:source_layout] == 'canonical'
            return false unless REQUEST_PINS.all? { |key| fresh[key] == @original[:request][key] && fresh[key] == @prior[:request][key] }
            return false unless @fresh[:scope] == @original[:scope] && @fresh[:scope] == @prior[:scope]

            @fresh[:sources] == @original[:sources] &&
              source_digests(@fresh[:sources]) == string_keys(@record[:binding][:source_digests]) &&
              @record[:before_sources] == @original[:sources]
          end

          def same_controls?
            %i[limits repair review_policy].all? do |key|
              @fresh[key].is_a?(Hash) && @fresh[key] == @original[key] && @fresh[key] == @prior[key]
            end
          end

          def rejected_outcome?
            return false unless @record[:approved] == false && [true, false].include?(@record[:qualified])
            return false unless @record.dig(:execution_custody, :passed) == true
            return false unless @record.dig(:candidate, :passed) == false && %w[revise reject].include?(@record.dig(:candidate, :verdict))

            !rejection_stage.nil?
          end

          def rejection_stage
            stages = @record[:candidate][:stages]
            return 'specs' if stages.dig(:specs, :passed) == false && stages.dig(:specs, :exit_code) == 1 && !stages.key?(:llm_review)
            return unless stages.dig(:specs, :passed) == true
            return 'llm_review' if stages.dig(:llm_review, :passed) == false && !stages[:llm_review].key?(:error)
            return 'quality_gate' if stages.dig(:llm_review, :passed) == true && stages.dig(:quality_gate, :pass) == false

            nil
          end

          def approved_edits
            scope = @fresh.dig(:repair, :scope)
            edits = @proposal[:edits]
            return unless scope.is_a?(Hash) && edits.is_a?(Array) && edits.size.between?(1, @limits[:max_edits])

            source = string_keys(@fresh[:sources])[scope[:path]]
            return unless source.is_a?(String) && Digest::SHA256.hexdigest(source) == scope[:source_sha256]

            rows = edits.map { |edit| approved_edit(edit: edit, scope: scope, source: source) }
            rows unless rows.any?(nil)
          end

          def approved_edit(edit:, scope:, source:)
            return unless edit.is_a?(Hash) && edit.keys.sort == %i[after before path] && edit[:path] == scope[:path]
            return unless edit[:before].is_a?(String) && edit[:after].is_a?(String) && edit[:before] != edit[:after]

            checksum = Digest::SHA256.hexdigest(edit[:before])
            selectors = Array(scope[:statements]).select do |row|
              row.is_a?(Hash) && row[:sha256] == checksum && row[:line].is_a?(Integer) && row[:line].positive? &&
                row[:method].is_a?(String) && source.lines[row[:line] - 1]&.strip == edit[:before]
            end
            return unless selectors.size == 1

            edit.slice(:path, :before, :after).merge(selectors.first.slice(:method, :line), before_sha256: checksum)
          end

          def projection(edits:)
            admission = @record[:binding][:admission]
            { source: 'independent_rejected_repair', reference: @reference,
              original_parent: @original.slice(:kind, :id, :record_sha256),
              generation: { id: admission[:generation_id], artifact_sha256: admission[:artifact_sha256],
                            request_id: @proposal.dig(:native_metadata, :request_id) },
              target: { path: @fresh[:request][:path], source_sha256: source_digests(@fresh[:sources]).fetch(@fresh[:request][:path]) },
              edits: edits, outcome: outcome_projection }
          end

          def outcome_projection
            before = @original.dig(:execution, :stages, :specs, :evidence)
            after = @prior.dig(:execution, :stages, :specs, :evidence)
            statuses = after[:examples].to_h { |row| [row[:id], row[:status]] }
            { stage: rejection_stage, verdict: @record[:candidate][:verdict], model_reviewed: @record[:candidate][:stages].key?(:llm_review),
              qualified: @record[:qualified], approved: false, before_counts: before[:counts], after_counts: after[:counts],
              checks: before[:examples].map { |row| { id: row[:id], before_status: row[:status], after_status: statuses.fetch(row[:id]) } } }
          end

          def source_digests(sources)
            string_keys(sources).transform_values { |value| Digest::SHA256.hexdigest(value) }
          end

          def string_keys(value) = value.transform_keys(&:to_s)
          def checksum?(value) = value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)

          def deep_freeze(value)
            case value
            when Hash
              value.each do |key, entry|
                deep_freeze(key)
                deep_freeze(entry)
              end
            when Array
              value.each { |entry| deep_freeze(entry) }
            end
            value.freeze
          end
        end
      end
    end
  end
end
