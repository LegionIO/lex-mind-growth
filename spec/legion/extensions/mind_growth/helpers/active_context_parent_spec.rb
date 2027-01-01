# frozen_string_literal: true

require 'tmpdir'
require 'legion/extensions/mind_growth/helpers/growth_reactor'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::GrowthReactor, 'active context after comparison' do
  around do |example|
    Dir.mktmpdir('active-parent-') do |dir|
      @root = File.realpath(dir)
      example.run
    end
  end

  def terminal(status:, **properties)
    record = { success: true, status: status, promotable: false, selection_id: 'a' * 64 }.merge(properties)
    File.write(File.join(@root, 'successor-terminal.json'), Legion::JSON.dump(record))
  end

  %w[tie loss].each do |status|
    it "keeps a #{status} with no authenticated source off the installed baseline" do
      terminal(status: status)
      result = described_class.new(root: @root).recorded_disposition
      expect(result).to include(status: :held, reason: :restored_parent_unavailable)
      expect(result).not_to have_key(:retained_parent)
    end
  end

  it 'rejects a terminal from a different selection even in the same workspace' do
    terminal(status: 'tie')
    result = described_class.new(root: @root).recorded_disposition(selection: { selection_id: 'b' * 64 })
    expect(result).to include(status: :held, reason: :active_selection_mismatch)
    expect(result).not_to have_key(:retained_parent)
  end

  it 'does not release a winner while cold recovery is pending' do
    terminal(status: 'win', promotable: true)
    expect(described_class.new(root: @root).recorded_disposition).to be_nil
  end
end
