# frozen_string_literal: true

require 'time'
require 'legion/settings/helper'
require 'legion/extensions/eval/helpers/comparison_codec'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/check_comparison_attempt'
require 'legion/extensions/mind_growth/helpers/comparison_baseline'
require 'legion/extensions/mind_growth/helpers/repair_proposal_custody'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Only this host-side reader opens native records. Eval receives the
        # bytes to grade and opaque references, never the proposal's origin.
        class CheckComparisonExecutionReader
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          CASE_FIELDS = %i[baseline case_id common_pins parent reset_sha256].freeze
          LEGACY_CASE_FIELDS = %i[case_id common_pins parent reset_sha256].freeze
          GENERATION_FIELDS = %i[admission_sha256 arm_id artifact_sha256 generation_id kind parent].freeze

          def initialize(cases:, stores:, transfer_repair_opts: {}, **)
            @attempt = Legion::Extensions::MindGrowth::Helpers::CheckComparisonAttempt.new
            raise ArgumentError, 'native comparison cases are required' unless case_catalogue?(cases: cases)
            raise ArgumentError, 'native arm stores are required' unless stores.is_a?(Hash) && !stores.empty?
            raise ArgumentError, 'invalid native arm stores' unless stores.all? { |arm, path| identifier?(arm) && path.is_a?(String) }

            rows = json_load(json_dump(cases))
            @cases = rows.to_h { |row| [row[:case_id], row] }.freeze
            @single_case_id = rows.first[:case_id] if rows.one?
            @enrollment_cases = {}
            rows.each { |row| @enrollment_cases[row[:parent]] ||= row[:case_id] }
            @stores = stores.transform_keys(&:to_s).transform_values(&:dup).freeze
            @transfer_repair_opts = transfer_repair_opts.freeze
          end

          def call(reference:, expectation:, **)
            return unless expectation.is_a?(Hash)

            row = @cases[expectation[:case_id]]
            return unless row

            proof = if reference == row[:parent]
                      baseline(row: row)
                    else
                      submission(reference: reference, row: row, arm_id: expectation[:arm_id])
                    end
            return unless proof
            return unless expectation.all? { |key, value| key == :not_before || @attempt.digest(proof[key]) == @attempt.digest(value) }

            proof
          end

          # Candidate bytes are known at commitment time. This read is not a
          # scoring observation and must not change the original admission.
          def proposal(reference:, case_id: @single_case_id, **)
            row = @cases[case_id]
            return unless row && reference[:parent] == row[:parent]
            return transfer_proposal(reference: reference, row: row) if transfer_reference?(reference: reference)
            return unless generation_reference?(reference: reference) || unchanged_reference?(reference: reference)

            parent = @attempt.authenticated_parent(reference: reference[:parent])
            return unless parent && controls_match?(row: row, parent: parent)
            return unchanged(row: row, parent: parent, arm: reference[:arm_id]) if reference[:kind] == 'unchanged'

            root = arm_root(arm: reference[:arm_id])
            return unless root

            native = native_proposal(root: root, reference: reference)
            return unless native && admitted?(native: native, parent: parent, arm: reference[:arm_id])

            yield native[:proposal][:binding], native[:proposal][:native_metadata] if block_given?
            source = native[:proposal][:candidate_sources].values.first
            proof = generation_proof(native: native, reference: reference)
            projection(source: source, row: row, arm: reference[:arm_id], proof: proof)
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :read_check_comparison_generation)
            nil
          end

          def transfer_proposal(reference:, row:)
            return unless defined?(TransferRepair)

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return unless workspace[:success]

            parent = @attempt.authenticated_parent(reference: row[:parent])
            return unless parent && controls_match?(row: row, parent: parent)

            admitted = Legion::Extensions::MindGrowth::Helpers::TransferRepair.new(root: workspace[:path], **@transfer_repair_opts).read(reference: reference)
            return unless admitted.is_a?(Hash) && admitted[:source].is_a?(String) && admitted[:proof].is_a?(Hash)

            proof = admitted[:proof]
            return unless proof[:parent] == row[:parent] && proof[:case_id] == row[:case_id] &&
                          proof[:arm_id] == reference[:arm_id]
            return unless reference[:baseline] == row[:baseline]
            return unless checksum?(proof[:implementation_sha256]) &&
                          proof[:raw_source_sha256] == sha(admitted[:source])

            admitted
          end

          private

          def baseline(row:)
            parent = @attempt.authenticated_parent(reference: row[:parent])
            return unless parent && controls_match?(row: row, parent: parent)

            proof = if row[:baseline]
                      comparison_baseline(row: row)
                    else
                      { id: parent[:id], record_sha256: parent[:record_sha256], execution: parent[:execution],
                        raw_source_sha256: sha(parent[:sources].values.first) }
                    end
            return unless proof

            { producer_kind: 'native_growth_baseline', case_id: row[:case_id], id: proof[:id],
              record_sha256: proof[:record_sha256], raw_source_sha256: proof[:raw_source_sha256],
              reset_sha256: row[:reset_sha256], common_pins: @attempt.common_pins(parent: parent),
              parent: row[:parent], execution: proof[:execution] }
          end

          def comparison_baseline(row:)
            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return unless workspace[:success]

            reader = Legion::Extensions::MindGrowth::Helpers::ComparisonBaseline.new(root: workspace[:path], parent: row[:parent])
            proof = reader.read(reference: row[:baseline])
            return unless proof && proof[:reset_sha256] == row[:reset_sha256] &&
                          @attempt.digest(proof[:common_pins]) == @attempt.digest(row[:common_pins])

            proof
          end

          def unchanged(row:, parent:, arm:)
            proof = { producer_kind: 'native_growth_baseline', id: parent[:id], record_sha256: parent[:record_sha256] }
            projection(source: parent[:sources].values.first, row: row, arm: arm, proof: proof)
          end

          def projection(source:, row:, arm:, proof:)
            checksum = sha(source)
            proof = proof.merge(row.slice(:case_id, :reset_sha256, :common_pins, :parent),
                                arm_id: arm, raw_source_sha256: checksum, implementation_sha256: checksum)
            { source: source, proof: proof }
          end

          # Eval invokes this reader after sealing its plan and reserving
          # attempt-<slot>.json. The control has a scoring request, not an LLM
          # request. Edited arms retain their original inference provenance.
          def submission(reference:, row:, arm_id:)
            return unless reference.is_a?(Hash) && reference[:arm_id] == arm_id

            proof = proposal(reference: reference, case_id: row[:case_id])&.fetch(:proof)
            return unless proof

            fallback_job = {
              pid: ::Process.pid,
              id:  Legion::Extensions::Eval::Helpers::ComparisonCodec.digest(value: proof.slice(:arm_id, :case_id))
            }
            proof.merge(job_ref:     proof[:job_ref] || fallback_job,
                        request_id:  proof[:request_id] || reference[:parent][:id],
                        observed_at: proof[:observed_at] || Time.now.utc.iso8601(6))
          end

          def controls_match?(row:, parent:)
            row[:reset_sha256] == @attempt.reset_sha256(parent: parent) &&
              @attempt.digest(row[:common_pins]) == @attempt.digest(@attempt.common_pins(parent: parent))
          end

          def arm_root(arm:)
            path = @stores[arm]
            return unless path

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve(base_path: path)
            workspace[:path] if workspace[:success] && workspace[:path] == File.realpath(path)
          end

          def native_proposal(root:, reference:)
            id = reference[:parent][:id]
            proposal = archived(root: root, name: "repair-#{id}.json", expected: reference[:artifact_sha256])
            admission = archived(root: root, name: "repair-attempt-#{id}.json", expected: reference[:admission_sha256])
            return unless proposal && admission && proposal[:generation_id] == reference[:generation_id]

            { proposal: proposal, admission: admission }
          end

          def admitted?(native:, parent:, arm:)
            proposal = native[:proposal]
            context = proposal.dig(:binding, :comparison_execution)
            return false unless context.is_a?(Hash) && context[:arm_id] == arm
            return false unless context[:case_id] == @enrollment_cases[context[:parent]]
            return false unless @attempt.valid?(context: context, parent: parent)

            feature_set = parent.dig(:selected_baseline, :feature_set)
            return false unless @attempt.mechanism_bound?(context: context, binding: proposal[:binding], feature_set: feature_set)
            return false unless valid_observation?(admission: native[:admission])

            Legion::Extensions::MindGrowth::Helpers::RepairProposalCustody.new.valid?(
              proposal: proposal, admission: native[:admission], parent: parent, sources: proposal[:candidate_sources]
            )
          end

          def valid_observation?(admission:)
            Time.iso8601(admission[:started_at]).utc <= Time.now.utc
          rescue ArgumentError, TypeError => e
            handle_exception(e, level: :warn, operation: :read_comparison_observation_time)
            false
          end

          def generation_proof(native:, reference:)
            record = native[:proposal]
            context = record[:binding][:comparison_execution]
            { producer_kind: 'native_growth_repair', id: record[:generation_id], record_sha256: reference[:artifact_sha256],
              generation_parent: context[:parent], producer_case_id: context[:case_id],
              producer_implementation_sha256: context[:implementation][:source_set_sha256],
              producer_job_ref: { pid: context[:producer_pid], id: native[:admission][:call_id] },
              job_ref: { pid: context[:producer_pid], id: native[:admission][:call_id] },
              input_sha256: record.dig(:binding, :input_sha256),
              request_id: record[:native_metadata][:request_id], admitted_at: native[:admission][:started_at],
              admission_sha256: reference[:admission_sha256] }
          end

          def archived(root:, name:, expected:)
            path = File.join(root, name)
            return unless File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              next unless file.stat.file? && file.stat.nlink == 1

              limit = settings[:canary_limits][:input_bytes] * 8
              bytes = file.binmode.read(limit + 1) || ''
              next if bytes.bytesize > limit || sha(bytes) != expected

              value = json_load(bytes)
              value if value.is_a?(Hash)
            end
          end

          def case_catalogue?(cases:)
            return false unless cases.is_a?(Array) && !cases.empty? && cases.all? { |row| case_row?(row: row) }

            cases.map { |row| row[:case_id] }.uniq.size == cases.size
          end

          def case_row?(row:)
            return false unless row.is_a?(Hash) && [CASE_FIELDS, LEGACY_CASE_FIELDS].include?(row.keys.sort) &&
                                identifier?(row[:case_id]) && row[:common_pins].is_a?(Hash) &&
                                evaluation_reference?(reference: row[:parent]) && checksum?(row[:reset_sha256])
            return true unless row.key?(:baseline)

            comparison_reference?(reference: row[:baseline], case_id: row[:case_id])
          end

          def comparison_reference?(reference:, case_id:)
            reference.is_a?(Hash) && reference.keys.sort == %i[case_id id kind parent] && reference[:kind] == 'comparison_baseline' &&
              reference[:case_id] == case_id && checksum?(reference[:id]) && evaluation_reference?(reference: reference[:parent])
          end

          def transfer_reference?(reference:)
            reference.is_a?(Hash) && reference.keys.sort == %i[arm_id artifact_sha256 baseline case_id kind parent] &&
              reference[:kind] == 'transfer_repair' && identifier?(reference[:arm_id]) &&
              checksum?(reference[:artifact_sha256]) && evaluation_reference?(reference: reference[:parent]) &&
              comparison_reference?(reference: reference[:baseline], case_id: reference[:case_id])
          end

          def unchanged_reference?(reference:)
            reference.is_a?(Hash) && reference.keys.sort == %i[arm_id kind parent] && reference[:kind] == 'unchanged' &&
              identifier?(reference[:arm_id]) && !@stores.key?(reference[:arm_id]) && evaluation_reference?(reference: reference[:parent])
          end

          def evaluation_reference?(reference:)
            reference.is_a?(Hash) && reference.keys.sort == %i[id kind record_sha256] && reference[:kind] == 'evaluation' &&
              checksum?(reference[:id]) && checksum?(reference[:record_sha256])
          end

          def generation_reference?(reference:)
            reference.is_a?(Hash) && reference.keys.sort == GENERATION_FIELDS && reference[:kind] == 'repair_generation' &&
              identifier?(reference[:arm_id]) && @stores.key?(reference[:arm_id]) && evaluation_reference?(reference: reference[:parent]) &&
              %i[admission_sha256 artifact_sha256 generation_id].all? { |key| checksum?(reference[key]) }
          end

          def identifier?(value) = value.is_a?(String) && value.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z/)
          def checksum?(value) = value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/)
          def sha(value) = Digest::SHA256.hexdigest(value)
        end
      end
    end
  end
end
