# frozen_string_literal: true

require 'digest/sha2'
require 'prism'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling'

module Legion
  module Extensions
    module MindGrowth
      module Contract
        module Templates
          module CodegenSiblingLiterals
            # Keeps an authenticated parent's accessor behavior in both the
            # author control and the eventual model proposal's qualification.
            module RetainedMaterials
              def recipe_for_parent(role:, parent:)
                definition = const_get(:DEFINITION, false)
                recipe = definition.fetch(:roles).fetch(role)
                return recipe if Digest::SHA256.hexdigest(parent) == recipe.fetch(:source_sha256)

                feature = definition.fetch(:features).fetch(role.to_s)
                original = parent_statement(parent: parent, feature: feature, variable: role == :context ? :declarations : :names)
                controls = recipe.fetch(:controls)
                if original != recipe.fetch(:original)
                  unless role == :context && controls.fetch(:known_good).start_with?(recipe.fetch(:original))
                    raise ArgumentError, 'retained literal statement has no preserving author control'
                  end

                  controls = controls.merge(known_good: controls.fetch(:known_good).sub(recipe.fetch(:original), original))
                end
                prior = Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling::DEFINITION.fetch(:roles).fetch(role)
                checks = recipe.fetch(:checks) + prior.fetch(:checks).each_with_index.map do |check, index|
                  check.merge(id: "retained-#{check.fetch(:id)}", parent_status: :retained,
                              native_rspec_id: "./spec/generated_spec.rb[2:#{index + 1}]")
                end
                spec = [recipe.fetch(:spec), prior.fetch(:spec)].map { |bytes| "Object.new.instance_eval do\n#{bytes}\nend\n" }.join("\n")
                recipe.merge(original: original, controls: controls, spec: spec, checks: checks)
              end

              private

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

                statements.first.slice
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
