# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/logging'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Authenticates the on-disk successor-recovery.json from its artifact
        # reference. Terminal status comes from that record, not caller flags.
        # Validates cold invocations, the behavioral chain, rollback
        # evidence, native selection snapshots, and the independent approval
        # via Legion::Extensions::MindGrowth::Helpers::CandidateVerification. Read-only consumer.
        class RecoveryEvidenceReader
          RECOVERY_FILE = 'successor-recovery.json'
          DIGEST = /\A[0-9a-f]{64}\z/

          class << self
            include Legion::JSON::Helper
            include Legion::Logging::Helper

            # Returns an authenticated evidence Hash or nil.
            def authenticate(root:, artifact:)
              path = ::File.join(root, RECOVERY_FILE)
              return unless artifact == path && ::File.file?(path) && ::File.realpath(path) == path

              bytes = ::File.binread(path)
              record = json_load(bytes)
              return unless validate_structure(record: record)
              return unless validate_behavioral_chain(record: record)
              return unless validate_all_pids_distinct(record: record)

              parent = record[:parent]
              verification_id = record.dig(:successor, :verification_id)

              # Authenticate each invocation artifact's content, PID and mechanism
              return unless validate_invocation(root: root, stage: record[:activation], record: record, role: :activation)
              return unless validate_invocation(root: root, stage: record[:restart], record: record, role: :restart)

              restoration = validate_invocation(root: root, stage: record[:restoration], record: record, role: :restoration)
              return unless restoration

              # Authenticate the independent approval via CandidateVerification
              verified = authenticate_verification(verification_id: verification_id, record: record)
              return unless verified

              # Validate lineage activation_record_hash against the actual ledger
              return unless validate_activation_lineage(root: root, record: record)

              {
                parent:                  parent,
                verification_id:         verification_id,
                verified:                verified,
                successor_generation_id: record.dig(:successor, :reference, :generation_id),
                source_set_sha256:       record.dig(:successor, :source_set_sha256),
                successor_reference:     record.dig(:successor, :reference),
                restoration_reference:   restoration[:reference],
                recovery_sha256:         Digest::SHA256.hexdigest(bytes),
                rollback:                record[:rollback]
              }
            rescue IOError, SystemCallError, Legion::JSON::ParseError, KeyError, TypeError => e
              handle_exception(e, level: :warn, operation: :authenticate_recovery_evidence)
              nil
            end

            private

            def validate_structure(record:) # rubocop:disable Metrics/CyclomaticComplexity
              record.is_a?(Hash) && record[:status] == 'recovered' && record[:terminal] == true &&
                parent_reference?(record[:parent]) &&
                observation?(record[:original]) && observation?(record[:activation]) &&
                observation?(record[:restart]) && observation?(record[:restoration]) &&
                record[:successor].is_a?(Hash) && checksum?(record.dig(:successor, :verification_id)) &&
                checksum?(record.dig(:successor, :reference, :generation_id)) &&
                checksum?(record.dig(:successor, :source_set_sha256)) &&
                record[:rollback].is_a?(Hash) && checksum?(record.dig(:rollback, :generation_id)) &&
                record.dig(:rollback, :rolled_back_from) == record.dig(:successor, :reference, :generation_id) &&
                checksum?(record.dig(:rollback, :selected_manifest_sha256)) &&
                checksum?(record.dig(:rollback, :source_set_sha256))
            end

            def validate_behavioral_chain(record:)
              original_sha    = record.dig(:original, :behavior, :input_sha256)
              activation_sha  = record.dig(:activation, :behavior, :input_sha256)
              restart_sha     = record.dig(:restart, :behavior, :input_sha256)
              restoration_sha = record.dig(:restoration, :behavior, :input_sha256)

              return false unless [original_sha, activation_sha, restart_sha, restoration_sha].all? { |sha| checksum?(sha) }

              activation_sha != original_sha && # gain observed
                restart_sha == activation_sha &&     # persistent across restart
                restoration_sha == original_sha &&   # rollback restores
                restoration_sha != restart_sha       # rollback actually changed
            end

            # All four PIDs must be distinct integers.
            def validate_all_pids_distinct(record:)
              pids = %i[original activation restart restoration].map { |key| record.dig(key, :pid) }
              return false unless pids.all? { |pid| pid.is_a?(Integer) && pid.positive? }

              pids.uniq.size == 4
            end

            # Each invocation artifact must be content-addressed at the
            # expected path, non-symlinked, within the root, and its content
            # must bind the stage PID, input_sha256, mechanism and reference.
            def validate_invocation(root:, stage:, record:, role:) # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
              invocation_path = stage[:invocation]
              return false unless invocation_path.is_a?(String) && !invocation_path.empty?

              # Resolve relative to root if not absolute
              full_path = invocation_path.start_with?('/') ? invocation_path : ::File.join(root, invocation_path)
              return false unless ::File.file?(full_path) && ::File.realpath(full_path) == full_path
              return false unless full_path.start_with?("#{root}/")
              return false if ::File.symlink?(full_path)

              bytes = ::File.binread(full_path)
              content_digest = Digest::SHA256.hexdigest(bytes)

              # Content-addressed naming: successor-invocation-<SHA256>.json
              expected_name = "successor-invocation-#{content_digest}.json"
              return false unless ::File.basename(full_path) == expected_name

              artifact = json_load(bytes)
              return false unless artifact.is_a?(Hash)

              # PID binding
              return false unless artifact[:pid] == stage[:pid]

              # Input binding: artifact.input_sha256 == stage.behavior.input_sha256
              return false unless checksum?(artifact[:input_sha256]) &&
                                  artifact[:input_sha256] == stage.dig(:behavior, :input_sha256)

              # Mechanism binding: request_input.output_sha256 == input_sha256
              mechanism = artifact[:mechanism]
              return false unless mechanism.is_a?(Hash) &&
                                  mechanism.dig(:request_input, :output_sha256) == artifact[:input_sha256]

              # Reference/source binding for activation and restart: must match successor
              if %i[activation restart].include?(role)
                return false unless artifact[:source_set_sha256] == record.dig(:successor, :source_set_sha256)

                artifact_ref = artifact[:reference]
                successor_ref = record.dig(:successor, :reference)
                return false unless artifact_ref.is_a?(Hash) && successor_ref.is_a?(Hash)
                return false unless artifact_ref[:generation_id] == successor_ref[:generation_id]
              end

              # Restoration: must reference the rollback generation
              return false if (role == :restoration) && artifact[:source_set_sha256] != record.dig(:rollback, :source_set_sha256)

              artifact
            end

            def authenticate_verification(verification_id:, record:)
              require 'legion/extensions/mind_growth/helpers/candidate_verification'
              verified = Legion::Extensions::MindGrowth::Helpers::CandidateVerification.new.verified(
                verification_id: verification_id
              )
              return unless verified.is_a?(Hash) && verified[:approved] == true && verified[:qualified] == true &&
                            verified[:classification] == 'model_generated_repair'

              # Bind to the winner: comparison candidate_sha256 and parent
              binding = verified[:binding]
              return unless binding.is_a?(Hash) && binding[:comparison].is_a?(Hash)

              comparison = binding[:comparison]
              return unless checksum?(comparison[:candidate_sha256])

              # Admission must reference the same parent as the recovery
              admission = binding[:admission]
              parent = record[:parent]
              return unless admission.is_a?(Hash) && admission[:parent].is_a?(Hash) &&
                            admission[:parent][:kind] == parent[:kind] && admission[:parent][:id] == parent[:id]

              verified
            end

            def validate_activation_lineage(root:, record:)
              record_hash = record.dig(:activation, :record_hash)
              return false unless record_hash.is_a?(String) && !record_hash.empty?

              require 'legion/extensions/mind_growth/helpers/recovery_lineage'
              ledger_path = Legion::Extensions::MindGrowth::Helpers::RecoveryLineage.ledger_path(root: root)
              return false unless ::File.file?(ledger_path)

              ledger = Legion::Extensions::MindGrowth::Lineage::Ledger.new(path: ledger_path)
              records = ledger.read
              records.any? { |row| row[:record_hash] == record_hash && row[:generation_id] == record.dig(:successor, :reference, :generation_id) }
            rescue IOError, SystemCallError, Legion::JSON::ParseError,
                   Legion::Extensions::MindGrowth::Lineage::ChainIntegrityError => e
              handle_exception(e, level: :warn, operation: :validate_activation_lineage)
              false
            end

            def parent_reference?(value)
              value.is_a?(Hash) && value.keys.sort == %i[id kind record_sha256] &&
                value[:kind] == 'evaluation' && checksum?(value[:id]) && checksum?(value[:record_sha256])
            end

            def observation?(value)
              value.is_a?(Hash) && value[:pid].is_a?(Integer) && value[:pid].positive? &&
                value[:behavior].is_a?(Hash) && checksum?(value.dig(:behavior, :input_sha256))
            end

            def checksum?(value) = value.is_a?(String) && value.match?(DIGEST)
          end
        end
      end
    end
  end
end
