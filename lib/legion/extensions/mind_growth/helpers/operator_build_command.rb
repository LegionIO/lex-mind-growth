# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'time'
require 'legion/json/helper'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/runners/proposer'
require 'legion/extensions/mind_growth/runners/governance'
require 'legion/extensions/mind_growth/runners/risk_assessor'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # A local owner command invokes real proposal/review APIs once. It is
        # never an approval receipt or a remote method-dispatch envelope.
        class OperatorBuildCommand
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          def run(**)
            return rejected(:approved_build_disabled) unless enabled?
            return rejected(:approved_build_scope_conflict) unless settings[:canary].nil? && settings[:local_verification][:enabled] == false

            @command = json_load(json_dump(settings[:approved_build][:request]))
            return rejected(:invalid_operator_build_request) unless valid_command?

            @command_sha256 = digest(@command)
            return rejected(:operator_review_scope_mismatch) unless @command[:review][:scope_sha256] == digest(scope)

            @operation_identity = current_operation_identity

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new.resolve
            return rejected(workspace[:error]) unless workspace[:success]

            @root = workspace[:path]
            @directory = File.join(@root, 'operator-builds')
            return rejected(:invalid_operator_build_store) unless prepare_directory

            execute_once
          rescue Legion::JSON::ParseError, IOError, SystemCallError, ArgumentError => e
            handle_exception(e, level: :warn, operation: :operator_build_command)
            rejected(:operator_build_error)
          end

          private

          def enabled?
            settings[:enabled] == true && settings[:autonomous_build] == true && settings[:approved_build].is_a?(Hash) &&
              settings[:approved_build][:enabled] == true && !Legion::Settings.dig(:client, :shutting_down)
          end

          def scope = @command.slice(:intent, :declaration, :implementation, :scaffold_ref)

          # Identifiers bind an already permitted operation. They are not
          # credentials or a substitute for host policy and scoped review.
          def current_operation_identity
            return unless defined?(Legion::Context) && Legion::Context.respond_to?(:current_task_context)

            context = Legion::Context.current_task_context
            return unless context.is_a?(Hash)

            fields = context.slice(:principal_id, :principal_type, :originating_principal_id, :originating_principal_type, :worker_id).compact
            json_load(json_dump(fields)) unless fields.empty?
          end

          def operation_binding
            { request_id: @command[:request_id], review_scope_sha256: digest(scope), identity: @operation_identity,
              identity_state: @operation_identity.nil? ? 'unbound' : 'current_context' }
          end

          def same_operation_identity?(record)
            record[:operation_binding]&.[](:identity) == @operation_identity
          end

          def valid_command?
            return false unless @command.is_a?(Hash) && @command.keys.sort == %i[declaration implementation intent request_id review scaffold_ref]
            return false unless %w[scaffold_operator_project build_operator_supplied].include?(@command[:intent]) && @command[:request_id].is_a?(String) &&
                                @command[:request_id].match?(/\A[\w.-]{1,128}\z/)
            return false unless declaration? && operation_inputs?

            review = @command[:review]
            review.is_a?(Hash) && review.keys.sort == %i[decision scope_sha256] &&
              %w[approved rejected].include?(review[:decision]) && checksum?(review[:scope_sha256])
          end

          def operation_inputs?
            if @command[:intent] == 'scaffold_operator_project'
              @command[:implementation].nil? && @command[:scaffold_ref].nil?
            else
              reference = @command[:scaffold_ref]
              implementation? && reference.is_a?(Hash) && reference.keys.sort == %i[record_sha256 request_id] &&
                reference[:request_id].is_a?(String) && reference[:request_id] != @command[:request_id] && checksum?(reference[:record_sha256])
            end
          end

          def declaration?
            declaration = @command[:declaration]
            declaration.is_a?(Hash) && declaration.keys.sort == %i[category description helpers name runner_methods] &&
              declaration[:name].is_a?(String) && declaration[:name].match?(/\Alex-[a-z0-9][a-z0-9_-]*\z/) &&
              declaration[:category].is_a?(String) && !declaration[:category].empty? &&
              declaration[:description].is_a?(String) && !declaration[:description].strip.empty? &&
              declaration[:helpers].is_a?(Array) && declaration[:runner_methods].is_a?(Array)
          end

          def implementation?
            implementation = @command[:implementation]
            return false unless implementation.is_a?(Hash) && implementation.keys.sort == %i[files_sha256 mode project_sha256]
            return false unless implementation[:mode] == 'operator_supplied' && checksum?(implementation[:project_sha256])

            files = implementation[:files_sha256]
            files.is_a?(Hash) && !files.empty? && files.all? do |path, checksum|
              path.to_s.match?(%r{\A[\w.-]+(?:/[\w.-]+)*\z}) && !path.to_s.split('/').include?('..') && checksum?(checksum)
            end
          end

          def prepare_directory
            return false if File.symlink?(@directory)

            FileUtils.mkdir_p(@directory, mode: 0o700)
            File.directory?(@directory) && File.realpath(@directory) == @directory
          end

          def execute_once
            key = Digest::SHA256.hexdigest(@command[:request_id])
            @claim_path = File.join(@directory, "#{key}.json")
            @result_path = File.join(@directory, "#{key}-result.json")
            prior = read_record(@claim_path)
            return replay(prior: prior) if prior
            return rejected(:invalid_operator_build_claim) if File.exist?(@claim_path) || File.symlink?(@claim_path)

            write_once(@claim_path, { request_id: @command[:request_id], command_sha256: @command_sha256,
                                      review_scope_sha256: digest(scope), operation_binding: operation_binding,
                                      pid: ::Process.pid, started_at: Time.now.utc.iso8601 })
            outcome = create_and_build
            outcome[:status] == 'task.delayed' ? pending_result(outcome) : save_outcome(outcome)
          rescue Errno::EEXIST => e
            handle_exception(e, level: :warn, operation: :claim_operator_build)
            rejected(:operator_build_busy)
          end

          def replay(prior:)
            return rejected(:operator_request_drift) unless prior[:command_sha256] == @command_sha256
            return rejected(:operator_identity_mismatch) unless same_operation_identity?(prior)

            saved = read_record(@result_path)
            return resume_pending unless saved
            return rejected(:invalid_operator_build_result) unless saved[:command_sha256] == @command_sha256 && saved[:outcome].is_a?(Hash)
            return rejected(:operator_identity_mismatch) unless same_operation_identity?(saved[:outcome])

            saved[:outcome].merge(replayed: true, status: 'task.skipped', original_status: saved[:outcome][:status],
                                  request_id: @command[:request_id], record_sha256: Digest::SHA256.file(@result_path).hexdigest)
          end

          def save_outcome(outcome)
            outcome = outcome.merge(operation_binding: operation_binding)
            write_once(@result_path, { command_sha256: @command_sha256, outcome: outcome })
            outcome.merge(request_id: @command[:request_id], record_sha256: Digest::SHA256.file(@result_path).hexdigest, replayed: false)
          end

          def pending_result(outcome)
            path = @claim_path.sub(/\.json\z/, '-pending.json')
            unless File.exist?(path)
              write_once(path,
                         { command_sha256: @command_sha256, proposal_id: outcome[:proposal_id], operation_binding: operation_binding })
            end
            outcome.merge(request_id: @command[:request_id], command_sha256: @command_sha256, operation_binding: operation_binding)
          end

          def resume_pending
            pending = read_record(@claim_path.sub(/\.json\z/, '-pending.json'))
            return rejected(:operator_build_incomplete) unless pending && pending[:command_sha256] == @command_sha256
            return rejected(:operator_identity_mismatch) unless same_operation_identity?(pending)

            snapshot = read_record(@claim_path.sub(/\.json\z/, '-proposal.json'))
            return rejected(:invalid_pending_proposal) unless snapshot && snapshot[:command_sha256] == @command_sha256
            return rejected(:operator_identity_mismatch) unless same_operation_identity?(snapshot)

            proposal = restore_proposal(snapshot[:proposal])
            return rejected(:invalid_pending_proposal) unless proposal && proposal.id == pending[:proposal_id]

            @proposal_snapshot_sha256 = Digest::SHA256.file(@claim_path.sub(/\.json\z/, '-proposal.json')).hexdigest

            gate = governance_gate(proposal_id: proposal.id)
            return gate.merge(proposal_id: proposal.id, request_id: @command[:request_id]) if gate && gate[:status] == 'task.delayed'
            return save_outcome(gate.merge(proposal_id: proposal.id)) if gate

            write_once(@claim_path.sub(/\.json\z/, '-resume.json'), { command_sha256: @command_sha256, pid: ::Process.pid })
            save_outcome(decide_and_build(proposal: proposal))
          rescue Errno::EEXIST => e
            handle_exception(e, level: :warn, operation: :resume_operator_build)
            rejected(:operator_build_incomplete)
          end

          def restore_proposal(record)
            return unless record.is_a?(Hash) && digest(record.slice(*@command[:declaration].keys)) == digest(@command[:declaration])

            proposer = Legion::Extensions::MindGrowth::Runners::Proposer
            proposal = proposer.get_proposal_object(record[:id]) || Legion::Extensions::MindGrowth::Helpers::ConceptProposal.from_h(record)
            identity = @command[:declaration].keys + %i[id module_name]
            return unless digest(proposal.to_h.slice(*identity)) == digest(record.slice(*identity))

            proposer.persist_proposal(proposal)
            proposal
          end

          def read_record(path)
            return unless File.exist?(path) || File.symlink?(path)
            raise IOError, 'The original operator build receipt is unavailable' unless File.file?(path) && !File.symlink?(path) && File.realpath(path) == path

            File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
              raise IOError, 'Invalid original operator build receipt' unless file.stat.file? && file.stat.nlink == 1

              record = json_load(file.read)
              unless record.is_a?(Hash) && (!record.key?(:schema_version) || record[:schema_version] == 1)
                raise ArgumentError, 'Unsupported original operator build receipt'
              end

              record
            end
          end

          def write_once(path, record)
            File.open(path, 'wx', 0o600) { |file| file.write(json_dump(record)) }
          end

          def create_and_build
            restored = scaffold_operation? ? create_proposal : restore_scaffold_proposal
            return restored unless restored[:success]

            proposal = restored[:proposal]
            return decide_and_build(proposal: proposal) if @command[:review][:decision] == 'rejected'

            gate = governance_gate(proposal_id: proposal.id)
            return gate.merge(proposal_id: proposal.id) if gate

            decide_and_build(proposal: proposal)
          end

          def scaffold_operation? = @command[:intent] == 'scaffold_operator_project'

          def create_proposal
            proposer = Legion::Extensions::MindGrowth::Runners::Proposer
            created = proposer.propose_concept(**@command[:declaration], enrich: false)
            return rejected(:proposal_not_created).merge(intake: created) unless created[:success] == true && created[:proposal].is_a?(Hash)

            id = created[:proposal][:id]
            proposal = proposer.get_proposal_object(id)
            unless proposal && digest(proposal.to_h.slice(*@command[:declaration].keys)) == digest(@command[:declaration])
              return rejected(:proposal_scope_changed)
            end

            snapshot = { command_sha256: @command_sha256, proposal: proposal.to_h, operation_binding: operation_binding }
            write_once(@claim_path.sub(/\.json\z/, '-proposal.json'), snapshot)
            @proposal_snapshot_sha256 = Digest::SHA256.file(@claim_path.sub(/\.json\z/, '-proposal.json')).hexdigest
            { success: true, proposal: proposal }
          end

          def restore_scaffold_proposal
            prior = scaffold_reference_record
            return rejected(:invalid_scaffold_reference) unless prior

            key, saved, outcome = prior.values_at(:key, :saved, :outcome)
            return rejected(:scaffold_scope_changed) unless outcome[:declaration_sha256] == digest(@command[:declaration])
            return rejected(:scaffold_scope_changed) unless outcome[:project_path] == File.join(@root, @command[:declaration][:name])
            return rejected(:invalid_scaffold_inventory) unless outcome[:files_sha256].is_a?(Hash) && outcome[:project_sha256] == digest(outcome[:files_sha256])
            return rejected(:implementation_outside_scaffold) unless descends_from?(original: outcome[:files_sha256])

            snapshot_path = File.join(@directory, "#{key}-proposal.json")
            unless File.file?(snapshot_path) && Digest::SHA256.file(snapshot_path).hexdigest == outcome[:proposal_snapshot_sha256]
              return rejected(:invalid_scaffold_proposal)
            end

            snapshot = read_record(snapshot_path)
            record = snapshot&.[](:proposal)
            return rejected(:invalid_scaffold_proposal) unless record.is_a?(Hash) && record[:id] == outcome[:proposal_id] &&
                                                               snapshot[:command_sha256] == saved[:command_sha256]
            return rejected(:operator_identity_mismatch) unless same_operation_identity?(snapshot)

            proposal = restore_proposal(record)
            return rejected(:proposal_scope_changed) unless proposal

            snapshot = { command_sha256: @command_sha256, proposal: proposal.to_h, operation_binding: operation_binding }
            write_once(@claim_path.sub(/\.json\z/, '-proposal.json'), snapshot)
            { success: true, proposal: proposal }
          end

          def scaffold_reference_record
            reference = @command[:scaffold_ref]
            key = Digest::SHA256.hexdigest(reference[:request_id])
            path = File.join(@directory, "#{key}-result.json")
            return unless File.file?(path) && Digest::SHA256.file(path).hexdigest == reference[:record_sha256]

            saved = read_record(path)
            outcome = saved&.[](:outcome)
            return unless outcome.is_a?(Hash) && outcome[:success] == true && outcome[:intent] == 'scaffold_operator_project'
            return unless same_operation_identity?(outcome)

            { key: key, saved: saved, outcome: outcome }
          end

          def descends_from?(original:)
            before = original.transform_keys(&:to_s)
            after = @command[:implementation][:files_sha256].transform_keys(&:to_s)
            excluded = %w[version.rb client.rb]
            targets = before.keys.select do |path|
              path.match?(%r{\Alib/.+/(?:runners|helpers)/[^/]+\.rb\z}) && !excluded.include?(File.basename(path))
            end
            return false unless (before.keys - after.keys).empty?
            return false unless before.all? { |path, checksum| targets.include?(path) || after[path] == checksum }

            (after.keys - before.keys).all? { |path| path.match?(%r{\Aspec/(?:[\w.-]+/)*[\w.-]+\.rb\z}) }
          end

          def governance_gate(proposal_id:)
            risk = Legion::Extensions::MindGrowth::Runners::RiskAssessor.assess_risk(proposal_id: proposal_id)
            return rejected(:risk_assessment_failed) unless risk.is_a?(Hash) && risk[:success] == true
            return rejected(risk[:recommendation]) if %i[blocked human_required].include?(risk[:recommendation])
            return rejected(:risk_assessment_failed) unless %i[auto_approve governance].include?(risk[:recommendation])

            tally = Legion::Extensions::MindGrowth::Runners::Governance.tally_votes(proposal_id: proposal_id)
            return rejected(:governance_failed) unless tally[:success] == true
            return rejected(:governance_rejected) if tally[:verdict] == :rejected
            if risk[:recommendation] == :governance && tally[:verdict] != :approved
              return { success: false, status: 'task.delayed', pending: true, error: :governance_required }
            end

            nil
          end

          def decide_and_build(proposal:)
            governance = Legion::Extensions::MindGrowth::Runners::Governance
            decision = if @command[:review][:decision] == 'approved'
                         governance.approve_proposal(proposal_id: proposal.id)
                       else
                         governance.reject_proposal(proposal_id: proposal.id)
                       end
            write_once(@claim_path.sub(/\.json\z/, '-review.json'), { command_sha256: @command_sha256, review_scope_sha256: digest(scope),
                                                                   operation_binding: operation_binding, decision: decision })
            unless decision[:success] == true && proposal.status == :approved && proposal.manual_decision == :approved
              return rejected(:operator_build_not_approved).merge(proposal_id: proposal.id, decision: decision)
            end
            return scaffold(proposal: proposal) if scaffold_operation?

            implementation = @command[:implementation].merge(proposal_id: proposal.id)
            result = Legion::Extensions::MindGrowth::Runners::Orchestrator.build_approved_proposal(proposal_id: proposal.id, implementation: implementation)
            return rejected(:invalid_build_result).merge(proposal_id: proposal.id) unless result.is_a?(Hash) && [true, false].include?(result[:success])

            result.merge(status: result[:success] == true ? 'task.completed' : 'task.failed', request_id: @command[:request_id],
                         command_sha256: @command_sha256, proposal_id: proposal.id, replayed: false)
          end

          def scaffold(proposal:)
            return rejected(:codegen_unavailable) unless defined?(Legion::Runner) && defined?(Legion::Extensions::Codegen::Runners::Generate)

            project = File.join(@root, proposal.name)
            if File.symlink?(project) || (File.exist?(project) && (!File.directory?(project) || !Dir.empty?(project)))
              return rejected(:scaffold_destination_not_empty)
            end

            args = proposal.to_h.slice(:module_name, :description, :category, :helpers, :runner_methods)
            args[:name] = proposal.name.delete_prefix('lex-')
            args[:base_path] = @root
            response = Legion::Runner.run(runner_class: Legion::Extensions::Codegen::Runners::Generate,
                                          function: :scaffold_extension, args: args, generate_task: false, check_subtask: false)
            result = response[:result]
            return rejected(:scaffold_failed) unless response[:success] == true && result.is_a?(Hash) && result[:success] == true

            files = project_inventory(project)
            return rejected(:invalid_scaffold_inventory) unless files && !files.empty?

            { success: true, status: 'task.completed', intent: @command[:intent], proposal_id: proposal.id,
              declaration_sha256: digest(@command[:declaration]), proposal_snapshot_sha256: @proposal_snapshot_sha256,
              project_path: project, files_sha256: files, project_sha256: digest(files), codegen: result }
          end

          def project_inventory(project)
            return unless File.directory?(project) && File.realpath(project) == project

            files = {}
            dot_entries = %w[. ..]
            Dir.glob(File.join(project, '**', '*'), File::FNM_DOTMATCH).sort.each do |path|
              next if dot_entries.include?(File.basename(path))

              info = File.lstat(path)
              return nil if info.symlink? || (!info.file? && !info.directory?)
              next if info.directory?
              return nil unless info.nlink == 1

              files[path.delete_prefix("#{project}/")] = Digest::SHA256.file(path).hexdigest
            end
            files
          end

          def canonical(value)
            case value
            when Hash then value.sort_by { |key, _| key.to_s }.to_h.transform_values { |item| canonical(item) }
            when Array then value.map { |item| canonical(item) }
            else value
            end
          end

          def digest(value) = Digest::SHA256.hexdigest(json_dump(canonical(value)))
          def checksum?(value) = value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
          def rejected(reason) = { success: false, status: 'task.failed', error: reason }
        end
      end
    end
  end
end
