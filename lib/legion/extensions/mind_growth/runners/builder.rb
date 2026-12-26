# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/model_response'
require 'legion/extensions/mind_growth/helpers/build_pipeline'
require 'legion/extensions/mind_growth/helpers/build_workspace'
require 'legion/extensions/mind_growth/helpers/verified_build'
require 'legion/extensions/mind_growth/runners/proposer'

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Builder
          include Legion::Extensions::MindGrowth::Helpers::ModelResponse

          extend self

          def build_extension(proposal_id:, base_path: nil, require_verifier: false, implementation: nil, **)
            return { success: false, error: :verified_build_required } if implementation && !require_verifier

            proposal = find_proposal(proposal_id)
            unless proposal
              log.warn "operation=build_extension proposal_id=#{proposal_id} reason=not_found"
              return { success: false, error: :not_found }
            end

            pipeline = Legion::Extensions::MindGrowth::Helpers::BuildPipeline.new(proposal: proposal)
            return rejected_build(proposal: proposal, pipeline: pipeline) if proposal.status == :rejected

            helper = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace
            workspace = helper.new if require_verifier || helper.verifier_available?
            target = build_target(proposal: proposal, workspace: workspace, base_path: base_path, require_review: require_verifier)
            unless target[:success]
              pipeline.advance!(target.merge(step: :preflight, retryable: false))
              log.warn "operation=build_extension proposal_id=#{proposal_id} status=held reason=#{target[:error]}"
              return target.merge(pipeline: pipeline.to_h, proposal: proposal.to_h)
            end
            log.debug { "operation=build_extension proposal_id=#{proposal_id} extension=#{proposal.name} stage=#{pipeline.stage}" }
            proposal.transition!(:building)
            persist_proposal(proposal)
            verified = if require_verifier
                         Legion::Extensions::MindGrowth::Helpers::VerifiedBuild.new(
                           proposal: proposal, path: ext_path(proposal, target.fetch(:path)), implementation: implementation
                         )
                       end
            run_stages(pipeline: pipeline, workspace: workspace, proposal: proposal, base_path: target.fetch(:path), verified: verified)

            return rejected_build(proposal: proposal, pipeline: pipeline) if proposal.status == :rejected

            finish_build(proposal: proposal, pipeline: pipeline)
          end

          def build_status(proposal_id:, **)
            proposal = find_proposal(proposal_id)
            log.debug { "operation=build_status proposal_id=#{proposal_id} status=#{proposal&.status || :not_found}" }
            return { success: false, error: :not_found } unless proposal

            { success: true, name: proposal.name, status: proposal.status }
          end

          private

          def build_target(proposal:, workspace:, base_path:, require_review:)
            return workspace.prepare(proposal: proposal, base_path: base_path, writing: true, require_review: require_review) if workspace

            # Direct callers can still prepare a separate manual scaffold.
            path = base_path || ::Dir.pwd
            if Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.working_project?(path: ext_path(proposal, path))
              return { success: false, error: :base_path_in_working_tree }
            end

            { success: true, path: path }
          end

          def run_stages(pipeline:, workspace:, proposal:, base_path:, verified: nil)
            current = lambda do
              next workspace.writable? if workspace

              proposal.status == :building && !Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.working_project?(path: ext_path(proposal, base_path))
            end
            pipeline.run_stage!(stage: :scaffold, current: current) do
              verified ? verified.scaffold { scaffold_stage(proposal, base_path) } : scaffold_stage(proposal, base_path)
            end
            pipeline.run_stage!(stage: :implement, current: current) do
              if verified
                verified.implement(targets: implementation_targets(ext_path(proposal, base_path)), current: current) do |file|
                  implementation_source(file_path: file, proposal: proposal)
                end
              else
                implement_stage(proposal, base_path, &current)
              end
            end
            checked = -> { current.call && (!verified || verified.current?) }
            pipeline.run_stage!(stage: :test, current: checked) { workspace ? workspace.verify(status: :building) : test_stage(proposal, base_path) }
            pipeline.run_stage!(stage: :validate, current: checked) { validate_stage(proposal, base_path) }
            pipeline.run_stage!(stage: :register, current: checked) { register_stage(proposal) }
          end

          def finish_build(proposal:, pipeline:)
            proposal_id = proposal.id
            failure = pipeline.errors.last
            unavailable = failure.slice(:stage, :reason) if failure && failure[:unavailable]
            proposal.transition!(pipeline.complete? ? :passing : :build_failed, unavailable_stage: unavailable)
            persist_proposal(proposal)
            if pipeline.complete?
              log.info "operation=build_extension proposal_id=#{proposal_id} extension=#{proposal.name} status=passing duration_ms=#{pipeline.duration_ms}"
            else
              reason = failure[:reason] || (failure[:error] == 'build timeout exceeded' ? :timeout : :attempts_exhausted)
              log.warn "operation=build_extension proposal_id=#{proposal_id} extension=#{proposal.name} status=failed stage=#{failure[:stage]} " \
                       "reason=#{reason} errors=#{pipeline.errors.size} duration_ms=#{pipeline.duration_ms}"
            end
            { success: pipeline.complete?, pipeline: pipeline.to_h, proposal: proposal.to_h }
          end

          def rejected_build(proposal:, pipeline:)
            pipeline.advance!({ success: false, reason: :not_approved, error: :not_approved, retryable: false })
            log.warn "operation=build_extension proposal_id=#{proposal.id} status=held reason=not_approved"
            { success: false, error: :not_approved, pipeline: pipeline.to_h, proposal: proposal.to_h }
          end

          def find_proposal(proposal_id)
            Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(proposal_id)
          end

          def persist_proposal(proposal)
            Legion::Extensions::MindGrowth::Runners::Proposer.persist_proposal(proposal)
          end

          def ext_path(proposal, base_path)
            name = strip_lex_prefix(proposal.name)
            ::File.join(base_path, "lex-#{name}")
          end

          def strip_lex_prefix(name)
            name.to_s.delete_prefix('lex-')
          end

          def unavailable_stage(stage:, reason:, message:, proposal:, path: nil, **)
            { success: false, stage: stage, reason: reason, error: message, message: message, retryable: false, unavailable: true,
              proposal_id: proposal.id, path: path }
          end

          # A caller may already have supplied a scaffold. A missing generator
          # alone cannot establish that anything was created.
          def scaffold_stage(proposal, base_path)
            unless codegen_available?
              path = ext_path(proposal, base_path)
              targets = implementation_targets(path)
              if targets.empty?
                return unavailable_stage(stage: :scaffold, reason: :codegen_unavailable, message: 'scaffold requires lex-codegen',
                                         proposal: proposal, path: path)
              end

              return { success: true, stage: :scaffold, files: 0, existing_files: targets.size, source: :existing, proposal_id: proposal.id, path: path }
            end

            name = strip_lex_prefix(proposal.name)
            result = Legion::Extensions::Codegen::Runners::Generate.scaffold_extension(
              name:           name,
              module_name:    proposal.module_name,
              description:    proposal.description || "#{proposal.name} cognitive extension",
              category:       proposal.category,
              helpers:        proposal.helpers || [],
              runner_methods: proposal.runner_methods || [],
              base_path:      base_path
            )

            { success: result[:success], stage: :scaffold, files: result[:files_created] || 0,
              path: result[:path] || ext_path(proposal, base_path), error: result[:error],
              proposal_id: proposal.id }
          end

          def implement_stage(proposal, base_path, &)
            path = ext_path(proposal, base_path)
            target_files = implementation_targets(path)

            if target_files.empty?
              return unavailable_stage(stage: :implement, reason: :no_targets, message: 'no implementation targets found',
                                       proposal: proposal, path: path)
            end
            unless codegen_from_gap_available? || llm_connected?
              return unavailable_stage(stage: :implement, reason: :implementation_unavailable,
                                       message: 'implementation requires legion-llm or lex-codegen', proposal: proposal, path: path)
            end

            files_implemented = 0
            errors = []

            target_files.each do |file_path|
              result = implement_file(file_path, proposal, &)
              if result[:error] == :stale_workspace
                return unavailable_stage(stage: :implement, reason: :stale_workspace, message: 'build workspace changed', proposal: proposal)
              end
              if result[:error] == :llm_unavailable
                return unavailable_stage(stage: :implement, reason: :llm_unavailable, message: 'model unavailable for implementation',
                                         proposal: proposal, path: path)
              end

              if result[:success] == true
                files_implemented += 1
              else
                errors << "#{::File.basename(file_path)}: #{result[:error]}"
              end
            end

            success = errors.empty?
            { success: success, stage: :implement, files_implemented: files_implemented,
              total_files: target_files.size, error: success ? nil : errors.join('; '),
              proposal_id: proposal.id,
              path: path }
          end

          def test_stage(proposal, base_path)
            unless exec_available?
              return unavailable_stage(stage: :test, reason: :exec_unavailable, message: 'testing requires lex-exec',
                                       proposal: proposal, path: ext_path(proposal, base_path))
            end

            path    = ext_path(proposal, base_path)
            pid     = proposal.id
            install = Legion::Extensions::Exec::Runners::Bundler.install(path: path)
            unless install[:success] == true
              return { success: false, stage: :test, step: :install,
                       error: install[:stderr] || install[:error],
                       proposal_id: pid, path: path }
            end

            run_test_suite(path: path, pid: pid)
          end

          def run_test_suite(path:, pid:)
            rspec   = Legion::Extensions::Exec::Runners::Bundler.exec_rspec(path: path)
            rubocop = Legion::Extensions::Exec::Runners::Bundler.exec_rubocop(path: path)

            workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.new
            workspace.checks(rspec: rspec, rubocop: rubocop, verified: false).merge(stage: :test, proposal_id: pid, path: path)
          end

          def validate_stage(proposal, base_path)
            unless defined?(Legion::Extensions::Codegen::Runners::Validate)
              return unavailable_stage(stage: :validate, reason: :validation_unavailable, message: 'validation requires lex-codegen',
                                       proposal: proposal, path: ext_path(proposal, base_path))
            end

            path      = ext_path(proposal, base_path)
            structure = Legion::Extensions::Codegen::Runners::Validate.validate_structure(path: path)
            gemspec   = Legion::Extensions::Codegen::Runners::Validate.validate_gemspec(path: path)

            valid = structure[:valid] == true && gemspec[:valid] == true
            { success: valid, stage: :validate, structure: structure, gemspec: gemspec,
              error: valid ? nil : "structure: #{structure[:missing]}, gemspec: #{gemspec[:issues]}",
              proposal_id: proposal.id,
              path: path }
          end

          # --- Register Stage ---
          # Delegates registration to the consolidated metacognition registry.
          def register_stage(proposal)
            unless registry_available?
              return unavailable_stage(stage: :register, reason: :registry_unavailable,
                                       message: 'registration requires lex-agentic-self metacognition registry', proposal: proposal)
            end

            result = Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry.register_extension(
              name:        proposal.name,
              module_name: proposal.module_name,
              category:    proposal.category.to_s,
              description: proposal.description
            )

            { success: result[:success], stage: :register, error: result[:error],
              proposal_id: proposal.id }
          end

          # --- LLM implementation helpers ---
          def implementation_targets(path)
            runners = ::Dir.glob(::File.join(path, 'lib/**/runners/*.rb'))
            helpers = ::Dir.glob(::File.join(path, 'lib/**/helpers/*.rb'))
            (runners + helpers).reject { |f| f.end_with?('version.rb', 'client.rb') }
          end

          def implementation_source(file_path:, proposal:)
            if codegen_from_gap_available?
              return Legion::Extensions::Codegen::Runners::FromGap.implement_stub(
                file_path: file_path, context: proposal_context(proposal), **codegen_options
              )
            end
            return { success: false, error: :llm_unavailable } unless llm_connected?

            content = model_text(prompt: file_implementation_prompt(::File.read(file_path), proposal),
                                 system: implementation_instructions, intent: { capability: :reasoning },
                                 caller: { extension: 'lex-mind-growth', operation: 'build', phase: 'implement', class: name },
                                 operation: :implement_with_model, proposal_id: proposal.id)
            { success: true, code: extract_ruby_code(content) }
          end

          def implement_file(file_path, proposal, &)
            return { success: false, error: :stale_workspace } unless yield
            return implement_with_model(file_path, proposal, &) unless codegen_from_gap_available?

            result = Legion::Extensions::Codegen::Runners::FromGap.implement_stub(file_path: file_path,
                                                                                  context:   proposal_context(proposal),
                                                                                  **codegen_options)
            return { success: false, error: result[:error] || result[:reason] } unless result[:success] == true
            return { success: false, error: 'missing model implementation' } unless result[:code].is_a?(String) && !result[:code].strip.empty?

            if eval_available?
              review = Legion::Extensions::Eval::Runners::CodeReview.review_generated(
                code: result[:code], spec_code: nil, context: { source: :mind_growth }
              )
              unless review[:passed] == true && review[:verdict].to_s == 'approve'
                return { success: false, error: "review #{review[:verdict]}: #{review[:issues]&.join(', ')}" }
              end
            end

            return { success: false, error: :stale_workspace } unless yield

            ::File.write(file_path, result[:code])
            { success: true, path: file_path }
          rescue IOError, SystemCallError, Timeout::Error => e
            handle_exception(e, level: :warn, operation: :implement_file, proposal_id: proposal.id)
            { success: false, error: e.message }
          end

          def implement_with_model(file_path, proposal, &)
            stub_content = ::File.read(file_path)
            prompt = file_implementation_prompt(stub_content, proposal)

            content = model_text(
              prompt: prompt, system: implementation_instructions, intent: { capability: :reasoning },
              caller: { extension: 'lex-mind-growth', operation: 'build', phase: 'implement', class: Legion::Extensions::MindGrowth::Runners::Builder.name },
              operation: :implement_with_model, proposal_id: proposal.id
            )
            code = extract_ruby_code(content)
            return { success: false, error: 'missing model implementation' } if code.strip.empty?
            return { success: false, error: :stale_workspace } unless yield

            ::File.write(file_path, code)
            { success: true, path: file_path }
          end

          def proposal_context(proposal)
            {
              name:        proposal.name,
              category:    proposal.category,
              description: proposal.description,
              metaphor:    proposal.metaphor
            }
          end

          def implementation_instructions
            <<~INSTRUCTIONS
              You are a Ruby code generator for LegionIO cognitive extensions.
              You receive a stub Ruby file and a description of the extension's purpose.
              Replace stub method bodies with real implementations.

              Rules:
              - Return ONLY the complete Ruby file content, no markdown fencing, no explanation
              - Keep the exact module/class/method structure and signatures
              - Keep `# frozen_string_literal: true` on line 1
              - Runner methods must return `{ success: true/false, ... }` hashes
              - Use in-memory state only (instance variables, no database, no external APIs)
              - Helper classes may use initialize for state setup
              - Follow Ruby style: 2-space indent, snake_case methods
              - Do not add require statements
              - Do not add comments unless the logic is non-obvious
            INSTRUCTIONS
          end

          def file_implementation_prompt(stub_content, proposal)
            parts = ['Implement this LegionIO extension file.']
            parts << "Extension: #{proposal.name}"
            parts << "Category: #{proposal.category}"
            parts << "Description: #{proposal.description}"
            parts << "Metaphor: #{proposal.metaphor}" if proposal.metaphor
            parts << ''
            parts << 'Current stub:'
            parts << stub_content
            parts.join("\n")
          end

          def extract_ruby_code(content)
            return '' unless content

            code = if content.match?(/```ruby\s*\n/)
                     content.match(/```ruby\s*\n(.*?)```/m)&.captures&.first || content
                   elsif content.match?(/```\s*\n/)
                     content.match(/```\s*\n(.*?)```/m)&.captures&.first || content
                   else
                     content
                   end
            "#{code.strip}\n"
          end

          def codegen_options
            settings = Legion::Settings.get.dig(:extensions, :mind_growth) || Legion::Extensions::MindGrowth.default_settings
            limits = settings.fetch(:canary_limits)
            route = settings.dig(:local_verification, :enrollment, :route) || {}
            { provider: route[:provider], instance: route[:instance], model: route[:model], maximum_attempts: 1,
              max_tokens: limits.fetch(:output_tokens) }
          end

          # --- Dependency availability checks ---
          def codegen_available?
            defined?(Legion::Extensions::Codegen::Runners::Generate)
          end

          def codegen_from_gap_available?
            defined?(Legion::Extensions::Codegen::Runners::FromGap) &&
              Legion::Extensions::Codegen::Runners::FromGap.respond_to?(:implement_stub)
          end

          def eval_available?
            defined?(Legion::Extensions::Eval::Runners::CodeReview) &&
              Legion::Extensions::Eval::Runners::CodeReview.respond_to?(:review_generated)
          end

          def exec_available?
            defined?(Legion::Extensions::Exec::Runners::Bundler)
          end

          def registry_available?
            defined?(Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry)
          end
        end
      end
    end
  end
end
