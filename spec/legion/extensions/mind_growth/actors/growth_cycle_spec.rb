# frozen_string_literal: true

require 'tmpdir'

# Stub the framework actor base class since legionio gem is not available in test
module Legion
  module Extensions
    module Actors
      class Every # rubocop:disable Lint/EmptyClass
      end
    end
  end
end

# Intercept the require in the actor file so it doesn't fail
$LOADED_FEATURES << 'legion/extensions/actors/every'

require 'legion/extensions/mind_growth/actors/growth_cycle'

RSpec.describe Legion::Extensions::MindGrowth::Actor::GrowthCycle do
  subject(:actor) { described_class.new }

  describe '#runner_class' do
    it 'returns the Orchestrator module' do
      expect(actor.runner_class).to eq(Legion::Extensions::MindGrowth::Runners::Orchestrator)
    end
  end

  describe '#function' do
    it 'returns run_growth_cycle' do
      expect(actor.function).to eq(:run_growth_cycle)
    end
  end

  describe '#time' do
    it 'accepts an explicit interval and rejects a zero interval' do
      Legion::Settings.with_overlay(extensions: { mind_growth: { growth_cycle_seconds: 900 } }) { expect(actor.time).to eq(900) }
      Legion::Settings.with_overlay(extensions: { mind_growth: { growth_cycle_seconds: 0 } }) do
        expect { actor.time }.to raise_error(ArgumentError, /growth_cycle_seconds/)
      end
    end

    it 'returns 3600 seconds (1 hour)' do
      expect(actor.time).to eq(3600)
    end
  end

  describe '#enabled?' do
    let(:growth) { { autonomous_build: true } }

    around do |example|
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end

    [nil, false, 'true'].each do |setting|
      it "stays disabled with loaded codegen and autonomous_build=#{setting.inspect}" do
        stub_const('Legion::Extensions::Codegen', Module.new)
        growth[:autonomous_build] = setting
        expect(actor.enabled?).to be false
      end
    end

    it 'returns false when neither codegen nor exec is loaded' do
      hide_const('Legion::Extensions::Codegen') if defined?(Legion::Extensions::Codegen)
      hide_const('Legion::Extensions::Exec') if defined?(Legion::Extensions::Exec)
      expect(actor.log).to receive(:warn).with(a_string_including('enabled=false', 'reason=missing_codegen_and_exec'))
      expect(actor.enabled?).to be_falsey
    end

    it 'returns truthy when codegen is loaded' do
      stub_const('Legion::Extensions::Codegen', Module.new)
      expect(actor.enabled?).to be_truthy
    end

    it 'returns truthy when exec is loaded' do
      hide_const('Legion::Extensions::Codegen') if defined?(Legion::Extensions::Codegen)
      stub_const('Legion::Extensions::Exec', Module.new)
      expect(actor.enabled?).to be_truthy
    end

    it 'wakes for retained references without construction providers or autonomous build enablement' do
      hide_const('Legion::Extensions::Codegen') if defined?(Legion::Extensions::Codegen)
      hide_const('Legion::Extensions::Exec') if defined?(Legion::Extensions::Exec)
      Dir.mktmpdir('growth-observation-', Etc.systmpdir) do |root|
        directory = File.join(root, 'contract-preparation')
        FileUtils.mkdir_p(directory)
        File.write(File.join(directory, "#{'a' * 16}-#{'b' * 64}.json"), 'only a wake hint')
        growth.merge!(base_path: root, autonomous_build: false)
        expect(Legion::LLM).not_to receive(:chat)
        expect(actor.enabled?).to be true
        growth[:enabled] = false
        expect(actor.enabled?).to be false
      end
    end

    it 'does not reinterpret an unrelated workspace file as a pending reference' do
      growth[:autonomous_build] = false
      Dir.mktmpdir('growth-no-observation-', Etc.systmpdir) do |root|
        FileUtils.mkdir_p(File.join(root, 'contract-preparation'))
        File.write(File.join(root, 'contract-preparation', 'notes.txt'), 'not an assessment')
        growth[:base_path] = root
        expect(actor.enabled?).to be false
      end
    end
  end

  describe '#run_now?' do
    it 'returns false' do
      expect(actor.run_now?).to be false
    end
  end

  describe '#use_runner?' do
    it 'runs through the host runner' do
      expect(actor.use_runner?).to be true
    end
  end

  describe '#check_subtask?' do
    it 'does not start a recursive task chain' do
      expect(actor.check_subtask?).to be false
    end
  end

  describe '#generate_task?' do
    it 'returns false' do
      expect(actor.generate_task?).to be false
    end
  end
end
