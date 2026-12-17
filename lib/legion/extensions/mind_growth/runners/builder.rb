# frozen_string_literal: true

module Legion
  module Extensions
    module MindGrowth
      module Runners
        module Builder
          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)

          extend self

          def build_extension(proposal_id:, base_path: nil, **)
            proposal = find_proposal(proposal_id)
            return { success: false, error: :not_found } unless proposal

            pipeline = Helpers::BuildPipeline.new(proposal)
            proposal.transition!(:building)
            persist_proposal(proposal)
            base_path ||= ::Dir.pwd

            run_stage(pipeline, :scaffold,  -> { scaffold_stage(proposal, base_path) })
            run_stage(pipeline, :implement, -> { implement_stage(proposal, base_path) }) unless pipeline.failed?
            run_stage(pipeline, :test,      -> { test_stage(proposal, base_path) }) unless pipeline.failed?
            run_stage(pipeline, :validate,  -> { validate_stage(proposal, base_path) }) unless pipeline.failed?
            run_stage(pipeline, :register,  -> { register_stage(proposal) }) unless pipeline.failed?

            proposal.transition!(pipeline.complete? ? :passing : :build_failed)
            persist_proposal(proposal)
            log.info "[mind_growth:builder] #{proposal.name}: #{pipeline.stage}"
            { success: pipeline.complete?, pipeline: pipeline.to_h, proposal: proposal.to_h }
          rescue ArgumentError => e
            { success: false, error: e.message }
          end

          def build_status(proposal_id:, **)
            proposal = find_proposal(proposal_id)
            return { success: false, error: :not_found } unless proposal

            { success: true, name: proposal.name, status: proposal.status }
          end

          private

          def find_proposal(proposal_id)
            return nil unless defined?(Runners::Proposer) && Runners::Proposer.respond_to?(:get_proposal_object)

            Runners::Proposer.get_proposal_object(proposal_id)
          end

          def persist_proposal(proposal)
            return unless defined?(Runners::Proposer) && Runners::Proposer.respond_to?(:persist_proposal)

            Runners::Proposer.persist_proposal(proposal)
          end

          def run_stage(pipeline, stage, callable)
            return if pipeline.stage != stage

            max_attempts = Helpers::Constants::MAX_FIX_ATTEMPTS
            attempt = 0

            loop do
              attempt += 1
              result = callable.call
              pipeline.advance!(result)

              break if result[:success] || pipeline.failed? || attempt >= max_attempts
            end
          end

          def ext_path(proposal, base_path)
            name = strip_lex_prefix(proposal.name)
            ::File.join(base_path, "lex-#{name}")
          end

          def strip_lex_prefix(name)
            name.to_s.delete_prefix('lex-')
          end

          def proposal_id_for(proposal)
            proposal.id if proposal.respond_to?(:id)
          end

          # --- Scaffold Stage ---
          # Delegates to lex-codegen when loaded; stubs otherwise
          def scaffold_stage(proposal, base_path)
            unless codegen_available?
              return { success: true, stage: :scaffold, files: 0, message: 'scaffold requires lex-codegen',
                       proposal_id: proposal_id_for(proposal),
                       path: ext_path(proposal, base_path) }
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
              proposal_id: proposal_id_for(proposal) }
          end

          # --- Implement Stage ---
          # Delegates to lex-codegen FromGap when loaded; falls back to legion-llm; stubs otherwise
          def implement_stage(proposal, base_path)
            unless llm_available? || codegen_from_gap_available?
              return { success: true, stage: :implement,
                       message: 'implementation requires legion-llm or lex-codegen',
                       proposal_id: proposal_id_for(proposal),
                       path: ext_path(proposal, base_path) }
            end

            path = ext_path(proposal, base_path)
            target_files = implementation_targets(path)

            if target_files.empty?
              return { success: true, stage: :implement, files_implemented: 0,
                       message: 'no implementation targets found',
                       proposal_id: proposal_id_for(proposal),
                       path: path }
            end

            files_implemented = 0
            errors = []

            target_files.each do |file_path|
              result = implement_file(file_path, proposal)
              if result[:success]
                files_implemented += 1
              else
                errors << "#{::File.basename(file_path)}: #{result[:error]}"
              end
            end

            success = errors.empty?
            { success: success, stage: :implement, files_implemented: files_implemented,
              total_files: target_files.size, error: success ? nil : errors.join('; '),
              proposal_id: proposal_id_for(proposal),
              path: path }
          end

          # --- Test Stage ---
          # Delegates to lex-exec bundler runners when loaded; stubs otherwise
          def test_stage(proposal, base_path)
            unless exec_available?
              return { success: true, stage: :test, message: 'testing requires lex-exec',
                       proposal_id: proposal_id_for(proposal),
                       path: ext_path(proposal, base_path) }
            end

            path    = ext_path(proposal, base_path)
            pid     = proposal_id_for(proposal)
            install = Legion::Extensions::Exec::Runners::Bundler.install(path: path)
            unless install[:success]
              return { success: false, stage: :test, step: :install,
                       error: install[:stderr] || install[:error],
                       proposal_id: pid, path: path }
            end

            run_test_suite(path: path, pid: pid)
          end

          def run_test_suite(path:, pid:)
            rspec   = Legion::Extensions::Exec::Runners::Bundler.exec_rspec(path: path)
            rubocop = Legion::Extensions::Exec::Runners::Bundler.exec_rubocop(path: path)

            rspec_ok   = rspec[:success] && (rspec.dig(:parsed, :failures) || 0).zero?
            rubocop_ok = rubocop[:success]

            errors = build_test_errors(rspec: rspec, rubocop: rubocop, rspec_ok: rspec_ok, rubocop_ok: rubocop_ok)

            { success: rspec_ok && rubocop_ok, stage: :test,
              rspec: rspec[:parsed] || { raw: rspec[:stdout] },
              rubocop: rubocop[:parsed] || { raw: rubocop[:stdout] },
              error: errors.empty? ? nil : errors,
              proposal_id: pid,
              path: path }
          end

          def build_test_errors(rspec:, rubocop:, rspec_ok:, rubocop_ok:)
            [
              (rspec_ok ? nil : "rspec: #{rspec[:parsed] || rspec[:stderr]}"),
              (rubocop_ok ? nil : "rubocop: #{rubocop[:parsed] || rubocop[:stderr]}")
            ].compact.join('; ')
          end

          # --- Validate Stage ---
          # Delegates to lex-codegen validators when loaded; stubs otherwise
          def validate_stage(proposal, base_path)
            unless codegen_available?
              return { success: true, stage: :validate, message: 'validation requires lex-codegen',
                       proposal_id: proposal_id_for(proposal),
                       path: ext_path(proposal, base_path) }
            end

            path      = ext_path(proposal, base_path)
            structure = Legion::Extensions::Codegen::Runners::Validate.validate_structure(path: path)
            gemspec   = Legion::Extensions::Codegen::Runners::Validate.validate_gemspec(path: path)

            valid = structure[:valid] && gemspec[:valid]
            { success: valid, stage: :validate, structure: structure, gemspec: gemspec,
              error: valid ? nil : "structure: #{structure[:missing]}, gemspec: #{gemspec[:issues]}",
              proposal_id: proposal_id_for(proposal),
              path: path }
          end

          # --- Register Stage ---
          # Delegates registration to the consolidated metacognition registry.
          def register_stage(proposal)
            unless registry_available?
              return { success: false, stage: :register,
                       error: 'registration requires lex-agentic-self metacognition registry',
                       proposal_id: proposal_id_for(proposal) }
            end

            result = Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry.register_extension(
              name:        proposal.name,
              module_name: proposal.module_name,
              category:    proposal.category.to_s,
              description: proposal.description
            )

            { success: result[:success], stage: :register, error: result[:error],
              proposal_id: proposal_id_for(proposal) }
          end

          # --- LLM implementation helpers ---
          def implementation_targets(path)
            runners = ::Dir.glob(::File.join(path, 'lib/**/runners/*.rb'))
            helpers = ::Dir.glob(::File.join(path, 'lib/**/helpers/*.rb'))
            (runners + helpers).reject { |f| f.end_with?('version.rb', 'client.rb') }
          end

          def implement_file(file_path, proposal)
            return legacy_implement_file(file_path, proposal) unless codegen_from_gap_available?

            result = Legion::Extensions::Codegen::Runners::FromGap.implement_stub(
              file_path: file_path,
              context:   proposal_context(proposal)
            )
            return { success: false, error: result[:error] || result[:reason] } unless result[:success]

            if eval_available?
              review = Legion::Extensions::Eval::Runners::CodeReview.review_generated(
                code: result[:code], spec_code: nil, context: { source: :mind_growth }
              )
              return { success: false, error: "review #{review[:verdict]}: #{review[:issues]&.join(', ')}" } unless review[:passed]
            end

            ::File.write(file_path, result[:code])
            { success: true, path: file_path }
          rescue StandardError => e
            { success: false, error: e.message }
          end

          def legacy_implement_file(file_path, proposal)
            stub_content = ::File.read(file_path)
            prompt = file_implementation_prompt(stub_content, proposal)

            response = Legion::LLM.chat( # rubocop:disable Legion/HelperMigration/DirectLlm
              message: prompt,
              caller:  { extension: 'lex-mind-growth', operation: 'build' },
              intent:  { capability: :reasoning }
            )
            content = implementation_content(response, prompt)
            code = extract_ruby_code(content)

            ::File.write(file_path, code)
            { success: true, path: file_path }
          rescue StandardError => e
            { success: false, error: e.message }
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

          def implementation_content(response, prompt)
            return response.strip if response.is_a?(String)
            return response.content if response.respond_to?(:content)

            if response.respond_to?(:ask)
              response.with_instructions(implementation_instructions) if response.respond_to?(:with_instructions)
              asked = response.ask(prompt)
              return implementation_content(asked, prompt)
            end

            return nil unless response.is_a?(Hash)

            response[:content] || response['content'] ||
              response.dig(:message, :content) || response.dig('message', 'content') ||
              response[:response] || response['response']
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

          def llm_available?
            defined?(Legion::LLM) && Legion::LLM.respond_to?(:started?) && Legion::LLM.started?
          end
        end
      end
    end
  end
end
