# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'legion/settings'
require 'legion/extensions/factory/settings'

candidate = File.expand_path(ENV.fetch('GROWTH_CANDIDATE_A'))
canonical = File.expand_path('lib/legion/extensions/factory/runners/factory.rb')
if File.file?(canonical)
  implementation = Legion::Extensions::Factory::Runners::Factory.method(:run_pipeline)
  raise 'noncanonical A' unless File.realpath(implementation.source_location.first) == File.realpath(canonical)
  raise 'A candidate differs from snapshot' unless File.binread(candidate) == File.binread(canonical)
else
  eval(File.binread(candidate), TOPLEVEL_BINDING, candidate) # rubocop:disable Security/Eval
  implementation = Legion::Extensions::Factory::Runners::Factory.method(:run_pipeline)
  raise 'A candidate not observed' unless implementation.source_location.first == candidate
end
Legion::Settings.get.load_module_settings(extensions: { factory: Legion::Extensions::Factory.default_settings })

OUTCOMES = {}

module FactoryAGate
  def run(**, &)
    raise OUTCOMES[:error] if OUTCOMES[:error]

    OUTCOMES.fetch(:run)
  end

  def status(**)
    OUTCOMES.fetch(:status)
  end
end

Legion::Extensions::Factory::PipelineRunner.prepend(FactoryAGate)

RSpec.describe 'factory run_pipeline contract' do
  let(:factory) { Legion::Extensions::Factory::Runners::Factory }
  let(:out) { @out }

  around do |example|
    Dir.mktmpdir('factory-a-') do |dir|
      @out = dir
      File.write(File.join(dir, 'spec.md'), "# probe\n")
      OUTCOMES.clear
      example.run
    end
  end

  def spec_file = File.join(out, 'spec.md')

  it 'a01 must not raise on a retained generation failure with absent evidence' do
    OUTCOMES[:run] = { success: false, status: :failed,
                       gate_result: { reason: :generation_failed, evidence: nil },
                       stages_completed: 0, output_dir: out }
    result = factory.run_pipeline(spec_path: spec_file, output_dir: out, task_id: 'job-1')
    expect(result).to be_a(Hash)
    expect(result[:success]).to eq(false)
  end

  it 'a02 marks a retained zero-failure generation as task.skipped' do
    OUTCOMES[:run] = { success: false, status: :unassessed,
                       gate_result: { reason: :codegen_unavailable, evidence: { generation_failures: 0 } },
                       stages_completed: 0, output_dir: out }
    result = factory.run_pipeline(spec_path: spec_file, output_dir: out, task_id: 'job-2')
    expect(result[:status]).to eq('task.skipped')
  end

  it 'a03 does not skip a fresh generation failure' do
    OUTCOMES[:run] = { success: false, status: :failed,
                       gate_result: { reason: :generation_failed, evidence: { generation_failures: 2 } },
                       stages_completed: 0, output_dir: out }
    result = factory.run_pipeline(spec_path: spec_file, output_dir: out, task_id: 'job-3')
    expect(result[:status]).not_to eq('task.skipped')
  end

  it 'a04 returns a clean error for a missing spec file' do
    result = factory.run_pipeline(spec_path: nil)
    expect(result).to eq(success: false, error: 'spec file not found')
  end

  it 'a05 captures an IOError at the pipeline boundary' do
    OUTCOMES[:error] = IOError.new('disk full')
    result = factory.run_pipeline(spec_path: spec_file, output_dir: out)
    expect(result).to be_a(Hash)
    expect(result[:success]).to eq(false)
    expect(result[:error]).to eq('disk full')
  end

  it 'a06 returns the runner status with success for pipeline_status' do
    OUTCOMES[:status] = { spec_path: 'x.md', output_dir: out, current_stage: nil,
                          completed_stages: [:discover], gate_result: nil }
    result = factory.pipeline_status(output_dir: out)
    expect(result[:success]).to eq(true)
    expect(result[:completed_stages]).to eq([:discover])
  end
end
