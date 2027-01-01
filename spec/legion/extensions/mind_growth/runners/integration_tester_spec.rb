# frozen_string_literal: true

require 'support/phase_probe'

RSpec.describe Legion::Extensions::MindGrowth::Runners::IntegrationTester do
  subject(:tester) { described_class }

  include_context 'a demonstrated sensory phase'

  describe '.test_extension_in_tick' do
    it 'requires a current host registration even if a legacy GAIA has a resolver' do
      allocator.probe = nil
      stub_const('Legion::Gaia', Module.new)
      stub_const('Legion::Gaia::PhaseWiring', Module.new)
      expect(Legion::Gaia::PhaseWiring).not_to receive(:resolve_runner_class)
      expect(tester.test_extension_in_tick(**probe_target)).to include(success: false, reason: :gaia_not_available)
      expect(executions).to be_empty
    end

    it 'measures the selected function once and reports the verified phase and budget' do
      result = tester.test_extension_in_tick(**probe_target, extra: true)
      expect(result).to include(success: true, phase: :sensory_processing, valid_response: true, method_callable: true)
      expect(result[:performance]).to include(within_budget: true)
      expect(result[:performance][:duration_ms]).to be >= 0
      expect(executions).to eq([:sensory_processing])
    end

    it 'recognizes exact serialized extension, runner and function names' do
      result = tester.test_extension_in_tick(ext_module: 'Attention', runner_module: 'Attention',
                                             fn: 'filter_signals', phase: :sensory_processing)
      expect(result[:success]).to be(true)
      expect(executions.size).to eq(1)
    end

    it 'rejects a missing registration without invoking the fixture' do
      allocator.probe = ->(**) {}
      expect(tester.test_extension_in_tick(**probe_target)).to include(success: false, reason: :phase_not_registered)
      expect(executions).to be_empty
    end

    it 'requires the exact published target and refuses methods inherited from Object' do
      expect(tester.test_extension_in_tick(**probe_target, fn: :to_s)).to include(success: false, reason: :method_not_defined, method: :to_s)
      [{ fn: :object_id }, { fn: :wrong }, { runner_module: :Other }, { ext_module: :Elsewhere },
       { phase: :memory_audit }, { phase: :invented }].each do |change|
        expect(tester.test_extension_in_tick(**probe_target, **change)[:success]).to be(false)
      end
      expect(executions).to be_empty
    end

    it 'refuses caller-supplied inputs to the isolated probe' do
      expect(tester.test_extension_in_tick(**probe_target, test_args: { value: 42 })).to include(
        success: false, reason: :unsupported_test_args
      )
      expect(executions).to be_empty
    end

    it 'rejects a result returned by a status request and never invokes a replacement host for an obsolete target' do
      target = allocator.registration(phase: :sensory_processing)
      allocator.probe = ->(**) { registered.merge(result: { success: true }) }
      expect(tester.test_extension_in_tick(**probe_target)).to include(success: false, reason: :invalid_response)
      allocator.probe = ->(**) { raise 'wrong host' }
      expect(allocator.measure(target: target)).to include(success: false, reason: :stale_registration)
    end

    it 'rejects a failed result from a registered runner' do
      measurement[:success] = false
      expect(tester.test_extension_in_tick(**probe_target)).to include(success: false, valid_response: true, reason: :runner_failed)
      expect(executions.size).to eq(1)
    end

    it 'rejects absent, malformed or contradictory replies' do
      [nil, false, 'ok', {}, { success: 1 }, { success: true, skipped: true }].each do |response|
        allocator.probe = ->(run:, **) { run ? registered.merge(result: response) : registered }
        expect(tester.test_extension_in_tick(**probe_target)).to include(success: false, valid_response: false, reason: :invalid_response)
      end
    end

    it 'does not accept a reply for a different target or generation' do
      allocator.probe = ->(run:, **) { run ? registered.merge(fn: :other, result: measurement) : registered }
      expect(tester.test_extension_in_tick(**probe_target)).to include(success: false, reason: :stale_registration)
      revision = allocator.registration(phase: :sensory_processing)[:revision]
      allocator.probe = host_operation
      expect(tester.test_extension_in_tick(**probe_target, revision: revision)).to include(success: false, reason: :stale_registration)
      expect(executions).to be_empty
    end

    it 'reports the original operational error once' do
      error = IOError.new('fixture unavailable')
      allocator.probe = lambda do |run:, **|
        raise error if run

        registered
      end
      expect(tester).to receive(:handle_exception).once.with(equal(error), level: :warn, operation: :test_extension_in_tick, phase: :sensory_processing)
      expect(tester.test_extension_in_tick(**probe_target)).to include(success: false, reason: :invocation_error)
    end

    it 'propagates programming errors' do
      allocator.probe = ->(**) { raise NoMethodError, 'mistyped method' }
      expect { tester.test_extension_in_tick(**probe_target) }.to raise_error(NoMethodError, /mistyped/)
    end
  end

  describe '.benchmark_tick' do
    it 'never dispatches a heartbeat, even when a previous host exposes it' do
      stub_const('Legion::Gaia', Module.new)
      expect(Legion::Gaia).not_to receive(:heartbeat)
      allocator.probe = nil
      expect(tester.benchmark_tick).to include(success: false, reason: :gaia_not_available)
      allocator.probe = host_operation
      result = tester.benchmark_tick(extra: true)
      expect(result).to include(
        success: true, scope: :isolated_phase, phase: :sensory_processing, extension: registered[:extension_name],
        iterations: 5, within_budget: true, with_extension: nil
      )
      expect(result[:min_ms]).to be >= 0
      expect(result[:avg_ms]).to be_between(result[:min_ms], result[:max_ms])
      expect(executions).to eq(Array.new(5, :sensory_processing))
    end

    it 'honors the configured iteration count and any explicit override' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { benchmark_iterations: 2 } }) do
        expect(tester.benchmark_tick[:iterations]).to eq(2)
        result = tester.benchmark_tick(iterations: 3, with_extension: 'lex-agentic-attention')
        expect(result).to include(success: true, iterations: 3, with_extension: 'lex-agentic-attention')
      end
      expect(executions.size).to eq(5)
    end

    it 'requires a positive whole count and a positive configured budget' do
      [0, -1, 1.5, '2'].each do |count|
        expect(tester.benchmark_tick(iterations: count)).to include(success: false, reason: :invalid_iterations)
      end
      expect(tester.settings[:tick_budget_ms]).to eq(5000)
      Legion::Settings.with_overlay(extensions: { mind_growth: { tick_budget_ms: 0 } }) do
        expect { tester.benchmark_tick }.to raise_error(ArgumentError, /tick_budget_ms/)
        expect { tester.test_extension_in_tick(**probe_target) }.to raise_error(ArgumentError, /tick_budget_ms/)
      end
      expect(executions).to be_empty
    end

    it 'declines other extensions and unsupported phases before any execution' do
      expect(tester.benchmark_tick(with_extension: 'lex-other')).to include(success: false, reason: :phase_not_registered)
      expect(tester.benchmark_tick(phase: :memory_retrieval)).to include(success: false, reason: :phase_not_registered)
      expect(tester.benchmark_tick(phase: :unknown)).to include(success: false, reason: :invalid_phase)
      expect(executions).to be_empty
    end

    it 'stops at the first failed or invalid sample' do
      measurement[:success] = false
      expect(tester.benchmark_tick).to include(success: false, reason: :runner_failed)
      measurement.clear
      expect(tester.benchmark_tick).to include(success: false, reason: :invalid_response)
      expect(executions.size).to eq(2)
    end

    it 'rejects a stale result and stops when the host is replaced during the benchmark' do
      allocator.probe = lambda do |phase:, run:|
        measured = host_operation.call(phase: phase, run: run)
        allocator.probe = host_operation if run
        measured
      end
      expect(tester.benchmark_tick).to include(success: false, reason: :stale_registration)
      expect(executions.size).to eq(1)
    end

    it 'reports operational errors with their original exception' do
      error = IOError.new('fixture unavailable')
      allocator.probe = ->(**) { raise error }
      expect(tester).to receive(:handle_exception).once.with(equal(error), level: :warn, operation: :benchmark_tick)
      expect(tester.benchmark_tick).to include(success: false, reason: :benchmark_failed)
    end
  end

  describe '.test_cross_extension' do
    it 'reports identical namespaces, bad categories and duplicate interface names as static conflicts' do
      left = { name: 'lex-one', module_name: 'Example', category: :cognition, runner_methods: [{ name: 'measure' }] }
      right = { name: 'lex-two', module_name: 'Example', category: :unknown, runner_methods: [{ name: 'check' }, { name: 'check' }] }
      result = tester.test_cross_extension(extension_a: left, extension_b: right)
      expect(result).to include(success: true, scope: :static, runner_invoked: false, compatible: false)
      expect(result[:conflicts]).to contain_exactly(:naming, :category, :interface)
    end

    it 'distinguishes omitted metadata from tests of compatibility' do
      result = tester.test_cross_extension(extension_a: 'lex-alpha', extension_b: 'lex-beta')
      expect(result).to include(compatible: true, scope: :static, runner_invoked: false)
      expect(result[:unverified]).to contain_exactly(:category, :interface)
    end

    it 'distinguishes the static result from a live execution' do
      messages = []
      allow(tester.log).to receive(:debug) { |&message| messages << message.call }
      tester.test_cross_extension(extension_a: { name: 'lex-x' }, extension_b: 'lex-y')
      expect(messages).to include(a_string_including('operation=test_cross_extension', 'extension_a=lex-x extension_b=lex-y',
                                                     'scope=static runner_invoked=false'))
    end

    it 'returns success: true with compatible result' do
      result = tester.test_cross_extension(
        extension_a: { name: 'lex-alpha' },
        extension_b: { name: 'lex-beta' }
      )
      expect(result[:success]).to be true
    end

    it 'includes extension_a and extension_b names' do
      result = tester.test_cross_extension(
        extension_a: { name: 'lex-x' },
        extension_b: { name: 'lex-y' }
      )
      expect(result[:extension_a]).to eq('lex-x')
      expect(result[:extension_b]).to eq('lex-y')
    end

    it 'marks compatible as true' do
      result = tester.test_cross_extension(
        extension_a: { name: 'lex-x' },
        extension_b: { name: 'lex-y' }
      )
      expect(result[:compatible]).to be true
    end

    it 'returns empty conflicts' do
      result = tester.test_cross_extension(
        extension_a: { name: 'lex-x' },
        extension_b: { name: 'lex-y' }
      )
      expect(result[:conflicts]).to be_empty
    end

    it 'includes checks hash' do
      result = tester.test_cross_extension(
        extension_a: { name: 'lex-x' },
        extension_b: { name: 'lex-y' }
      )
      expect(result[:checks]).to include(naming: true, category: true, interface: true)
    end

    it 'accepts string extension names' do
      result = tester.test_cross_extension(
        extension_a: 'lex-string-a',
        extension_b: 'lex-string-b'
      )
      expect(result[:extension_a]).to eq('lex-string-a')
      expect(result[:extension_b]).to eq('lex-string-b')
    end

    it 'accepts extension hashes with id' do
      result = tester.test_cross_extension(
        extension_a: { id: 'uuid-a' },
        extension_b: { id: 'uuid-b' }
      )
      expect(result[:extension_a]).to eq('uuid-a')
      expect(result[:extension_b]).to eq('uuid-b')
    end

    it 'ignores unknown keyword arguments' do
      expect do
        tester.test_cross_extension(
          extension_a: { name: 'lex-x' },
          extension_b: { name: 'lex-y' },
          extra:       true
        )
      end.not_to raise_error
    end
  end
end
