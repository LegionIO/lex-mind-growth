# frozen_string_literal: true

require 'digest/sha2'
require 'etc'
require 'fileutils'
require 'tmpdir'
require 'open3'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/contract/author'
require 'legion/extensions/mind_growth/contract/preparation_validation'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'
require 'legion/extensions/mind_growth/contract/templates/codegen_sibling_visibility'

RSpec.describe Legion::Extensions::MindGrowth::Contract::Templates::CodegenSiblingVisibility do
  let(:definition) { described_class::DEFINITION }
  let(:codegen_root) { File.realpath(Gem.loaded_specs.fetch('lex-codegen').full_gem_path) }
  let(:growth_root) { File.realpath(Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path) }
  let(:route) { { provider: 'vllm', instance: 'independent-control', model: 'fixed-model' } }
  let(:limits) { { output_tokens: 2048, max_revisions: 1, max_recovery_attempts: 0 } }

  it 'requires the native baseline, editor controls and reversible request difference before accepting a sealed package' do
    revision, error, status = Open3.capture3('git', '-C', codegen_root, 'rev-parse', '--verify', 'HEAD')
    expect(status.success?).to be(true), error
    feature = definition.fetch(:features).fetch('context')
    weakness = { runner_class: feature[:owner], function: feature[:method], repository: definition[:repository],
                 revision: revision.strip, source_sha256: Digest::SHA256.file(File.join(codegen_root, feature[:path])).hexdigest }
    material = described_class.materialize(weakness: weakness, source_root: codegen_root,
                                           route: route, limits: limits, trial_id: 'growth-sibling-visibility-preparation-test')

    Dir.mktmpdir('sibling-visibility-template-', Etc.systmpdir) do |directory|
      root = File.realpath(directory)
      material.fetch(:files).each do |relative, bytes|
        path = File.join(root, relative)
        FileUtils.mkdir_p(File.dirname(path))
        File.binwrite(path, bytes)
      end
      manifest_path = File.join(root, 'manifest.json')
      File.binwrite(manifest_path, "#{Legion::JSON.dump(material.fetch(:manifest))}\n")
      Legion::Extensions::MindGrowth::Contract::Author.seal_manifest(root: root)
      contract = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial.registered_contract(
        manifest_path: manifest_path, gem_root: growth_root
      )
      validator = Legion::Extensions::MindGrowth::Contract::PreparationValidation.new
      result = validator.validate(contract: contract)
      expect(result[:success]).to be(true), -> { result.inspect }
      expect(result.dig(:validation, :causal)).to include(status: :established)

      sealed = contract.fetch(:manifest).fetch(:confirmation_cases).first.fetch(:sealed_data_file)
      File.binwrite(File.join(root, sealed.fetch(:path)), "{}\n")
      refused = validator.validate(contract: contract)
      expect(refused).to include(success: false, reason: :pin_verification_failed)
    end
  end
end
