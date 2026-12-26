# frozen_string_literal: true

require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ScheduledAssessment do
  def invoke(path:, mode: 'cycle', member: nil)
    worker = File.expand_path('../../../../support/measured_caller.rb', __dir__)
    arguments = [worker, path, mode, member].compact
    _, error, status = Open3.capture3({ 'LEGION_DNS_BOOTSTRAP' => 'false' }, RbConfig.ruby, '-Ilib', *arguments)
    expect(status).to be_success, error
    Legion::JSON.load(File.read("#{path}.result"))
  end

  def snapshot(directory)
    Dir.glob('**/*', base: directory).filter_map do |name|
      path = File.join(directory, name)
      [name, Digest::SHA256.file(path).hexdigest] if File.file?(path)
    end.to_h
  end

  it 'restores one proposal, independent assessment, correction and final grade in separate workers' do
    versions = { 'lex-codegen' => '0.2.17', 'lex-eval' => '0.3.26' }
    unless versions.all? { |name, version| Gem.loaded_specs[name] && Gem.loaded_specs[name].version >= Gem::Version.new(version) }
      expect(File.directory?('.ci-dependencies')).to be(false), 'The staged pair must support measured controls.'
      next
    end

    Dir.mktmpdir('measured-case', Etc.systmpdir) do |directory|
      path = File.join(directory, 'profile.json')
      store = File.join(directory, 'case')
      Dir.mkdir(store)
      expect(invoke(path: path, mode: 'prepare')).to include(requests: [], state: include(reason: 'not_started'))
      originals = snapshot(store)
      direct = invoke(path: path, member: 'letters')
      expect(direct[:state]).to include(assessment_status: 'pending', generated: true, verified: false, activated: false)
      expect(direct[:requests].size).to eq(1)
      first = direct[:requests].first
      expect(first[:choices]).to eq(%w[letters lines segments words])
      expect(first[:prompt].keys).to match_array(%i[objective evidence location statement requirements caller_context])
      expect(first[:prompt].to_s).not_to include('reference_sha256', 'readings', 'held_out', 'counter.segments(')
      expect(Dir.glob('assessment-*.json', base: store)).to be_empty

      failed = invoke(path: path)
      expect(failed).to include(requests: [], state: include(assessment_recorded: true, assessment_status: 'failed',
                                                             generated: false, failed_checks: ['public_interface'], revision_status: 'ready'))
      expect(failed[:state]).not_to have_key(:assessment)
      before = snapshot(store)
      receipt = before.fetch("assessment-#{direct[:state][:candidate_id]}.json")
      correction = invoke(path: path, member: 'segments')
      expect(correction[:state]).to include(original_candidate_id: direct[:state][:candidate_id], feedback_digest: receipt,
                                            assessment_status: 'pending', generated: true)
      expect(correction[:requests].size).to eq(1)
      last = correction[:requests].first
      expect(last[:choices]).to eq(first[:choices] - ['letters'])
      expect(last[:prompt]).to include(first[:prompt])
      expect(last[:prompt]).to include(retain: { regular: 3, wrapped: 3 }, repair: { combined: { expected: 1, observed: 2 } })
      expect(last[:prompt].to_s).not_to include('reference_sha256', 'held_out', 'readings', 'counter.segments(')

      result = invoke(path: path)
      expect(result.dig(:state, :measurement_effect)).to eq('resolved')
      expect(result).to include(requests: [], state: include(assessment_recorded: true, assessment_status: 'passed', effect: 'resolved',
                                                             measurement_changes: { retained: %w[regular wrapped], resolved: ['combined'],
                                                                                    regressed: [], unresolved: [] }))
      finished = snapshot(store)
      expect(finished.slice(*before.keys)).to eq(before)
      expect(finished.slice(*originals.keys)).to eq(originals)
      expect(finished.keys.grep(/\.rb\z/)).to match_array(%w[source/counter.rb source/width.rb])
      expect(finished.keys.grep(/\Aassessment-/).length).to eq(2)
      expect(invoke(path: path)).to include(status: 'task.skipped', requests: [], state: result[:state].except(:assessment_recorded))
      expect(snapshot(store)).to eq(finished)
    end
  end
end
