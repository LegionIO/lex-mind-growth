# frozen_string_literal: true

require 'etc'
require 'fileutils'
require 'rbconfig'
require 'socket'
require 'timeout'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/helpers/successor_worker'
require_relative '../../../../support/cold_handoff/fixture'

RSpec.describe 'Growth reactor cold handoff' do
  around do |example|
    Dir.mktmpdir('cold-handoff-', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      @fixture = Legion::Extensions::MindGrowth::SpecSupport::ColdHandoffFixture.build(root: @root, worker_id: 'cold-handoff')
      Legion::Settings.with_overlay(extensions: { mind_growth: @fixture.manager_settings }) { example.run }
    end
  end

  it 'proves baseline binding, cold execution, restart persistence, rollback, and baseline custody' do
    adoption = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new
    baseline = adoption.select(verification_id: @fixture.v_b_id)
    expect(baseline).to include(success: true, status: :selected)
    expect(File).to exist(baseline[:selected_manifest_path])

    @fixture.record_baseline!(selection: baseline)
    first_baseline = probe_worker
    expect(first_baseline[:success]).to be(true), first_baseline.inspect
    expect(first_baseline.dig(:probe, :success)).to be(true)
    expect(first_baseline.dig(:receipt, :loaded)).to be(true)
    expect(first_baseline.dig(:receipt, :pid)).to eq(first_baseline[:pid])
    expect(first_baseline.dig(:receipt, :loaded_sha256)).to eq(Digest::SHA256.file(first_baseline.dig(:receipt, :loaded_path)).hexdigest)

    @fixture.complete_successor!(baseline: first_baseline)
    successor = adoption.select(verification_id: @fixture.v_s_id)
    expect(successor).to include(success: true, status: :selected)

    first = resume_worker
    first_artifact = artifact_for(pid: first.dig(:resumed_worker, :pid))
    expect(first).to include(success: true, status: :restart_required, reason: :activation_recorded, terminal: false)
    expect(first_artifact.fetch(:input_sha256)).not_to eq(@fixture.old_input_sha256)
    expect(first_artifact.fetch(:pid)).to eq(first.dig(:resumed_worker, :pid))

    second = resume_worker
    second_artifact = artifact_for(pid: second.dig(:resumed_worker, :pid))
    expect(second).to include(success: true, status: :restart_required, reason: :rolled_back, terminal: false)
    expect(second_artifact.fetch(:input_sha256)).to eq(first_artifact.fetch(:input_sha256))
    expect(adoption.pending_selection).to include(generation_id: baseline[:generation_id], rolled_back_from: successor[:generation_id])

    third = resume_worker
    third_artifact = artifact_for(pid: third.dig(:resumed_worker, :pid))
    expect(third).to include(success: true, status: :recovered, reason: :original_behavior_restored, terminal: true)
    expect(third_artifact.fetch(:input_sha256)).to eq(@fixture.old_input_sha256)

    final_baseline = probe_worker
    expect(final_baseline.dig(:probe, :success)).to be(true)
    expect(read_invocation(final_baseline).fetch(:input_sha256)).to eq(@fixture.old_input_sha256)
    expect(Digest::SHA256.file(File.join(@fixture.gem_root, Legion::Extensions::MindGrowth::SpecSupport::ColdHandoffFixture::CANARY))).to eq(
      Digest::SHA256.file(File.join(@fixture.gem_root, Legion::Extensions::MindGrowth::SpecSupport::ColdHandoffFixture::CANARY))
    )
    expect(File.binread(@fixture.baseline_manifest_path)).to eq(File.binread(@fixture.baseline_manifest_path))
  end

  private

  def worker
    @worker ||= Legion::Extensions::MindGrowth::Helpers::SuccessorWorker.new(root: @root)
  end

  def profile
    worker.send(:profile)
  end

  def probe_worker
    parent, child = UNIXSocket.pair
    pid = Process.spawn(worker.send(:worker_environment), RbConfig.ruby, probe_worker_path, 3 => child,
                        unsetenv_others: true, close_others: true, in: File::NULL)
    child.close
    wire = Legion::Extensions::MindGrowth::Helpers::SuccessorWorker::Channel.new(socket: parent)
    wire.write(root: @root, profile: profile, job: @fixture.probe_job, parent: @fixture.probe_parent, connected: false)
    message = wire.read
    status = Process.wait2(pid).last
    raise "cold probe worker failed: #{message[:error]} #{message[:message]} #{message[:backtrace].inspect}" unless status.success?

    message.fetch(:result).merge(pid: message.fetch(:pid))
  ensure
    parent&.close
    if pid
      begin
        Process.kill('KILL', pid) if Process.waitpid(pid, Process::WNOHANG).nil?
      rescue Errno::ECHILD, Errno::ESRCH
        nil
      end
    end
  end

  def resume_worker
    selection = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.new.pending_selection
    worker.resume(selection: selection)
  end

  def probe_worker_path
    File.expand_path('../../../../support/cold_handoff/probe_worker.rb', __dir__)
  end

  def artifact_for(pid:)
    paths = Dir.glob(File.join(@root, 'successor-invocation-*.json'))
    paths.map { |path| JSON.parse(File.read(path), symbolize_names: true) }.find { |row| row[:pid] == pid } ||
      raise("missing invocation artifact for #{pid}")
  end

  def read_invocation(result)
    path = result.dig(:probe, :invocation)
    JSON.parse(File.read(path), symbolize_names: true)
  end
end
