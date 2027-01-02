# frozen_string_literal: true

require 'pathname'
require 'legion/logging'
require 'legion/extensions/mind_growth/settings'
require 'legion/extensions/mind_growth/runners/proposer'

module Legion
  module Extensions
    module MindGrowth
      module Helpers
        # A project check belongs to one approved proposal. Resolve the
        # operator's workspace before a build, then again at verification.
        class BuildWorkspace
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          def self.verifier_available?(**)
            # Exec is optional. Its 0.1.11 verifier runs only on a local host.
            defined?(Legion::Extensions::Exec::Runners::Bundler) &&
              Legion::Extensions::Exec::Runners::Bundler.respond_to?(:verify_project)
          end

          # A cheap wake hint only. The runner must reopen bounded original
          # records and native owner custody before reporting their status.
          def self.assessment_references?(root:, **)
            return false unless root.is_a?(String) && !root.empty?

            directory = File.join(root, 'contract-preparation')
            File.directory?(directory) && Dir.each_child(directory).any? { |name| name.match?(/\A[0-9a-f]{16}-[0-9a-f]{64}\.json\z/) }
          end

          # A configured parent can be outside the checkout even when its
          # named project is the checkout itself. Compare the actual directories.
          def self.working_project?(path:, **)
            File.exist?(path) && Pathname.pwd.realpath.ascend.any? { |parent| File.identical?(parent, path) }
          end

          def resolve(base_path: nil, **)
            configured = settings[:base_path]
            return { success: false, error: :base_path_required } unless configured.is_a?(String) && !configured.strip.empty?
            return { success: false, error: :invalid_base_path } unless base_path.nil? || base_path.is_a?(String) || base_path.is_a?(Pathname)

            root = Pathname.new(configured).realpath
            target = base_path ? Pathname.new(base_path).realpath : root
            return { success: false, error: :invalid_base_path } unless root.directory? && target.directory? && target.ascend.include?(root)

            directory = Pathname.pwd.realpath
            working_tree = directory.ascend.find { |parent| parent.join('.git').exist? } || directory
            return { success: false, error: :base_path_in_working_tree } if root.ascend.include?(working_tree) || target.ascend.include?(working_tree)

            { success: true, path: target.to_s }
          rescue SystemCallError, ArgumentError => e
            handle_exception(e, level: :warn, operation: :resolve_build_workspace)
            { success: false, error: :invalid_base_path }
          end

          # Only the configured preparation workspace may be created. Its
          # parent owns the validated-* trial directories and must be private.
          def preparation_root
            configured = settings[:base_path]
            return { success: false, error: :base_path_required } unless configured.is_a?(String) && configured.start_with?('/')

            root = Pathname.new(configured).realdirpath
            parent = root.parent
            return { success: false, error: :invalid_base_path } unless root.to_s == configured && parent.owned? && parent.stat.mode.nobits?(0o077)

            working_tree = Pathname.pwd.realpath.ascend.find { |dir| dir.join('.git').exist? } || Pathname.pwd.realpath
            return { success: false, error: :base_path_in_working_tree } if root.ascend.include?(working_tree)

            root.mkdir(0o700) unless root.exist?
            return { success: false, error: :invalid_base_path } unless root.owned? && root.stat.mode.nobits?(0o077) && !root.symlink?

            resolve
          rescue SystemCallError, ArgumentError => e
            handle_exception(e, level: :warn, operation: :provision_growth_workspace)
            { success: false, error: :invalid_base_path }
          end

          def prepare(proposal:, base_path: nil, writing: false, require_review: false, **)
            @proposal = nil
            @writing = writing
            @require_review = require_review
            return { success: false, error: :disabled } unless settings[:enabled] == true
            return { success: false, error: :not_approved } unless proposal&.status == :approved
            return { success: false, error: :owner_approval_required } unless reviewed?(proposal: proposal)
            return { success: false, error: :exec_unavailable } unless Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.verifier_available?
            return { success: false, error: :disabled } if Legion::Extensions::Exec.settings[:enabled] == false

            name = proposal.name.to_s.delete_prefix('lex-')
            return { success: false, error: :invalid_project } unless name.match?(/\A[a-z0-9][a-z0-9_-]*\z/)

            root = resolve(base_path: base_path)
            return root unless root[:success]

            @path = File.join(root[:path], "lex-#{name}")
            return { success: false, error: :invalid_project } if File.symlink?(@path)
            return { success: false, error: :base_path_in_working_tree } if @writing && self.class.working_project?(path: @path)

            @name = proposal.name.dup
            @proposal = proposal
            root
          end

          def writable?(**)
            @writing && current?(status: :building)
          end

          def verify(status: :approved, **)
            return refused(reason: :not_approved) unless current?(status: status)
            return refused(reason: :invalid_project) unless File.directory?(@path)

            result = Legion::Extensions::Exec::Runners::Bundler.verify_project(path: @path)
            return refused(reason: :stale_verification) unless current?(status: status)
            return refused(reason: :unverified_checks) unless result.is_a?(Hash)

            report = checks(rspec: result[:rspec], rubocop: result[:rubocop], verified: true)
            if result[:success] != true || !report[:success] || result[:error] || result[:timeout] || result[:truncated]
              report = report.merge(refused(reason: result[:error] || :unverified_checks))
            end
            log.info "operation=verify_project proposal_id=#{@proposal.id} success=#{report[:success]} reason=#{report[:reason]}"
            report.merge(stage: :test, proposal_id: @proposal.id, path: @path)
          end

          # Older Exec clients report parsed counts but no outside-example
          # errors. The local verifier provides the richer, mandatory evidence.
          def checks(rspec:, rubocop:, verified:, **)
            suite_ok = suite_passed?(result: rspec, verified: verified)
            lint_ok = lint_passed?(result: rubocop, verified: verified)
            errors = []
            errors << "rspec: #{summary(result: rspec)}" unless suite_ok
            errors << "rubocop: #{summary(result: rubocop)}" unless lint_ok
            report = { success: errors.empty?, error: errors.empty? ? nil : errors.join('; ') }
            report[:rspec] = details(result: rspec, verified: verified) if rspec.is_a?(Hash)
            report[:rubocop] = details(result: rubocop, verified: verified) if rubocop.is_a?(Hash)
            if (!suite_ok && rspec.is_a?(Hash) && rspec[:success]) || (!lint_ok && rubocop.is_a?(Hash) && rubocop[:success])
              report[:reason] = :unverified_checks
              report[:retryable] = false
            end
            report
          end

          private

          def reviewed?(proposal:)
            !@require_review || proposal.manual_decision == :approved || proposal.passing_evaluation?
          end

          def refused(reason:)
            { success: false, error: reason, reason: reason, retryable: false }
          end

          def details(result:, verified:)
            return result[:parsed] if result[:parsed].is_a?(Hash)

            verified ? result.slice(:error, :exit_code) : { raw: result[:stdout] }
          end

          def current?(status:)
            return false unless %i[approved building].include?(status)
            return false unless @proposal && @proposal.status == status && @proposal.name == @name && settings[:enabled] == true
            return false unless reviewed?(proposal: @proposal)
            return false unless self.class.verifier_available?
            return false if @writing && self.class.working_project?(path: @path)
            return false if Legion::Extensions::Exec.settings[:enabled] == false
            return false unless @proposal.equal?(Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(@proposal.id))

            directory = File.dirname(@path)
            !File.symlink?(@path) && resolve(base_path: directory)[:path] == directory
          end

          def summary(result:)
            return 'check not run' unless result.is_a?(Hash)

            result[:parsed] || result[:error] || result[:stderr] || 'missing summary'
          end

          def completed?(result:, verified:)
            return false unless result.is_a?(Hash) && result[:success] == true && result[:parsed].is_a?(Hash)
            return false if result[:timeout] || result[:truncated] || result[:error]

            (!verified && !result.key?(:exit_code)) || (result[:exit_code].is_a?(Integer) && result[:exit_code].zero?)
          end

          def suite_passed?(result:, verified:)
            return false unless completed?(result: result, verified: verified)

            counts = result[:parsed]
            if verified || counts.key?(:errors_outside_of_examples)
              errors = counts[:errors_outside_of_examples]
              return false unless errors.is_a?(Integer) && errors.zero?
            end
            examples, failures, pending, passed = counts.values_at(:examples, :failures, :pending, :passed)
            return false unless examples.is_a?(Integer) && examples.positive? && failures.is_a?(Integer) && failures.zero?
            return false unless pending.is_a?(Integer) && pending.between?(0, examples - 1)

            passed == true || (passed.is_a?(Integer) && passed == examples - pending)
          end

          def lint_passed?(result:, verified:)
            return false unless completed?(result: result, verified: verified)

            lint = result[:parsed]
            return false if verified && !(lint[:files].is_a?(Integer) && lint[:files].positive?)

            lint[:clean] == true && lint[:offenses].is_a?(Integer) && lint[:offenses].zero?
          end
        end
      end
    end
  end
end
