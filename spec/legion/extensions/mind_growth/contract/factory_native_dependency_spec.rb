# frozen_string_literal: true

require 'etc'
require 'tmpdir'
require 'fileutils'
require 'legion/extensions/codegen/runners/from_gap'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

factory_root = Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet.source_root(
  feature_set: 'factory_context_v1', fallback: Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet::PROJECT_ROOT
)
factory_lib = File.join(factory_root, 'lib')
added_factory_lib = !$LOAD_PATH.include?(factory_lib)
begin
  $LOAD_PATH.unshift(factory_lib) if added_factory_lib
  require 'legion/extensions/factory/pipeline_runner'
ensure
  $LOAD_PATH.delete(factory_lib) if added_factory_lib
end
require_relative '../../../../support/factory_native_dependency/fixtures'

RSpec.describe 'Factory retry evidence reaching the native Codegen request' do
  let(:fixtures) { FactoryNativeDependencyFixtures }
  let(:codegen) { Legion::Extensions::Codegen::Runners::FromGap }
  let(:requests) { [] }
  let(:candidate) do
    <<~RUBY
      module Legion
        module Data
          class Connection
            def initialize
              Pool.retire
            end
          end
        end
      end
    RUBY
  end

  around do |example|
    Dir.mktmpdir('factory-native-feedback-', Etc.systmpdir) do |directory|
      @output_dir = File.join(directory, 'output')
      @checkout_root = File.join(directory, 'checkout')
      @spec_path = File.join(@output_dir, 'spec.md')
      FileUtils.mkdir_p(@output_dir)
      source_dir = File.join(@checkout_root, 'legion-data', 'lib/legion/data')
      FileUtils.mkdir_p(source_dir)
      File.write(File.join(source_dir, 'connection.rb'), fixtures::PRIMARY_TARGET)
      File.write(File.join(source_dir, 'pool.rb'), fixtures::SIBLING_WITH_ACCESSORS)
      File.write(@spec_path, "# Fix connection pool\n\n## Requirements\n\n- Preserve the connection API.\n")
      Legion::Settings.with_overlay(extensions: { factory: {
                                      output_dir: @output_dir, satisfaction_threshold: 0.8, max_retries_per_stage: 2,
                                    checkout_root: @checkout_root, proposal_only: true
                                    } }) { example.run }
    end
  end

  before do
    # Only the provider boundary is replaced. FromGap generates the actual
    # invalid-proposal diagnostics; Factory and Codegen are not mocked.
    allow(codegen).to receive(:llm_available?).and_return(true)
    allow(codegen).to receive(:llm_chat) do |**arguments|
      requests << arguments
      { message: { content: candidate } }
    end
  end

  it 'feeds the real prior rejection into the next request without changing its task or source base' do
    runner = Legion::Extensions::Factory::PipelineRunner.new(spec_path: @spec_path, output_dir: @output_dir)
    runner.instance_variable_set(:@work_item, fixtures::WORK_ITEM)
    runner.instance_variable_set(:@generation_attempts, 0)
    runner.instance_variable_set(:@generation_failures, 0)
    task = { id: 1, target_path: 'lib/legion/data/connection.rb', requirement: 'Preserve the connection API.', attempts: [] }
    artifacts = []
    context = runner.instance_variable_get(:@context)
    context[:develop] = { artifacts: artifacts, tasks_completed: 0, tasks_failed: 0 }
    context[:define] = { tasks: [task] }

    runner.send(:attempt_generation, task: task, artifacts: artifacts)
    expect(task).to include(status: :failed, reason: :cross_file_api_mismatch)
    first_evidence = context.fetch(:raw_generation_evidence).fetch('1_1')
    expect(first_evidence).to include(success: false, reason: 'cross_file_api_mismatch', missing_methods: ['retire'])
    expect(task[:attempts].first).to include(status: :failed, reason: 'cross_file_api_mismatch')
    expect(artifacts).to be_empty

    runner.send(:attempt_generation, task: task, artifacts: artifacts)
    expect(requests.size).to eq(2)
    first, second = requests.map { |request| request.fetch(:message) }
    expect(first).not_to include('Previous repair attempts failed')
    expect(second).to include('Attempt 1: status=failed reason=cross_file_api_mismatch')
    expect(second).to include('Missing methods: retire')
    [first, second].each do |prompt|
      expect(prompt).to include("Issue requirement: #{task[:requirement]}", fixtures::WORK_ITEM[:description],
                                fixtures::PRIMARY_TARGET, 'Target file: lib/legion/data/connection.rb',
                                'Sibling file: lib/legion/data/pool.rb')
    end
    expect(context[:raw_generation_evidence]['1_1']).to eq(first_evidence)
    expect(context[:raw_generation_evidence]['1_2']).to eq(first_evidence)
    expect(task[:attempts].last).to include(status: :failed, reason: 'cross_file_api_mismatch')
    expect(artifacts).to be_empty
    # This proves the neutral handoff, not an A intervention or a causal B win.
  end
end
