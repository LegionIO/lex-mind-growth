# frozen_string_literal: true

RSpec.shared_context 'a demonstrated sensory phase' do
  let(:allocator) { Legion::Extensions::MindGrowth::Helpers::PhaseAllocator }
  let(:probe_target) do
    { ext_module: :Attention, runner_module: :Attention, fn: :filter_signals, phase: :sensory_processing }.freeze
  end
  let(:registered) do
    { extension_name: 'lex-agentic-attention', ext: :Attention, runner: :Attention, fn: :filter_signals, phase: :sensory_processing }.freeze
  end
  let(:executions) { [] }
  let(:measurement) { { success: true } }
  let(:host_operation) do
    lambda do |phase:, run:|
      next unless phase == registered[:phase]
      next registered unless run

      executions << phase
      registered.merge(result: measurement)
    end
  end

  before { allocator.probe = host_operation }
  after { allocator.probe = nil }
end
