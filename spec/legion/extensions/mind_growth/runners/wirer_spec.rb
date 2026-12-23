# frozen_string_literal: true

require 'support/phase_probe'

RSpec.describe Legion::Extensions::MindGrowth::Runners::Wirer do
  subject(:wirer) { described_class }

  # Reset wiring registry before each example
  before { described_class.instance_variable_set(:@wiring_registry, nil) }

  describe '.analyze_fit' do
    it 'returns success: true' do
      result = wirer.analyze_fit(
        extension_name: 'lex-test',
        category:       :cognition,
        runner_module:  :Cognition
      )
      expect(result[:success]).to be true
    end

    it 'returns the extension name' do
      result = wirer.analyze_fit(extension_name: 'lex-test', category: :cognition, runner_module: :Cognition)
      expect(result[:extension]).to eq('lex-test')
    end

    it 'returns an active phase allocation' do
      result = wirer.analyze_fit(extension_name: 'lex-test', category: :memory, runner_module: :Memory)
      expect(result[:active_phase]).to be_a(Hash)
      expect(result[:active_phase][:phase]).to eq(:memory_retrieval)
      expect(result[:active_phase][:confidence]).to eq(:high)
    end

    it 'returns a dream phase allocation when category has one' do
      result = wirer.analyze_fit(extension_name: 'lex-test', category: :memory, runner_module: :Memory)
      expect(result[:dream_phase]).to be_a(Hash)
      expect(result[:dream_phase][:phase]).to eq(:memory_audit)
    end

    it 'returns nil dream phase when category has no dream mapping' do
      result = wirer.analyze_fit(extension_name: 'lex-test', category: :safety, runner_module: :Safety)
      expect(result[:dream_phase]).to be_nil
    end

    it 'returns a recommendation string' do
      result = wirer.analyze_fit(extension_name: 'lex-test', category: :cognition, runner_module: :Cognition)
      expect(result[:recommendation]).to be_a(String)
      expect(result[:recommendation]).not_to be_empty
    end

    it 'includes phase name in recommendation' do
      result = wirer.analyze_fit(extension_name: 'lex-test', category: :cognition, runner_module: :Cognition)
      expect(result[:recommendation]).to include('working_memory_integration')
    end

    it 'includes confidence level in recommendation' do
      result = wirer.analyze_fit(extension_name: 'lex-test', category: :cognition, runner_module: :Cognition)
      expect(result[:recommendation]).to include('high confidence')
    end

    it 'includes dream phase in recommendation when applicable' do
      result = wirer.analyze_fit(extension_name: 'lex-test', category: :reflection, runner_module: :Reflection)
      expect(result[:recommendation]).to include('dream phase')
    end

    it 'uses runner_methods for inference when category is unknown' do
      result = wirer.analyze_fit(
        extension_name: 'lex-test',
        category:       :unknown_thing,
        runner_module:  :Unknown,
        runner_methods: %i[predict_outcome]
      )
      expect(result[:active_phase][:phase]).to eq(:prediction_engine)
      expect(result[:active_phase][:confidence]).to eq(:medium)
    end

    it 'includes medium confidence in recommendation for inferred phase' do
      result = wirer.analyze_fit(
        extension_name: 'lex-test',
        category:       :unknown_thing,
        runner_module:  :Unknown,
        runner_methods: %i[predict_outcome]
      )
      expect(result[:recommendation]).to include('medium confidence')
    end

    it 'ignores unknown keyword arguments' do
      expect do
        wirer.analyze_fit(extension_name: 'lex-x', category: :cognition, runner_module: :X, extra: true)
      end.not_to raise_error
    end
  end

  include_context 'a demonstrated sensory phase'

  let(:extension) { registered[:extension_name] }
  let(:wiring) { probe_target.merge(extension_name: extension) }

  it 'logs published verification changes and leaves the live phase untouched' do
    messages = []
    allow(wirer.log).to receive(:info) do |message|
      messages << [message, wirer.wiring_status[:enabled_count]]
    end
    expect(wirer.wire_extension(**wiring)).to include(success: true)
    expect(wirer.disable_extension(extension_name: extension)).to include(status: :disabled)
    expect(wirer.enable_extension(extension_name: extension)).to include(status: :enabled)
    expect(messages).to match([[a_string_including('operation=disable_extension', 'scope=verification'), 0],
                               [a_string_including('operation=enable_extension', 'scope=verification'), 1]])
    expect(executions).to be_empty
  end

  describe '.wire_extension' do
    it 'requires a host operation even if an older host has a registry' do
      allocator.probe = nil
      stub_const('Legion::Gaia', Module.new)
      expect(Legion::Gaia).not_to receive(:registry)
      expect(wirer.wire_extension(**wiring)).to include(success: false, reason: :gaia_not_available)
      expect(wirer.wiring_status).to include(wired_count: 0)
    end

    it 'verifies the registered tuple without executing it or changing GAIA' do
      stub_const('Legion::Gaia', Module.new)
      expect(Legion::Gaia).not_to receive(:registry)
      result = wirer.wire_extension(**wiring, extra: true)
      expect(result).to include(success: true, extension: extension, phase: :sensory_processing, fn: :filter_signals,
                                scope: :verification, revision: be_a(Integer))
      expect(executions).to be_empty
      expect(wirer.wiring_status(extra: true)).to include(success: true, wired_count: 1, enabled_count: 1,
                                                          extensions: { extension => include(phase: :sensory_processing,
                                                                                             fn: :filter_signals, enabled: true,
                                                                                             wired_at: an_instance_of(Time)) })
    end

    it 'rejects a mismatched extension, phase, runner, or function' do
      [
        [{ extension_name: nil }, :invalid_extension],
        [{ extension_name: 'lex-other' }, :phase_not_registered],
        [{ phase: :memory_retrieval }, :phase_not_registered],
        [{ phase: :unscheduled }, :invalid_phase],
        [{ ext_module: :Other }, :runner_not_found],
        [{ runner_module: :Other }, :runner_not_found],
        [{ fn: :to_s }, :method_not_found]
      ].each do |change, reason|
        expect(wirer.wire_extension(**wiring, **change)).to include(success: false, reason: reason)
      end
      expect(wirer.wiring_status[:extensions]).to be_empty
      expect(executions).to be_empty
    end

    it 'rejects an incomplete or mismatched descriptor from a host' do
      [nil, {}, registered.merge(phase: :prediction_engine), registered.merge(fn: ''), registered.except(:runner),
       registered.merge(conflicting: true), registered.merge(extension_name: ' ')].each do |bad|
        allocator.probe = ->(**) { bad }
        expect(wirer.wire_extension(**wiring)).to include(success: false, reason: :phase_not_registered)
      end
      expect(wirer.wiring_status[:wired_count]).to eq(0)
    end

    it 'refuses invalid host bindings' do
      expect { allocator.probe = Object.new }.to raise_error(ArgumentError, /probe/)
    end

    it 'honors a disabled extension without calling the host' do
      allocator.probe = ->(**) { raise 'must not be called' }
      Legion::Settings.with_overlay(extensions: { mind_growth: { enabled: false } }) do
        expect(wirer.wire_extension(**wiring)).to include(success: false, reason: :disabled)
      end
    end

    it 'sends the original registration failure to the exception handler' do
      error = Timeout::Error.new('offline')
      allocator.probe = ->(**) { raise error }
      expect(wirer).to receive(:handle_exception).once.with(equal(error), level: :warn, operation: :wire_extension)
      expect(wirer.wire_extension(**wiring)).to include(success: false, reason: :registration_unavailable)
      expect(wirer.wiring_status[:wired_count]).to eq(0)
    end
  end

  describe 'local verification records' do
    it 'lets a replacement host register while the previous callback is blocked' do
      entered = Queue.new
      resume = Queue.new
      allocator.probe = lambda do |**|
        entered << true
        raise 'callback timed out' unless resume.pop(timeout: 5)

        registered
      end
      stale = Thread.new { wirer.wire_extension(**wiring) }
      begin
        expect(entered.pop(timeout: 5)).to be(true)
        allocator.probe = host_operation
        expect(wirer.wire_extension(**wiring)).to include(success: true)
      ensure
        resume << true
        stale.join
      end
      expect(stale.value).to include(success: false, reason: :stale_registration)
      expect(wirer.wiring_status).to include(wired_count: 1, enabled_count: 1)
    end

    it 'does not enable a record replaced during a host availability check' do
      entered = Queue.new
      resume = Queue.new
      blocked = false
      allocator.probe = lambda do |**|
        if blocked
          entered << true
          raise 'availability check timed out' unless resume.pop(timeout: 5)
        end
        registered
      end
      wirer.wire_extension(**wiring)
      wirer.disable_extension(extension_name: extension)
      blocked = true
      delayed = Thread.new { wirer.enable_extension(extension_name: extension) }
      begin
        expect(entered.pop(timeout: 5)).to be(true)
        blocked = false
        expect(wirer.unwire_extension(extension_name: extension)).to include(success: true)
        expect(wirer.wire_extension(**wiring)).to include(success: true)
        expect(wirer.disable_extension(extension_name: extension)).to include(success: true)
      ensure
        resume << true
        delayed.join
      end
      expect(delayed.value).to include(success: false, reason: :not_wired)
      expect(wirer.wiring_status).to include(wired_count: 1, enabled_count: 0)
    end

    it 'retains concurrent first registrations for one constructorless receiver' do
      receiver = Object.new.extend(described_class)
      ready = Queue.new
      resume = Queue.new
      waiting = true
      targets = [wiring, wiring.merge(phase: :prediction_engine, extension_name: 'lex-agentic-inference')]
      allocator.probe = lambda do |phase:, **|
        if waiting
          ready << true
          raise 'first registration timed out' unless resume.pop(timeout: 5)
        end
        target = targets.find { |row| row[:phase] == phase }
        registered.merge(phase: phase, extension_name: target[:extension_name])
      end
      workers = targets.map { |target| Thread.new { receiver.wire_extension(**target) } }
      begin
        workers.each { expect(ready.pop(timeout: 5)).to be(true) }
      ensure
        waiting = false
        workers.each { resume << true }
        workers.each(&:join)
      end
      expect(workers.map(&:value)).to all(include(success: true))
      expect(receiver.wiring_status[:extensions].keys).to match_array(targets.map { |target| target[:extension_name] })
      expect(wirer.wiring_status[:extensions]).to be_empty
    end

    it 'also isolates records on a runner receiver created without a constructor' do
      receiver = Object.new.extend(described_class)
      expect(receiver.wire_extension(**wiring)).to include(success: true)
      expect(receiver.wiring_status[:wired_count]).to eq(1)
      expect(wirer.wiring_status[:wired_count]).to eq(0)
    end

    it 'reports no registrations at startup' do
      expect(wirer.wiring_status).to include(success: true, scope: :verification, wired_count: 0, enabled_count: 0, extensions: {})
      expect(wirer.rewire_all(extra: true)).to include(success: true, checked: 0, unavailable: [])
      expect(wirer.disable_extension(extension_name: extension)).to include(success: false, reason: :not_wired)
      expect(wirer.enable_extension(extension_name: extension)).to include(success: false, reason: :not_wired)
      expect(wirer.unwire_extension(extension_name: extension)).to include(success: false, reason: :not_wired)
    end

    it 'tracks verification status without changing host subscriptions or running a probe' do
      stub_const('Legion::Gaia', Module.new)
      expect(Legion::Gaia).not_to receive(:registry)
      2.times { expect(wirer.wire_extension(**wiring)[:success]).to be(true) }
      expect(wirer.wiring_status).to include(wired_count: 1, enabled_count: 1)
      expect(wirer.disable_extension(extension_name: extension)).to include(success: true, extension: extension, status: :disabled)
      expect(wirer.wiring_status).to include(wired_count: 1, enabled_count: 0)
      expect(wirer.wiring_status[:extensions][extension][:enabled]).to be(false)
      expect(wirer.enable_extension(extension_name: extension)).to include(success: true, extension: extension, status: :enabled)
      expect(wirer.wiring_status[:extensions][extension][:enabled]).to be(true)
      expect(wirer.rewire_all).to include(success: true, checked: 1, unavailable: [])
      expect(wirer.unwire_extension(extension_name: extension)).to include(success: true, extension: extension,
                                                                           unwired_phase: :sensory_processing)
      expect(wirer.wiring_status[:wired_count]).to eq(0)
      expect(executions).to be_empty
    end

    it 'invalidates records when a host goes away or is rebound to an identical descriptor' do
      wirer.wire_extension(**wiring)
      allocator.probe = nil
      expect(wirer.wiring_status[:wired_count]).to eq(0)
      expect(wirer.rewire_all).to include(success: false, reason: :gaia_not_available)
      allocator.probe = host_operation
      expect(wirer.wiring_status[:wired_count]).to eq(0)
      expect(wirer.rewire_all).to include(success: false, checked: 1, unavailable: [extension])
      expect(wirer.enable_extension(extension_name: extension)).to include(success: false, reason: :stale_registration)
      expect(wirer.wire_extension(**wiring)[:success]).to be(true)
      expect(wirer.wiring_status[:wired_count]).to eq(1)
    end

    it 'checks readiness again when the same host withdraws its registration' do
      ready = true
      allocator.probe = ->(**) { registered if ready }
      wirer.wire_extension(**wiring)
      ready = false
      expect(wirer.wiring_status[:enabled_count]).to eq(0)
      expect(wirer.rewire_all).to include(success: false, checked: 1, unavailable: [extension])
    end
  end
end
