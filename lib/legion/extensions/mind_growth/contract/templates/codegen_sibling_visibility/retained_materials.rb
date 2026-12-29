# frozen_string_literal: true

require 'digest/sha2'
require 'prism'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_literals'
require 'legion/extensions/mind_growth/contract/validation'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module CodegenSiblingVisibility
            # Requalify each independent behavior on the authenticated parent.
            # Carry only the checks which actually pass on that implementation.
            module RetainedMaterials
              PRIORS = [Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling,
                        Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingLiterals].freeze
              BEHAVIORAL_EXCEPTION = 'RSpec::Expectations::ExpectationNotMetError'

              def recipe_for_parent(role:, parent:)
                definition = const_get(:DEFINITION, false)
                recipe = definition.fetch(:roles).fetch(role)
                return recipe if Digest::SHA256.hexdigest(parent) == recipe.fetch(:source_sha256)

                feature = definition.fetch(:features).fetch(role.to_s)
                statement = parent_statement(parent: parent, feature: feature, variable: role == :context ? :declarations : :names)
                priors = observed_priors(role: role, parent: parent)
                checks, spec = retained_checks(recipe: recipe, priors: priors, role: role)
                observations = { schema_version: 1, role: role, source_sha256: Digest::SHA256.hexdigest(parent),
                                 priors: priors.map { |prior| prior.except(:recipe) } }
                material = { path: 'retained_observations.json', bytes: "#{json_generate(observations)}\n" }
                recipe.merge(original: statement.slice, controls: preserving_controls(role: role, recipe: recipe, statement: statement),
                             spec: spec, checks: checks,
                             additional_files: { retained_observations_file: material })
              end

              # Adapt only independently compiled controls, never a historical
              # package's bytes or an unknown recipe. Separation re-executes the
              # adapted control under the unchanged grant and frozen prior spec.
              def separation_priors_for_parent(role:, parent:, priors:)
                priors.map do |prior|
                  template = sibling_templates.find do |candidate|
                    known = candidate.const_get(:DEFINITION, false).fetch(:roles).fetch(role)
                    prior[:spec] == known[:spec] && prior[:original] == known[:original] &&
                      prior.dig(:controls, :known_good) == known.dig(:controls, :known_good)
                  end
                  next prior unless template

                  feature = template.const_get(:DEFINITION, false).fetch(:features).fetch(role.to_s)
                  variable = Prism.parse(prior.fetch(:original)).value.statements.body.first.name
                  statement = parent_statement(parent: parent, feature: feature, variable: variable)
                  next prior if statement.slice == prior.fetch(:original)

                  good = adapted_prior_control(role: role, template: template, prior: prior, statement: statement)
                  prior.merge(original: statement.slice, controls: prior.fetch(:controls).merge(known_good: good))
                end
              end

              private

              def sibling_templates
                require 'legion/extensions/mind_growth/contract/template_catalog'

                Legion::Extensions::MindGrowth::Contract::TemplateCatalog::BUILDERS.select do |template|
                  template.const_get(:DEFINITION, false)[:features] == const_get(:DEFINITION, false)[:features]
                end
              end

              def alias_episode?
                const_get(:DEFINITION, false).dig(:input_comparison, :mechanism) == 'sibling_alias_declaration_v1'
              end

              def adapted_prior_control(role:, template:, prior:, statement:)
                good = prior.fetch(:controls).fetch(:known_good)
                value = statement.value.slice
                if template == PRIORS.first
                  return good if role == :feedback

                  return "declarations = [(#{value}), source.to_s.lines.select { |line| " \
                         'case line when /^ *(?:m|c)?attr_(?:reader|writer|accessor)\b/ then true end }].flat_map { |lines| lines }'
                end
                if template == Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingVisibility
                  return visibility_control(role: role, value: value, recipe: prior)
                end
                return alias_control(value: value, recipe: prior) if template.const_get(:DEFINITION, false).dig(:input_comparison, :mechanism) ==
                                                                   'sibling_alias_declaration_v1'

                return literal_control(value: value) if role == :context

                restricted_names(value: value, allowed: good.delete_prefix('names = '))
              end

              def literal_control(value:)
                prefix = 'source.to_s.lines.take(source.to_s.lines.find_index(line))'
                "declarations = (#{value}).reject { |line| #{prefix}.select { |row| case row when " \
                  '/<<[-~]?[A-Z]\w*/ then true end }.size > ' \
                  "#{prefix}.select { |row| case row when " \
                  '/^[ \t]*[A-Z]\w*[ \t]*\r?$/ then true end }.size }'
              end

              def observed_priors(role:, parent:)
                validator = Legion::Extensions::MindGrowth::Contract::Validation.new
                root = File.realpath(Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path)
                siblings = sibling_templates.reject do |template|
                  template.const_get(:DEFINITION, false)[:failure_episode] == const_get(:DEFINITION, false)[:failure_episode]
                end
                siblings.filter_map do |template|
                  definition = template.const_get(:DEFINITION, false)
                  recipe = definition.fetch(:roles).fetch(role)
                  record = if role == :context
                             validator.baseline(a_spec: recipe.fetch(:spec), parent_bytes: parent, gem_root: root)
                           else
                             validator.baseline_b(b_spec: recipe.fetch(:spec), parent_bytes: parent, gem_root: root)
                           end
                  raise ArgumentError, 'invalid native retained-prior observation' unless valid_prior_observation?(recipe: recipe, record: record)
                  # The scheduler may have chosen a later episode first. Add its
                  # guards to an earlier recipe only when it restored a failure.
                  if !alias_episode? && definition.dig(:input_comparison, :mechanism) == 'sibling_alias_declaration_v1'
                    restored = recipe.fetch(:checks).each_with_index.any? do |check, index|
                      check[:parent_status] == :failed && record[:checks].fetch("./spec/generated_spec.rb[1:#{index + 1}]") == :passed
                    end
                    next unless restored
                  end

                  { template_id: definition.fetch(:id), spec_sha256: Digest::SHA256.hexdigest(recipe.fetch(:spec)), recipe: recipe,
                    checks: record.fetch(:checks), exit_code: record.fetch(:exit_code),
                    evidence: record.fetch(:evidence).map { |row| row.slice(:rspec_id, :status, :exception_class) } }
                end
              end

              def valid_prior_observation?(recipe:, record:)
                checks = recipe.fetch(:checks)
                ids = checks.each_index.map { |index| "./spec/generated_spec.rb[1:#{index + 1}]" }
                actual = record.fetch(:checks)
                counts = record.slice(:example_count, :pending_count, :errors_outside_examples)
                return false unless counts == { example_count: ids.size, pending_count: 0, errors_outside_examples: 0 } &&
                                    actual.keys.sort == ids.sort && record[:exit_code] == (actual.value?(:failed) ? 1 : 0)
                return false unless checks.each_with_index.all? do |check, index|
                  status = actual.fetch(ids[index])
                  status == :passed || (check.fetch(:parent_status) == :failed && status == :failed)
                end

                expected = actual.map do |native, status|
                  { rspec_id: native, status: status, exception_class: status == :failed ? BEHAVIORAL_EXCEPTION : nil }
                end
                record.fetch(:evidence).map { |row| row.slice(:rspec_id, :status, :exception_class) }.sort_by { |row| row[:rspec_id] } ==
                  expected.sort_by { |row| row[:rspec_id] }
              end

              def retained_checks(recipe:, priors:, role:)
                checks = recipe.fetch(:checks).dup
                specs = [recipe.fetch(:spec)]
                priors.each_with_index do |prior, prior_index|
                  retained = prior.fetch(:recipe).fetch(:checks).each_with_index.filter_map do |check, index|
                    check if prior.fetch(:checks).fetch("./spec/generated_spec.rb[1:#{index + 1}]") == :passed
                  end
                  retained.each_with_index do |check, index|
                    checks << check.merge(id: "retained-#{prior_index}-#{check.fetch(:id)}", parent_status: :retained,
                                          native_rspec_id: "./spec/generated_spec.rb[#{prior_index + 2}:#{index + 1}]")
                  end
                  specs << prior_guard_spec(prior: prior, role: role)
                end
                [checks, specs.map { |bytes| "Object.new.instance_eval do\n#{bytes}\nend\n" }.join("\n")]
              end

              def prior_guard_spec(prior:, role:)
                method, argument = role == :context ? %w[baseline a_spec] : %w[baseline_b b_spec]
                variable = role == :context ? 'GROWTH_CANDIDATE_A' : 'GROWTH_CANDIDATE_B'
                ids = prior.fetch(:checks).keys
                passing = prior.fetch(:checks).select { |_, status| status == :passed }.keys
                <<~RUBY
                  require 'legion/extensions/mind_growth/contract/validation'
                  source = File.binread(ENV.fetch(#{variable.dump}) { ENV.fetch('GROWTH_CANDIDATE_A') })
                  observation = Legion::Extensions::MindGrowth::Contract::Validation.new.#{method}(
                    #{argument}: #{prior.fetch(:recipe).fetch(:spec).dump}, parent_bytes: source,
                    gem_root: File.realpath(Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path)
                  )
                  RSpec.describe #{prior.fetch(:template_id).dump} do
                    #{passing.inspect}.each do |native|
                      it(native) do
                        expect(observation).to include(example_count: #{ids.size}, errors_outside_examples: 0, pending_count: 0)
                        expect(observation.fetch(:checks).keys).to match_array(#{ids.inspect})
                        expect(observation.fetch(:checks).values - [:passed, :failed]).to be_empty
                        expect(observation[:exit_code]).to eq(observation.fetch(:checks).value?(:failed) ? 1 : 0)
                        rows = observation.fetch(:checks).map do |id, status|
                          { rspec_id: id, status: status, exception_class: status == :failed ? #{BEHAVIORAL_EXCEPTION.dump} : nil }
                        end
                        expect(observation.fetch(:evidence).map { |row| row.slice(:rspec_id, :status, :exception_class) }).to match_array(rows)
                        expect(observation.fetch(:checks).fetch(native)).to eq(:passed)
                      end
                    end
                  end
                RUBY
              end

              def preserving_controls(role:, recipe:, statement:)
                return recipe.fetch(:controls) if statement.slice == recipe.fetch(:original)

                value = statement.value.slice
                good = if alias_episode?
                         alias_control(value: value, recipe: recipe)
                       else
                         visibility_control(role: role, value: value, recipe: recipe)
                       end
                recipe.fetch(:controls).merge(known_good: good)
              end

              def visibility_control(role:, value:, recipe:)
                if role == :feedback
                  return restricted_names(value: value, allowed: recipe.fetch(:controls).fetch(:known_good).delete_prefix('names = '))
                end

                "declarations = (#{value}).reject { |line| case line when /^ *def self\\./ then false else " \
                  'case source.to_s.lines.take(source.to_s.lines.find_index(line))' \
                  '.select { |row| case row when /^ *(?:private|protected|public)[ \t]*\r?$/ then true end }.last ' \
                  'when /^ *(?:private|protected)[ \t]*\r?$/ then true end end }'
              end

              # Visibility and heredoc exclusions concern explicit definitions,
              # not other public names earned by the selected implementation.
              def restricted_names(value:, allowed:)
                "names = [#{allowed}].flat_map { |permitted| (#{value}).select { |name| permitted.include?(name) || " \
                  '!text.scan(/^ *def (?:self\.)?([a-z_]\w*[?!]?)/).flat_map { |row| row }.include?(name) } }'
              end

              def alias_control(value:, recipe:)
                seed = recipe.fetch(:original).split(' = ', 2).last
                control = recipe.fetch(:controls).fetch(:known_good)
                raise ArgumentError, 'alias control requires one parent projection' unless control.scan(seed).one?

                control.sub(seed) { "(#{value})" }
              end

              def parent_statement(parent:, feature:, variable:)
                parsed = Prism.parse(parent)
                raise ArgumentError, 'retained template parent is not valid Ruby' unless parsed.success?

                methods = []
                parsed.value.breadth_first_search do |node|
                  methods << node if node.is_a?(Prism::DefNode) && node.name.to_s == feature.fetch(:method)
                  false
                end
                raise ArgumentError, 'retained template method is ambiguous' unless methods.one?

                statements = []
                methods.first.body&.breadth_first_search do |node|
                  statements << node if node.is_a?(Prism::LocalVariableWriteNode) && node.name == variable
                  false
                end
                raise ArgumentError, 'retained template statement is ambiguous' unless statements.one?

                statements.first
              end

              def assemble(definition:, parents:, **)
                roles = parents.to_h { |role, parent| [role, recipe_for_parent(role: role, parent: parent)] }
                scorer = definition.fetch(:manifest).fetch(:scorer).merge(
                  %i[a b].zip(%i[context feedback]).to_h do |label, role|
                    checks = roles.fetch(role).fetch(:checks)
                    failures, guards = checks.partition { |check| check.fetch(:parent_status) == :failed }
                    [label, { required_example_count: checks.size, weakness_check_ids: failures.map { |check| check.fetch(:id) },
                              guard_check_ids: guards.map { |check| check.fetch(:id) } }]
                  end
                )
                current = definition.merge(roles: roles, manifest: definition.fetch(:manifest).merge(scorer: scorer))
                super(definition: current, parents: parents, **)
              end

              # A new repair on a selected source must use the sibling validator
              # it inherited, not just name the generation that contains it.
              def role_scope(role:, definition:, recipe:, **)
                scope = super
                return scope unless role == :context && recipe.dig(:additional_files, :retained_observations_file)

                scope[:sibling_evidence] = copy(value: definition.fetch(:causal).fetch(:fixture).slice(:code, :siblings))
                scope
              end

              def role_checks(recipe:, spec_sha256:)
                recipe.fetch(:checks).each_with_index.map do |check, index|
                  native = check.fetch(:native_rspec_id, "./spec/generated_spec.rb[1:#{index + 1}]")
                  { check_id: check.fetch(:id), native_rspec_id: native,
                    opaque_example_id: sha(bytes: json_generate([spec_sha256, native])) }
                end
              end
            end
          end
        end
      end
    end
  end
end
