# frozen_string_literal: true

require 'digest/sha2'
require 'tmpdir'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/sibling_transfer_entry'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # Runs only the already-authenticated mechanism bytes in the native
        # isolated Ruby child. The child receives public C data, never controls.
        class TransferWorker
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          A_PATH = 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb'
          A_OWNER = 'Legion::Extensions::MindGrowth::Helpers::CanaryPractice'
          A_METHOD = 'location_input'
          B_PATH = 'lib/legion/extensions/mind_growth/helpers/revision_feedback.rb'
          B_OWNER = 'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback'
          B_METHOD = 'feedback_input'
          PREPARATION_PATH = 'lib/legion/extensions/mind_growth/helpers/verification_request_input.rb'
          PREPARATION_OWNER = 'Legion::Extensions::MindGrowth::Helpers::VerificationRequestInput'
          ENTRY_PATH = 'lib/legion/extensions/mind_growth/helpers/transfer_worker_entry.rb'
          TIMEOUT = 30
          OUTPUT_BYTES = 1_048_576
          SIBLING_ENTRY_PATH = 'lib/legion/extensions/mind_growth/helpers/sibling_transfer_entry.rb'

          def self.contract_version(context:, feedback:)
            if feedback.values_at(:path, :owner, :method) == [B_PATH, B_OWNER, B_METHOD]
              case context.values_at(:path, :owner, :method)
              when [A_PATH, A_OWNER, A_METHOD] then return :v1
              when [PREPARATION_PATH, PREPARATION_OWNER, 'prepare_verification_input'] then return :v3
              end
            end

            sibling = SiblingTransferEntry
            return :codegen_sibling_v1 if context.values_at(:path, :owner, :method) == [sibling::A_PATH, sibling::A_OWNER, sibling::A_METHOD] &&
                                          feedback.values_at(:path, :owner, :method) == [sibling::B_PATH, sibling::B_OWNER, sibling::B_METHOD]

            nil
          end

          def self.contract_version_for_feature_set(feature_set:)
            return if feature_set.nil?

            features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: feature_set)
            contract_version(context: features.fetch('context'), feedback: features.fetch('feedback'))
          end

          def initialize(practice:, task:, input_bytes:, protected_paths: nil, **)
            raise ArgumentError, 'invalid transfer practice' unless practice in { source: String, sha256: String }
            raise ArgumentError, 'invalid transfer task' unless task.is_a?(Hash)

            @practice = practice
            @task = task
            @input_bytes = input_bytes
            @protected_paths = protected_paths
            @a_path = practice[:a_path] || A_PATH
            @a_owner = practice[:a_owner] || A_OWNER
            @a_method = practice[:a_method] || A_METHOD
            @b_path = practice[:b_path] || B_PATH
            @b_owner = practice[:b_owner] || B_OWNER
            @b_method = practice[:b_method] || B_METHOD
            @contract_version = self.class.contract_version(
              context:  { path: @a_path, owner: @a_owner, method: @a_method },
              feedback: { path: @b_path, owner: @b_owner, method: @b_method }
            )
            if @contract_version == :codegen_sibling_v1
              @sibling_evidence_source = File.binread(File.expand_path('sibling_repair_evidence.rb', __dir__))
            elsif @contract_version == :v3
              @request_source = File.binread(File.expand_path('canary_practice.rb', __dir__))
            end
          end

          def invoke(source:, implementation_sha256:)
            return unless @contract_version
            return unless source.is_a?(String) && Digest::SHA256.hexdigest(source) == implementation_sha256
            return unless @input_bytes.is_a?(Integer) && @input_bytes.positive? && Digest::SHA256.hexdigest(@practice[:source]) == @practice[:sha256]

            Dir.mktmpdir('growth-transfer') do |dir|
              snapshot = source_snapshot(source: source)
              snapshot.stage(dir: dir, code: @practice[:source])
              payload = if @contract_version == :codegen_sibling_v1
                          json_dump({ task: @task, implementation_sha256: implementation_sha256, input_bytes: @input_bytes })
                        else
                          json_dump({ task: @task, implementation_sha256: implementation_sha256, input_bytes: @input_bytes,
                                      a_method: @a_method, b_method: @b_method, a_owner: @a_owner, b_owner: @b_owner })
                        end
              result = launch(dir: dir, payload: payload)
              return parse(result: result, implementation_sha256: implementation_sha256, snapshot: snapshot, dir: dir)
            end
          end

          def valid?(mechanism:, input_sha256:, implementation_sha256:)
            return false unless @contract_version
            return false unless bound_result?(mechanism: mechanism, input_sha256: input_sha256, implementation_sha256: implementation_sha256)
            return sibling_valid?(mechanism: mechanism) if @contract_version == :codegen_sibling_v1

            a_key = @a_method.to_sym
            b_key = @b_method.to_sym
            a_owner = @a_owner
            a_method = @a_method
            b_owner = @b_owner
            b_method = @b_method
            location = mechanism[a_key]
            feedback = mechanism[b_key]
            return false unless location in { owner: ^a_owner, method: ^a_method, path: String, sha256: String, output_sha256: String, ** }
            return false unless feedback in { owner: ^b_owner, method: ^b_method,
                                              path: String, sha256: ^implementation_sha256, output_sha256: String,
                                              feedback_digest: String, direct_grade: String, ** }
            return false unless location[:path].end_with?("/#{@a_path}") &&
                                feedback[:path].end_with?("/#{@b_path}")
            return false unless request_bound?(mechanism: mechanism, input_sha256: input_sha256, feedback: feedback)

            feedback[:direct_grade] == @task[:id] && feedback[:feedback_digest] == @task[:id] &&
              location[:sha256] == @practice[:sha256] && grade_bound?(feedback: feedback)
          end

          private

          def bound_result?(mechanism:, input_sha256:, implementation_sha256:)
            mechanism.is_a?(Hash) && mechanism[:pid].is_a?(Integer) && mechanism[:pid].positive? &&
              mechanism[:implementation_sha256] == implementation_sha256 && mechanism[:input_sha256] == input_sha256
          end

          def request_bound?(mechanism:, input_sha256:, feedback:)
            return mechanism.dig(:location_input, :output_sha256) == input_sha256 if @contract_version == :v1
            return false unless mechanism[:schema_version] == 2

            request = mechanism[:location_input]
            preparation = mechanism[:prepare_verification_input]
            request.is_a?(Hash) && request.values_at(:owner, :method) == [A_OWNER, A_METHOD] &&
              request[:path].is_a?(String) && request[:path].end_with?("/#{A_PATH}") &&
              request[:sha256] == Digest::SHA256.hexdigest(@request_source) && request[:output_sha256] == input_sha256 &&
              preparation[:output_sha256] == Digest::SHA256.hexdigest(json_dump(feedback[:external_feedback]))
          end

          def grade_bound?(feedback:)
            expected = @task.slice(:counts, :failed_checks, :retained_checks).merge(
              source: 'independent_execution', parent: { kind: 'comparison_baseline', id: @task[:id] }
            )
            feedback[:feedback] == expected && feedback[:external_feedback] == expected &&
              feedback[:parent] == { comparison_baseline: @task[:id], failed_checks: @task[:failed_checks] } &&
              feedback.dig(:scope, :objective) == @task[:objective] && feedback.dig(:scope, :location, :path) == @task[:path]
          end

          def sibling_valid?(mechanism:)
            return false unless mechanism[:schema_version] == 3
            return false unless mechanism[:code_sha256] == @task[:raw_source_sha256]

            a_owner = Legion::Extensions::MindGrowth::Helpers::SiblingTransferEntry::A_OWNER
            a_method = Legion::Extensions::MindGrowth::Helpers::SiblingTransferEntry::A_ENTRY_METHOD
            b_owner = Legion::Extensions::MindGrowth::Helpers::SiblingTransferEntry::B_OWNER
            b_method = Legion::Extensions::MindGrowth::Helpers::SiblingTransferEntry::B_ENTRY_METHOD
            a = mechanism[:sibling_api_contract]
            b = mechanism[:cross_file_api_mismatches]
            return false unless a in { owner: ^a_owner, method: ^a_method, path: String, sha256: String, output_sha256: String, ** }
            return false unless b in { owner: ^b_owner, method: ^b_method, path: String, sha256: String, output_sha256: String, ** }
            return false unless a[:path].end_with?("/#{@a_path}") && b[:path].end_with?("/#{@b_path}")
            return false unless a[:sha256] == @practice[:sha256]
            return false unless b[:sha256] == mechanism[:implementation_sha256]

            expected_digests = (@task[:public_siblings] || []).map { |s| { path: s[:path], sha256: Digest::SHA256.hexdigest(s[:source]) } }
            mechanism[:sibling_digests] == expected_digests
          end

          def source_snapshot(source:)
            require 'legion/extensions/eval/helpers/source_snapshot'

            if @contract_version == :codegen_sibling_v1
              entry = File.binread(File.expand_path('sibling_transfer_entry.rb', __dir__))
              evidence = @sibling_evidence_source
              readonly = {
                @b_path                                                                      => { source: source, sha256: Digest::SHA256.hexdigest(source) },
                SIBLING_ENTRY_PATH                                                           => { source: entry, sha256: Digest::SHA256.hexdigest(entry) },
                Legion::Extensions::MindGrowth::Helpers::SiblingTransferEntry::EVIDENCE_PATH => { source: evidence, sha256: Digest::SHA256.hexdigest(evidence) }
              }
              return Legion::Extensions::Eval::Helpers::SourceSnapshot.new(snapshot: { target_path: @a_path, readonly_sources: readonly })
            end

            entry = File.binread(File.expand_path('transfer_worker_entry.rb', __dir__))
            readonly = { @b_path    => { source: source, sha256: Digest::SHA256.hexdigest(source) },
                         ENTRY_PATH => { source: entry, sha256: Digest::SHA256.hexdigest(entry) } }
            readonly[A_PATH] = { source: @request_source, sha256: Digest::SHA256.hexdigest(@request_source) } if @request_source
            Legion::Extensions::Eval::Helpers::SourceSnapshot.new(snapshot: { target_path: @a_path, readonly_sources: readonly })
          end

          def launch(dir:, payload:)
            require 'legion/extensions/exec/helpers/isolated_ruby'

            entry_path = @contract_version == :codegen_sibling_v1 ? SIBLING_ENTRY_PATH : ENTRY_PATH
            load_paths = [File.join(File.realpath(dir), 'lib')] + dependency_paths
            opts = { dir: File.realpath(dir), entry: File.join(File.realpath(dir), entry_path), input: payload,
                     load_paths: load_paths, timeout: TIMEOUT, output_bytes: OUTPUT_BYTES }
            opts[:protected_paths] = @protected_paths if @protected_paths.is_a?(Array) && @protected_paths.any?
            Legion::Extensions::Exec::Helpers::IsolatedRuby.new.launch(**opts)
          end

          def dependency_paths
            Gem.loaded_specs.values.flat_map(&:full_require_paths).select { |path| File.directory?(path) }.uniq
          end

          def parse(result:, implementation_sha256:, snapshot:, dir:)
            return unless result[:success] == true && result[:output].is_a?(String)

            response = json_load(result[:output])
            return unless response.is_a?(Hash) && response[:success] == true && response[:input].is_a?(String) && response[:mechanism].is_a?(Hash)
            return unless response[:input].bytesize <= @input_bytes

            mechanism = response[:mechanism]
            return unless mechanism[:pid] == result[:pid] && valid?(mechanism: mechanism, implementation_sha256: implementation_sha256,
                                                                    input_sha256: Digest::SHA256.hexdigest(response[:input]))

            digests = snapshot.digests(dir: dir)
            return unless digests[:code_sha256] == @practice[:sha256] && digests.dig(:source_snapshot, :source_digests, @b_path) == implementation_sha256

            mechanism[:source_snapshot] = digests[:source_snapshot]
            { success: true, input: response[:input], mechanism: mechanism }
          rescue Legion::JSON::ParseError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :parse_transfer_input)
            nil
          end
        end
      end
    end
  end
end
