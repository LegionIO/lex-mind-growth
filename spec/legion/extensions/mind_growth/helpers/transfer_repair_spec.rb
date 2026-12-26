# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'
require 'spec_helper'
require 'legion/extensions/mind_growth/helpers/transfer_repair'
RSpec.describe Legion::Extensions::MindGrowth::Helpers::TransferRepair do
  subject(:repair) { described_class.new(root: root) }

  let(:root) { Dir.mktmpdir('mind-growth-transfer-repair') }
  let(:parent) { { kind: 'evaluation', id: 'a' * 64, record_sha256: 'b' * 64 } }
  let(:baseline) { { kind: 'comparison_baseline', id: 'c' * 64, case_id: 'c07', parent: parent } }
  let(:control) { { case_id: 'c07', method: 'call' } }
  let(:implementation) { { kind: 'unchanged', arm_id: 'arm-one', parent: parent } }

  after { FileUtils.remove_entry(root) if File.directory?(root) }

  it 'rejects an implementation from another arm before opening the model route' do
    allow(repair).to receive(:valid_slot?).and_return(true)
    result = repair.advance(plan_id: 'plan', arm_id: 'arm-one', case_id: 'c07', parent: parent,
                            baseline: baseline, implementation: implementation.merge(arm_id: 'arm-two'),
                            control: control, store: File.join(root, 'comparison-arms', 'arm-one'))

    expect(result).to include(success: false, status: :held, reason: :invalid_transfer_pins)
  end

  it 'does not issue a second attempt after a terminal arm record exists' do
    allow(repair).to receive(:arm_path).with('arm-one').and_return(File.join(root, 'arm'))
    archive = instance_double(Legion::Extensions::Eval::Helpers::ComparisonStore)
    allow(Legion::Extensions::Eval::Helpers::ComparisonStore).to receive(:new).and_return(archive)
    allow(archive).to receive(:synchronize).and_yield
    allow(archive).to receive(:exists?).and_return(true)
    allow(repair).to receive_messages(
      valid_slot?:  true,
      authenticate: {
        baseline:              { source: 'source', raw_source_sha256: '0' * 64 },
        implementation_sha256: '0' * 64
      },
      restore:      { success: false, status: :held, reason: :transfer_repair_already_attempted }
    )
    expect(repair).not_to receive(:generate)

    result = repair.advance(plan_id: 'plan', arm_id: 'arm-one', case_id: 'c07', parent: parent,
                            baseline: baseline, implementation: implementation, control: control, store: File.join(root, 'arm'))

    expect(result).to include(success: false, reason: :transfer_repair_already_attempted)
  end
end
