# frozen_string_literal: true

require 'digest/sha2'
require 'json'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'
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

  it 'resolves every factory contract source to a real pinned companion checkout' do
    factory = contracts.find { |c| c[:trial_id] == 'growth-factory-2ea672633ead4548' }
    expect(factory).not_to be_nil, 'factory contract not registered'
    expect(File.directory?(factory[:gem_root])).to be(true)
    factory[:manifest][:input_comparison][:source_files].each do |pin|
      path = File.join(factory[:gem_root], pin[:path])
      expect(File.file?(path)).to be(true), "missing #{pin[:path]} under #{factory[:gem_root]}"
      expect(Digest::SHA256.file(path).hexdigest).to eq(pin[:sha256]), "#{pin[:path]} digest drift"
    end
  end
end
