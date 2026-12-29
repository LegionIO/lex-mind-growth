# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'open3'
require 'tmpdir'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/contract/author'
require 'legion/extensions/mind_growth/contract/preparation_validation'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_visibility'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling'
require 'legion/extensions/mind_growth/helpers/retained_repair_use'

RSpec.describe 'retained A public reproduction binding' do
  let(:visibility) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingVisibility }
  let(:accessor) { Legion::Extensions::MindGrowth::Contract::Templates::CodegenSibling }
  let(:definition) { visibility::DEFINITION }
  let(:codegen_root) { File.realpath(Gem.loaded_specs.fetch('lex-codegen').full_gem_path) }
  let(:editor) { Legion::Extensions::Codegen::Client.new }
  let(:route) { { provider: 'vllm', instance: 'independent-control', model: 'fixed-model' } }
  let(:limits) { { output_tokens: 2048, max_revisions: 1, max_recovery_attempts: 0 } }
  let(:fixture) { definition.fetch(:causal).fetch(:fixture) }

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  # The selection authority is the fixture boundary; materialization and the
  # entire validation entrypoint consume the actual edited parent sources.
  def prior_restored_parent(role:)
    prior_def = accessor::DEFINITION
    feature = prior_def.fetch(:features).fetch(role.to_s)
    recipe = prior_def.fetch(:roles).fetch(role)
    source = File.binread(File.join(codegen_root, feature.fetch(:path)))
    edit = { path: feature.fetch(:path), before: recipe.fetch(:original), after: recipe.fetch(:controls).fetch(:known_good) }
    result = editor.apply_proposal(sources: { feature.fetch(:path) => source }, edits: [edit])
    raise "restore failed: #{result}" unless result[:success]

    result.fetch(:sources).fetch(feature.fetch(:path))
  end

  def materialize_retained(root:)
    context_bytes = prior_restored_parent(role: :context)
    feedback_bytes = prior_restored_parent(role: :feedback)
    revision, _, status = Open3.capture3('git', '-C', codegen_root, 'rev-parse', '--verify', 'HEAD')
    raise 'revision unavailable' unless status.success?

    descriptor = { root: root, store_root: root }
    features = definition.fetch(:features)
    sources = { features.fetch('context').fetch(:path) => context_bytes, features.fetch('feedback').fetch(:path) => feedback_bytes }
    snapshot = { sources: sources }
    snapshot[:sources].each do |path, source|
      FileUtils.mkdir_p(File.dirname(File.join(root, path)))
      File.binwrite(File.join(root, path), source)
    end
    allow(Legion::Extensions::MindGrowth::Helpers::RetainedRepairUse).to receive(:authenticate_parent)
      .with(descriptor: descriptor, feature_set: definition.fetch(:feature_set)).and_return({ snapshot: snapshot })

    weakness = { runner_class: features.fetch('context').fetch(:owner), function: features.fetch('context').fetch(:method),
                 repository: definition.fetch(:repository), revision: revision.strip, source_sha256: sha(context_bytes) }
    material = visibility.materialize(weakness: weakness, source_root: codegen_root, route: route, limits: limits,
                                      trial_id: 'retained-evidence-test', retained_parent: descriptor)
    raise "materialize failed: #{material[:reason]}" unless material[:manifest]

    material
  end

  def validate_package(material:, root:, dir:)
    material.fetch(:files).each do |relative, bytes|
      path = File.join(dir, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.binwrite(path, bytes)
    end
    File.binwrite(File.join(dir, 'manifest.json'), "#{Legion::JSON.dump(material.fetch(:manifest))}\n")
    sealed = Legion::Extensions::MindGrowth::Contract::Author.seal_manifest(root: dir)
    contract = { package_path: dir, manifest_path: File.join(dir, 'manifest.json'), manifest: sealed,
                 feature_set: sealed[:feature_set], gem_root: root }
    Legion::Extensions::MindGrowth::Contract::PreparationValidation.new.validate(contract: contract)
  end

  it 'rejects ungranted, missing or substituted public facts even when the altered scope is sealed' do
    Dir.mktmpdir('retained-a-evidence-') do |directory|
      root = File.realpath(directory)
      material = materialize_retained(root: root)
      scope_path = material.dig(:manifest, :context, :scope_file, :path)
      scope = Legion::JSON.load(material.fetch(:files).fetch(scope_path))
      facts = scope.fetch(:sibling_evidence)
      expect(facts).to eq(fixture.slice(:code, :siblings))
      wrong_client = facts.merge(code: 'Pool.flush')
      wrong_source = facts.merge(siblings: [{ path: 'lib/pool.rb', source: 'module Pool; end' }])
      [nil, wrong_client, wrong_source].each do |replacement|
        altered = replacement ? scope.merge(sibling_evidence: replacement) : scope.except(:sibling_evidence)
        material[:files][scope_path] = "#{Legion::JSON.dump(altered)}\n"
        Dir.mktmpdir('substituted-', root) do |dir|
          result = validate_package(material: material, root: root, dir: dir)
          expect(result).to include(success: false, reason: :context_sibling_evidence_mismatch)
        end
      end

      material[:files][scope_path] = "#{Legion::JSON.dump(scope)}\n"
      material[:manifest].delete(:retained_parent)
      Dir.mktmpdir('ungranted-', root) do |dir|
        result = validate_package(material: material, root: root, dir: dir)
        expect(result).to include(success: false, reason: :context_sibling_evidence_unsupported)
      end
    end
  end
end
