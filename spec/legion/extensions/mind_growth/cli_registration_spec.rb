# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth, 'dormant command ownership' do
  it 'reuses the existing host class when registering the exact command descriptor' do
    existing = Class.new
    host = Module.new
    host.const_set(:MindGrowth, existing)
    host.define_singleton_method(:register_library_commands) { |**| nil }
    stub_const('Legion::CLI', host)
    expect(host).to receive(:register_library_commands).with(
      gem_name: 'lex-mind-growth',
      commands: [{ path: %w[ai mind_growth], command_class: existing, description: 'Autonomous cognitive architecture expansion' }]
    ).and_return(success: true, dormant: [%w[ai mind_growth]])

    expect(described_class.register_cli_commands).to include(dormant: [%w[ai mind_growth]])
    expect(host.const_get(:MindGrowth, false)).to equal(existing)
  end
end
