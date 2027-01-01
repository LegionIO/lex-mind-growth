# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial, 'package invalidation' do
  let(:helper) { described_class }
  around do |example|
    Dir.mktmpdir('pkg-invalidation-') do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  def contract_with_manifest(bytes)
    manifest_path = File.join(@dir, 'manifest.json')
    File.binwrite(manifest_path, bytes)
    { weakness_id: 'deadbeef' * 8, trial_id: 'growth-test', feature_set: 'test_set',
      manifest_path: manifest_path, weakness: { id: 'deadbeef' * 8, base_revision: 'd' * 40 } }
  end

  def receipt_bytes(package_sha256)
    receipt = { schema_version: helper::RECEIPT_SCHEMA_VERSION, trial_id: 'growth-test',
                feature_set: 'test_set', weakness: {}, package_sha256: package_sha256,
                validation: { baseline:           { status: :reproduced, exit_code: 1 },
                              known_good_control: { status: :repaired, candidate_sha256: 'c' * 64 },
                              wrong_control:      { status: :rejected } },
                parent: { base_revision: 'd' * 40, source_shas: {} },
                control_source_sha256: 'b' * 64, generated_at: Time.now.to_i }
    receipt[:receipt_id] = Digest::SHA256.hexdigest(helper.send(:json_dump, receipt.except(:receipt_id)))
    helper.send(:json_dump, receipt)
  end

  it 'invalidates a stale receipt and writes the fresh one when the package changed' do
    contract = contract_with_manifest("package v2\n")
    root = File.join(@dir, 'run')
    FileUtils.mkdir_p(root)
    receipt_path = helper.receipt_path(root: root, weakness_id: contract[:weakness_id])
    stale_bytes = receipt_bytes('a' * 64)
    File.binwrite(receipt_path, stale_bytes)
    json = receipt_bytes(Digest::SHA256.hexdigest("package v2\n"))
    allow(helper).to receive(:produce_validation_receipt).and_return(success: true,
                                                                     receipt: helper.send(:json_load, json))

    result = helper.ensure_validation_receipt(contract: contract, root: root, validator: nil)
    expect(result).to include(success: true, existing: false)
    expect(File.binread(receipt_path)).to eq(json)
    expect(Dir[File.join(root, 'growth-contract-validation-*.stale.*')].size).to eq(1)
    expect(Digest::SHA256.hexdigest(File.binread(Dir[File.join(root, 'growth-contract-validation-*.stale.*')].first)))
      .to eq(Digest::SHA256.hexdigest(stale_bytes))
  end

  it 'invalidates and rebinds a trial whose bound package was superseded' do
    run_root = File.join(@dir, 'run')
    FileUtils.mkdir_p(run_root)

    first = helper.bind_trial(contract: contract_with_manifest("package v1\n"), run_root: run_root)
    expect(first).to include(success: true, existing: false)

    second_contract = contract_with_manifest("package v2\n")
    second = helper.bind_trial(contract: second_contract, run_root: run_root)
    expect(second).to include(success: true, existing: false)
    expect(second[:binding][:package_sha256]).to eq(Digest::SHA256.hexdigest("package v2\n"))
    expect(Dir[File.join(@dir, 'validated-*.stale.*')].size).to eq(1)
  end

  it 'refuses to supersede a spent trial root that contains repair or verification artifacts' do
    run_root = File.join(@dir, 'run')
    FileUtils.mkdir_p(run_root)

    first_contract = contract_with_manifest("package v1\n")
    first = helper.bind_trial(contract: first_contract, run_root: run_root)
    expect(first).to include(success: true, existing: false)

    # Simulate a spent trial: add a repair attempt artifact
    File.write(File.join(first[:path], 'repair-attempt-deadbeef.json'), '{}')

    second_contract = contract_with_manifest("package v2\n")
    result = helper.bind_trial(contract: second_contract, run_root: run_root)
    expect(result).to include(success: false, reason: :trial_binding_mismatch)
    expect(Dir[File.join(@dir, 'validated-*.stale.*')]).to be_empty
  end

  it 'refuses to supersede a spent trial root that contains a verification record' do
    run_root = File.join(@dir, 'run')
    FileUtils.mkdir_p(run_root)

    first_contract = contract_with_manifest("package v1\n")
    first = helper.bind_trial(contract: first_contract, run_root: run_root)
    expect(first).to include(success: true, existing: false)

    # Simulate a spent trial: add a verification record
    File.write(File.join(first[:path], "verification-record-#{'a' * 64}.json"), '{}')

    second_contract = contract_with_manifest("package v2\n")
    result = helper.bind_trial(contract: second_contract, run_root: run_root)
    expect(result).to include(success: false, reason: :trial_binding_mismatch)
    expect(Dir[File.join(@dir, 'validated-*.stale.*')]).to be_empty
  end

  it 'still fails without invalidating when the binding is corrupted rather than superseded' do
    run_root = File.join(@dir, 'run')
    FileUtils.mkdir_p(run_root)
    contract = contract_with_manifest("package\n")
    first = helper.bind_trial(contract: contract, run_root: run_root)
    expect(first).to include(success: true)

    binding_path = File.join(first[:path], 'trial-binding.json')
    binding = helper.send(:json_load, File.binread(binding_path))
    binding[:weakness_id] = 'corrupt'
    binding[:binding_id] = Digest::SHA256.hexdigest(helper.send(:json_dump, binding.except(:binding_id)))
    File.binwrite(binding_path, helper.send(:json_dump, binding))

    result = helper.bind_trial(contract: contract, run_root: run_root)
    expect(result).to include(success: false, reason: :trial_binding_mismatch)
    expect(Dir[File.join(@dir, 'validated-*.stale.*')]).to be_empty
  end
end
