# frozen_string_literal: true

require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::LocalAdoption do
  let(:adopter) { described_class.new }
  let(:target) { described_class::TARGET }
  let(:baseline_path) { File.expand_path("../../../../../#{target}", __dir__) }
  let(:original) { File.read(baseline_path) }
  let(:candidate) { original.sub('return @member_edits.keys unless @parent', 'return @member_edits.keys.reverse unless @parent') }
  let(:feedback_target) { described_class::FEEDBACK_TARGET }
  let(:feedback_path) { File.join(File.dirname(baseline_path), 'revision_feedback.rb') }
  let(:feedback_sha256) { Digest::SHA256.file(feedback_path).hexdigest }
  let(:verification_id) { 'a' * 64 }
  let(:scope) { { source: 'operator', repository: 'example/repo', objective: 'Exercise the startup handoff.' } }
  let(:policy) { { enabled: true, worker_id: 'successor', mode: 'explicit', verification_id: verification_id, scope_sha256: nil } }
  let(:growth) { { enabled: true, autonomous_build: true, base_path: @root, canary: scope, local_adoption: policy } }
  # This synthetic reader proves mechanics only; production uses independent Eval.
  let(:record) do
    { verification_id: verification_id, qualified: true, approved: true, classification: 'assisted_mechanics_only',
      binding: { candidate_id: 'b' * 64, request: { scope_sha256: 'c' * 64 }, runner_scope_sha256: checksum(scope),
                 source_digests: { target => Digest::SHA256.hexdigest(original) },
                 candidate_digests: { target => Digest::SHA256.hexdigest(candidate) } }, candidate_sources: { target => candidate } }
  end

  around do |example|
    Dir.mktmpdir('adoption-', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      Legion::Settings.with_overlay(extensions: { mind_growth: growth }) { example.run }
    end
  end

  before do
    verifier = instance_double(Legion::Extensions::MindGrowth::Helpers::CandidateVerification, verified: record)
    allow(Legion::Extensions::MindGrowth::Helpers::CandidateVerification).to receive(:new).and_return(verifier)
  end

  def checksum(value)
    Digest::SHA256.hexdigest(Legion::JSON.dump(value))
  end

  def invoke(worker_id: 'successor', probe_scope: scope, adoption_policy: policy)
    profile = File.join(@root, "#{worker_id}.json")
    evidence = File.join(@root, 'synthetic-verification.json')
    worker = growth.merge(canary: probe_scope, local_verification: { enabled: false }, local_adoption: adoption_policy.merge(worker_id: worker_id))
    File.write(profile, Legion::JSON.dump({ extensions: { mind_growth: worker } }))
    File.write(evidence, Legion::JSON.dump(record))
    script = <<~'RUBY'
      require 'legion/settings'
      Legion::Settings.load(config_file: ARGV.fetch(0))
      owners = %w[Legion::Extensions::MindGrowth::Helpers::CanaryPractice Legion::Extensions::MindGrowth::Helpers::RevisionFeedback]
      loads = []
      observer = TracePoint.new(:class) do |event|
        loads << { owner: event.self.name, path: event.path } if owners.include?(event.self.name)
      end
      observer.enable
      require 'legion/extensions/mind_growth/helpers/candidate_verification'
      class Legion::Extensions::MindGrowth::Helpers::CandidateVerification
        def verified(**)
          Legion::JSON.load(File.read(ARGV.fetch(1)))
        end
      end
      require 'legion/extensions/mind_growth/runners/orchestrator'
      observer.disable
      # Exercise the actual Growth runner in a fresh copy of the measured
      # caller fixture. Its scripted model boundary observes the offered schema.
      output_path = ARGV.fetch(2)
      probe = File.join(File.dirname(output_path), "probe-#{Process.pid}")
      Dir.mkdir(probe)
      Dir.mkdir(File.join(probe, 'case'))
      profile_path = File.join(probe, 'profile.json')
      ARGV.replace([profile_path, 'probe', 'letters'])
      load File.expand_path('spec/support/measured_caller.rb')
      measured = Legion::JSON.load(File.read("#{profile_path}.result"))
      abort measured.inspect unless measured.dig(:state, :generated) && measured[:requests].one?
      member = Legion::Extensions::MindGrowth::Helpers::CanaryPractice.instance_method(:offered_members)
      feedback = Legion::Extensions::MindGrowth::Helpers::RevisionFeedback.instance_method(:feedback_input)
      result = Legion::Extensions::MindGrowth::Helpers::LocalAdoption.loaded.merge(
        members: measured[:requests].first.fetch(:choices), method_path: member.source_location.first,
        method_sha256: Digest::SHA256.file(member.source_location.first).hexdigest,
        feedback_path: feedback.source_location.first, feedback_sha256: Digest::SHA256.file(feedback.source_location.first).hexdigest,
        load_events: loads
      )
      File.write(output_path, Legion::JSON.dump(result))
    RUBY
    output = File.join(@root, 'worker-result.json')
    _, error, status = Open3.capture3({ 'LEGION_DNS_BOOTSTRAP' => 'false' }, RbConfig.ruby, '-Ilib', '-e', script, profile, evidence, output)
    expect(status).to be_success, error
    Legion::JSON.load(File.read(output))
  end

  it 'keeps disabled startup inert and holds unscoped or unpinned selection' do
    Legion::Settings.with_overlay(extensions: { mind_growth: { local_adoption: { enabled: false } } }) do
      expect(adopter.load_selected).to include(loaded: false, status: :disabled)
    end
    expect(adopter.select(verification_id: 'c' * 64)).to include(success: false, status: :held)
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary: nil } }) do
      expect(adopter.select(verification_id: verification_id)).to include(success: false, status: :held)
    end
    expect(Dir.children(@root)).to be_empty
  end

  it 'selects immutable exact bytes once while preserving bound code and receipts' do
    receipt = File.join(@root, 'candidate-original.json')
    bytes = Legion::JSON.dump({ activated: false, verified: false, status: 'proposed' })
    File.write(receipt, bytes)
    old_method = Legion::Extensions::MindGrowth::Helpers::CanaryPractice.instance_method(:offered_members).source_location
    first = adopter.select(verification_id: verification_id)
    before = Dir.children(File.dirname(first[:selected_manifest_path])).sort
    second = adopter.select(verification_id: verification_id)
    expect(first).to include(status: :selected, parent_generation_id: nil, rollback_target: nil)
    expect(first[:worker_store_path]).to eq(@root)
    expect(Legion::JSON.load(File.read(first[:selection_path]))[:selection_id]).to eq(first[:selection_id])
    expect(second).to include(first.except(:status).merge(status: :already_selected))
    expect(Dir.children(File.dirname(first[:selected_manifest_path])).sort).to eq(before)
    expect(File.read(receipt)).to eq(bytes)
    expect(File.read(baseline_path)).to eq(original)
    expect(Legion::Extensions::MindGrowth::Helpers::CanaryPractice.instance_method(:offered_members).source_location).to eq(old_method)
    expect { adopter.load_selected }.to raise_error(SecurityError, /already bound/)
  end

  it 'reports the durable selection separately from the cold process binding' do
    expect(adopter.pending_selection).to include(success: true, status: :baseline, generation_id: nil, reference: nil)

    selected = adopter.select(verification_id: verification_id)
    pending = adopter.pending_selection
    expect(pending).to include(success: true, status: :restart_required,
                               generation_id: selected[:generation_id], verification_id: verification_id, reference: nil)
    expect(Legion::Extensions::MindGrowth::Helpers::CanaryPractice.instance_method(:offered_members).source_location.first)
      .to eq(baseline_path)
  end

  it 'holds an unknown selection version and preserves its exact bytes instead of reading it as legacy' do
    selected = adopter.select(verification_id: verification_id)
    pointer_path = selected.fetch(:selection_path)
    pointer = Legion::JSON.load(File.binread(pointer_path)).merge(schema_version: 99)
    pointer[:selection_id] = checksum(pointer.except(:selection_id))
    bytes = Legion::JSON.dump(pointer)
    File.binwrite(pointer_path, bytes)

    expect(adopter.pending_selection).to include(success: false, status: :held, reason: :adoption_rejected)
    expect(File.binread(pointer_path)).to eq(bytes)
    expect(File.read(baseline_path)).to eq(original)
  end

  it 'loads a fresh worker, survives restart and reverses after rollback' do
    before = invoke
    choices = %w[letters lines segments words]
    expect(before).to include(loaded: false, status: 'baseline', members: choices)
    selected = adopter.select(verification_id: verification_id)
    first = invoke
    restarted = invoke
    [before, first, restarted].each do |worker|
      expect(worker[:load_events].group_by { |row| row[:owner] }.transform_values(&:size)).to eq(
        'Legion::Extensions::MindGrowth::Helpers::CanaryPractice'   => 1,
        'Legion::Extensions::MindGrowth::Helpers::RevisionFeedback' => 1
      )
      expect(worker[:feedback_path]).to eq(File.join(File.dirname(baseline_path), 'revision_feedback.rb'))
      expect(worker[:feedback_sha256]).to eq(Digest::SHA256.file(worker[:feedback_path]).hexdigest)
    end
    expect(first).to include(loaded: true, status: 'loaded', generation_id: selected[:generation_id], members: choices.reverse,
                             method_sha256: Digest::SHA256.hexdigest(candidate), selection_id: selected[:selection_id], worker_store_path: @root)
    expect(first[:method_path]).to eq(first[:loaded_path])
    expect(restarted.except(:pid)).to eq(first.except(:pid))
    expect(invoke(probe_scope: { source: 'operator', objective: 'A distinct next task.' })).to include(
      loaded: true, generation_id: selected[:generation_id], members: choices.reverse
    )
    expect([before[:pid], first[:pid], restarted[:pid]].uniq.size).to eq(3)
    expect(invoke(worker_id: 'baseline')).to include(loaded: false, members: choices)
    expect(adopter.rollback(expected_generation_id: selected[:generation_id])).to include(status: :rolled_back, generation_id: nil)
    expect(invoke).to include(loaded: false, status: 'baseline', members: choices,
                              method_sha256: Digest::SHA256.hexdigest(original))
    expect(File.read(baseline_path)).to eq(original)
    expect(File.file?(selected[:selected_manifest_path])).to be(true)
  end

  it 'retains baseline startup when promotion is interrupted' do
    allow(File).to receive(:rename).and_raise(Errno::EIO)
    expect { adopter.select(verification_id: verification_id) }.to raise_error(Errno::EIO)
    expect(invoke).to include(loaded: false, status: 'baseline', members: %w[letters lines segments words])
    expect(Dir.glob(File.join(@root, 'local-adoption/successor/generation-*.json')).size).to eq(1)
  end

  it 'guards scheduled rollback by its expected generation and keeps duplicate delivery inert' do
    selected = adopter.select(verification_id: verification_id)
    directory = File.dirname(selected[:selected_manifest_path])
    pointer = File.join(directory, 'selected.json')
    before = File.read(pointer)
    expect(adopter.rollback).to include(success: false, status: :held)
    expect(adopter.rollback(expected_generation_id: 'e' * 64)).to include(success: false, status: :held)
    expect(File.read(pointer)).to eq(before)

    rolled_back = adopter.rollback(expected_generation_id: selected[:generation_id], generation_id: 'e' * 64, target: 'e' * 64)
    expect(rolled_back).to include(success: true, status: :rolled_back, generation_id: nil, rolled_back_from: selected[:generation_id])
    before = File.read(pointer)
    files = Dir.children(directory).sort
    expect(adopter.rollback(expected_generation_id: selected[:generation_id])).to include(
      success: true, status: :already_rolled_back, generation_id: nil, rolled_back_from: selected[:generation_id]
    )
    expect(File.read(pointer)).to eq(before)
    expect(Dir.children(directory).sort).to eq(files)
  end

  it 'holds missing approval, regressions and stale source bindings before selection' do
    record[:approved] = false
    expect(adopter.select(verification_id: verification_id)).to include(success: false, status: :held)
    record[:approved] = true
    record[:qualified] = false
    expect(adopter.select(verification_id: verification_id)).to include(success: false, status: :held)
    record[:qualified] = true
    record[:binding][:source_digests][target] = 'f' * 64
    expect(adopter.select(verification_id: verification_id)).to include(success: false, status: :held)
    expect(Dir.children(@root)).to be_empty
  end

  it 'uses an earned identity only inside the preapproved generated scope' do
    record[:classification] = 'generated'
    policy.replace(enabled: true, worker_id: 'successor', mode: 'verified_scope', scope_sha256: 'c' * 64, verification_id: nil)
    request = { mode: 'generated', scope_sha256: 'c' * 64 }
    Legion::Settings.with_overlay(extensions: { mind_growth: { local_adoption: policy, local_verification: { request: request } } }) do
      expect(adopter.select(verification_id: verification_id)).to include(success: true, status: :selected, verification_id: verification_id)
    end
    record[:binding][:request][:scope_sha256] = 'd' * 64
    Legion::Settings.with_overlay(extensions: { mind_growth: { local_adoption: policy, local_verification: { request: request } } }) do
      expect(adopter.select(verification_id: verification_id)).to include(success: false, status: :held)
    end
  end

  it 'requires authenticated repair lineage in the enrolled scope rather than a model-generated label' do
    record[:classification] = 'model_generated_repair'
    record[:binding][:admission] = { generation_id: 'd' * 64, artifact_sha256: 'e' * 64,
                                     parent: { kind: 'verification', id: 'f' * 64 } }
    record[:binding][:source_snapshot] = { source_digests: { target => Digest::SHA256.hexdigest(original), feedback_target => feedback_sha256 } }
    expect(adopter.select(verification_id: verification_id)).to include(success: false, status: :held)

    enrolled = { enabled: true, worker_id: 'successor', mode: 'verified_scope', scope_sha256: 'c' * 64, verification_id: nil }
    Legion::Settings.with_overlay(extensions: { mind_growth: { local_adoption: enrolled } }) do
      record[:binding][:admission][:parent][:kind] = 'supplied'
      expect(adopter.select(verification_id: verification_id)).to include(success: false, status: :held)
      record[:binding][:admission][:parent][:kind] = 'evaluation'
      selected = adopter.select(verification_id: verification_id)
      expect(selected).to include(success: true, status: :selected, producer_generation_id: 'd' * 64,
                                  producer_parent: { kind: 'evaluation', id: 'f' * 64 }, producer_artifact_sha256: 'e' * 64)
      manifest = Legion::JSON.load(File.read(selected[:selected_manifest_path]))
      expect(manifest[:provenance]).to eq(record[:binding][:admission].merge(classification: 'model_generated_repair'))
      expect(manifest[:readonly_digests].transform_keys(&:to_s)).to eq(feedback_target => feedback_sha256)
      first = invoke(adoption_policy: enrolled)
      restarted = invoke(adoption_policy: enrolled)
      expect(first).to include(loaded: true, generation_id: selected[:generation_id], producer_generation_id: 'd' * 64,
                               producer_parent: { kind: 'evaluation', id: 'f' * 64 }, producer_artifact_sha256: 'e' * 64)
      sources = first[:loaded_sources].transform_keys(&:to_s)
      expect(sources.fetch(target)).to include(path: first[:loaded_path], sha256: Digest::SHA256.hexdigest(candidate), method: 'location_input')
      expect(sources.fetch(feedback_target)).to include(path: feedback_path, sha256: feedback_sha256, method: 'feedback_input')
      expect(restarted.except(:pid)).to eq(first.except(:pid))
      expect(restarted[:pid]).not_to eq(first[:pid])
    end
  end

  it 'rejects missing, expanded or changed readonly authority before selection, cold load and rollback' do
    record[:classification] = 'model_generated_repair'
    record[:binding][:admission] = { generation_id: 'd' * 64, artifact_sha256: 'e' * 64,
                                     parent: { kind: 'evaluation', id: 'f' * 64 } }
    enrolled = { enabled: true, worker_id: 'successor', mode: 'verified_scope', scope_sha256: 'c' * 64, verification_id: nil }
    Legion::Settings.with_overlay(extensions: { mind_growth: { local_adoption: enrolled } }) do
      expect(adopter.select(verification_id: verification_id)).to include(success: false, status: :held)
      declared = { target => Digest::SHA256.hexdigest(original), feedback_target => feedback_sha256 }
      record[:binding][:source_snapshot] = { source_digests: declared.merge('lib/unrelated.rb' => 'f' * 64) }
      expect(adopter.select(verification_id: verification_id)).to include(success: false, status: :held)
      record[:binding][:source_snapshot][:source_digests] = declared
      selected = adopter.select(verification_id: verification_id)
      expect(selected).to include(success: true, status: :selected)
      pointer = File.read(selected[:selection_path])
      declared[feedback_target] = 'f' * 64
      expect { adopter.load_selected }.to raise_error(SecurityError, /readonly feedback dependency changed/)
      expect(adopter.rollback(expected_generation_id: selected[:generation_id])).to include(success: false, status: :held)
      expect(File.read(selected[:selection_path])).to eq(pointer)
    end
  end

  it 'refuses corrupted selected bytes without replacing the durable pointer' do
    selected = adopter.select(verification_id: verification_id)
    source = File.join(File.dirname(selected[:selected_manifest_path]), "generation-#{selected[:generation_id]}.rb")
    pointer = File.join(File.dirname(source), 'selected.json')
    before = File.read(pointer)
    File.chmod(0o600, source)
    File.write(source, "#{candidate}\n# altered\n")
    expect { adopter.load_selected }.to raise_error(SecurityError, /generation/)
    expect(File.read(pointer)).to eq(before)
  end
  it 'keeps compatible assisted manifests readable without adding provenance to their bytes' do
    selected = adopter.select(verification_id: verification_id)
    directory = File.dirname(selected[:selected_manifest_path])
    legacy = Legion::JSON.load(File.read(selected[:selected_manifest_path])).except(:provenance, :generation_id)
    legacy[:generation_id] = checksum(legacy)
    bytes = Legion::JSON.dump(legacy)
    manifest = File.join(directory, "generation-#{legacy[:generation_id]}.json")
    File.write(manifest, bytes)
    File.write(File.join(directory, "generation-#{legacy[:generation_id]}.rb"), candidate)
    pointer_path = File.join(directory, 'selected.json')
    pointer = Legion::JSON.load(File.read(pointer_path)).except(:selection_id)
    pointer[:generation_id] = legacy[:generation_id]
    pointer[:manifest_sha256] = Digest::SHA256.hexdigest(bytes)
    pointer[:selection_id] = checksum(pointer)
    File.write(pointer_path, Legion::JSON.dump(pointer))
    expect(invoke).to include(loaded: true, generation_id: legacy[:generation_id], members: %w[words segments lines letters])
    expect(File.read(manifest)).to eq(bytes)
  end
  it 'loads the default practice without probing adoption when the extension is disabled' do
    profile = File.join(@root, 'disabled.json')
    File.write(profile, Legion::JSON.dump({ extensions: { mind_growth: { enabled: false } } }))
    script = <<~'RUBY'
      require 'digest/sha2'
      require 'legion/settings'
      Legion::Settings.load(config_file: ARGV.fetch(0))
      require 'legion/extensions/mind_growth/helpers/canary'
      path = Legion::Extensions::MindGrowth::Helpers::CanaryPractice.instance_method(:offered_members).source_location.first
      puts "CANARY_SOURCE=#{Digest::SHA256.file(path).hexdigest}"
    RUBY
    output, error, status = Open3.capture3({ 'LEGION_DNS_BOOTSTRAP' => 'false' }, RbConfig.ruby, '-Ilib', '-e', script, profile)
    expect(status).to be_success, error
    expect(output).to include("CANARY_SOURCE=#{Digest::SHA256.file(baseline_path).hexdigest}")
  end
end
