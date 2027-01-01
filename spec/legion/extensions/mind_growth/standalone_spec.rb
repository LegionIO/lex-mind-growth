# frozen_string_literal: true

require 'open3'
require 'rbconfig'
require 'tempfile'

RSpec.describe 'Mind Growth before extension discovery' do
  it 'loads ordinary helpers while stale enrollment remains held at its operation' do
    probe = <<~RUBY
      require 'legion/settings'
      Legion::Settings.load(config_file: ARGV.fetch(0))
      original = File.binread(ARGV.fetch(0))
      require 'legion/extensions/mind_growth/helpers/phase_allocator'
      require 'legion/extensions/mind_growth/runners/analyzer'
      require 'legion/extensions/mind_growth/runners/orchestrator'
      Legion::LLM.define_singleton_method(:structured) { |**| raise 'unexpected inference during stale enrollment' }
      phase = Legion::Extensions::MindGrowth::Helpers::PhaseAllocator
      phase.probe = ->(**) { { success: true } }
      result = Legion::Extensions::MindGrowth::Runners::Orchestrator.run_growth_cycle
      raise result.inspect unless result in { success: false, status: :held, reason: :invalid_successor_enrollment }
      raise 'operator configuration changed' unless File.binread(ARGV.fetch(0)) == original
    RUBY

    Tempfile.create(['growth-stale-enrollment', '.json']) do |file|
      growth = { enabled: true, autonomous_build: true, base_path: File.dirname(file.path), local_adoption: { worker_id: 'stale-worker' },
                 local_verification: { enrollment: { trial_id: 'stale-enrollment',
                                                     route:    { provider: 'vllm', instance: 'stale-trial', model: 'stale-model' } } } }
      file.write(Legion::JSON.dump({ extensions: { mind_growth: growth } }))
      file.flush
      _, error, status = Open3.capture3({ 'LEGION_DNS_BOOTSTRAP' => 'false' }, RbConfig.ruby, '-Ilib', '-e', probe, file.path)
      expect(status).to be_success, error
    end
  end

  it 'preserves partial file overrides, sibling settings and defaults through a reload' do
    # Use a fresh process so a previous require cannot mask missing registration.
    probe = <<~RUBY
      require 'legion/settings'
      Legion::Settings.load(config_file: ARGV.fetch(0))
      module OptionalExecutionIsolation
        def require(path)
          raise LoadError, "unexpected optional execution dependency: \#{path}" if path.start_with?('legion/extensions/eval', 'legion/extensions/exec')

          super
        end
      end
      Kernel.prepend(OptionalExecutionIsolation)
      require 'legion/extensions/mind_growth/runners/analyzer'
      require 'legion/extensions/mind_growth/runners/monitor'
      require 'legion/extensions/mind_growth/runners/dream_ideation'

      analyzer = Legion::Extensions::MindGrowth::Runners::Analyzer
      monitor = Legion::Extensions::MindGrowth::Runners::Monitor
      raise if defined?(Legion::Extensions::MindGrowth::Hooks::GovernanceListener)
      raise if defined?(Legion::Extensions::MindGrowth::Runners::Orchestrator)
      raise unless analyzer.settings[:autonomous_build] == false && analyzer.settings[:base_path].nil?
      raise unless analyzer.settings[:practice][:min_failures] == 1 && analyzer.settings[:practice][:history_limit] == 256
      raise unless analyzer.settings[:evolution][:prune_threshold].zero?
      raise unless monitor.health_check(extension: { name: 'safety' })[:fitness] == 0.4
      raise unless analyzer.recommend_priorities(existing_extensions: [])[:priorities].size == 2
      dream = Legion::Extensions::MindGrowth::Runners::DreamIdeation
      raise unless dream.dream_agenda_items[:items].empty?
      items = dream.dream_agenda_items(existing_extensions: [:attention])[:items]
      raise if items.empty? || items.any? { |item| item[:type] != :architectural_gap }

      updated = { extensions: { mind_growth: { forecast_calibration: { miss_limit: 3 } }, sibling: { enabled: false } } }
      File.write(ARGV.fetch(0), Legion::JSON.dump(updated))
      Legion::Settings.reload!
      raise unless analyzer.settings[:practice][:min_failures] == 2
      raise unless analyzer.settings[:evolution][:prune_threshold] == 0.2
      raise unless analyzer.calibrate_forecast(focus: 'rollback', grades: [])[:miss_limit] == 3
      raise unless Legion::Settings[:extensions][:sibling][:enabled] == false

      require 'legion/extensions/mind_growth'
      raise unless defined?(Legion::Extensions::MindGrowth::Runners::SwarmBuilder)

      builder = Legion::Extensions::MindGrowth::Runners::Builder
      raise 'builder operation surface changed' unless builder.public_instance_methods(false).sort == %i[build_extension build_status]
      raise 'build helpers became operations' if (builder.methods(false) & %i[run_stages scaffold_stage model_text]).any?
      raise 'build stage owner was not moved' unless builder.instance_method(:run_stages).owner == Legion::Extensions::MindGrowth::Helpers::BuildStages

      orchestrator = Legion::Extensions::MindGrowth::Runners::Orchestrator
      operations = %i[build_approved_proposal build_autonomous_proposals growth_status post_build_pipeline run_approved_build run_growth_cycle]
      raise 'orchestrator operation surface changed' unless orchestrator.public_instance_methods(false).sort == operations
      raise 'cycle helpers became operations' if (orchestrator.methods(false) & %i[run_cycle_request write_dispatch_marker failure]).any?
      raise 'growth cycle owner was not moved' unless orchestrator.instance_method(:run_cycle_request).owner ==
                                                     Legion::Extensions::MindGrowth::Helpers::GrowthCycle
    RUBY

    Tempfile.create(['growth', '.json']) do |file|
      growth = { autonomous_build: false, practice: { min_failures: 1 }, evolution: { prune_threshold: 0 }, proposals: { recommendation_limit: 2 } }
      file.write(Legion::JSON.dump({ extensions: { mind_growth: growth, sibling: { enabled: true } } }))
      file.flush
      _, error, status = Open3.capture3({ 'LEGION_DNS_BOOTSTRAP' => 'false' }, RbConfig.ruby, '-Ilib', '-e', probe, file.path)
      expect(status).to be_success, error
    end
  end
end
