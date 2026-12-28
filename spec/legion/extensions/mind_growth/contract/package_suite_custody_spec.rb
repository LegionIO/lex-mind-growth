# frozen_string_literal: true

require 'digest/sha2'
require 'json'
require 'fileutils'
require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'
require 'legion/extensions/mind_growth/helpers/execution_record_custody'

RSpec.describe 'growth package suite custody' do
  let(:helper) { Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial }
  let(:custody) { Legion::Extensions::MindGrowth::Helpers::ExecutionRecordCustody.new }
  let(:contracts) { helper.registered_contracts }

  it 'registers the expected contract packages' do
    expect(contracts.map { |c| c[:trial_id] }).to contain_exactly(
      'growth-v2-709fbb0e391b39d4', 'growth-v3-e9e0f4fc71247d6d', 'growth-factory-2ea672633ead4548'
    )
  end

  it 'satisfies the execution-custody suite schema for every registered package role' do
    roles = %i[context feedback]
    failures = []
    contracts.each do |contract|
      roles.each do |role|
        control = contract[:manifest].fetch(role)
        path = contract.dig(:weakness, :path)
        request = { path:           path,
                    spec_sha256:    control.fetch(:spec_file)[:sha256],
                    prelude_sha256: control.fetch(:prelude_file)[:sha256],
                    suite_sha256:   control.fetch(:mapping_file)[:sha256],
                    suite_path:     File.join(contract[:package_path], control.fetch(:mapping_file)[:path]) }

        mapping = File.binread(File.join(contract[:package_path], control.fetch(:mapping_file)[:path]))
        suite = custody.send(:json_load, mapping)
        source_sha = control.key?(:parent_file) ? control.fetch(:parent_file)[:sha256] : suite[:source_sha256]
        binding = { source_digests: { path => source_sha } }

        unless custody.send(:mapping_input?, mapping: mapping, request: request)
          failures << "#{contract[:trial_id]} #{role}: mapping pin"
          next
        end
        unless custody.send(:suite_identity?, suite: suite, request: request, binding: binding)
          failures << "#{contract[:trial_id]} #{role}: suite identity (pins, verifier, case manifest)"
        end
        rows = suite[:required_checks]
        failures << "#{contract[:trial_id]} #{role}: opaque row ids" unless custody.send(:mapping_rows?, rows:        rows,
                                                                                                         spec_sha256: request[:spec_sha256])
      end
    end
    expect(failures).to be_empty, failures.join('; ')
  end

  it 'resolves Factory sources while preserving the frozen baseline and refusing source drift' do
    factory = contracts.find { |contract| contract[:trial_id] == 'growth-factory-2ea672633ead4548' }
    expect(factory).not_to be_nil, 'factory contract not registered'
    expect(File.directory?(factory[:gem_root])).to be(true)
    pins = factory[:manifest][:input_comparison][:source_files]
    pins.each do |pin|
      expect(File).to exist(File.join(factory[:gem_root], pin[:path]))
    end

    manifest = File.binread(factory[:manifest_path])
    features = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.features(feature_set: factory[:feature_set])
    Dir.mktmpdir('frozen-factory-parent-') do |directory|
      root = File.realpath(directory)
      features.each do |role, feature|
        parent = factory[:manifest].fetch(role.to_sym).fetch(:parent_file)
        path = File.join(root, feature[:path])
        FileUtils.mkdir_p(File.dirname(path))
        FileUtils.cp(File.join(factory[:package_path], parent[:path]), path)
      end
      snapshot = factory.merge(gem_root: root)
      expect(helper.send(:parent_matches?, contract: snapshot)).to be(true)
      expect do
        Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.for_contract(
          contract: snapshot, configured: { enabled: true, autonomous_build: true }, root: root
        )
      end.to raise_error(ArgumentError)
      expect(Dir.glob(File.join(root, 'repair-*.json'))).to be_empty
      path = File.join(root, factory[:weakness][:path])
      File.write(path, "#{File.binread(path)}\n# changed installed source\n")
      validator = instance_double(Legion::Extensions::MindGrowth::Contract::Validation)
      expect(validator).not_to receive(:baseline)
      expect(validator).not_to receive(:repair)

      result = helper.eligible_contract(contracts: [snapshot], root: root, validator: validator)
      expect(result).to include(success: false, reason: :no_eligible_contract)
      expect(result[:rejected]).to contain_exactly(include(trial_id: factory[:trial_id], reason: :stale_parent))
      expect(Dir.glob(File.join(root, 'growth-contract-validation-*.json'))).to be_empty
    end
    expect(File.binread(factory[:manifest_path])).to eq(manifest)
  end
end
