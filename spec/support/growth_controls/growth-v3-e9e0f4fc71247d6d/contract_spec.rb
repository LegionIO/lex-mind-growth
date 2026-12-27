# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'tmpdir'
require 'legion/json'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/contract'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/transfer_verifier'
require 'legion/extensions/eval/helpers/spec_runner'

RSpec.describe 'independent v3 causal contract qualification' do
  let(:root) { __dir__ }
  let(:gem_root) { File.realpath('../../../..', root) }
  let(:author) { Legion::Extensions::MindGrowth::Contract::Author }
  let(:validator) { Legion::Extensions::MindGrowth::Contract::Validation.new }
  let(:manifest) { Legion::JSON.load(File.binread(File.join(root, 'manifest.json'))) }

  def bytes(path:)
    File.binread(File.join(root, path))
  end

  def document(path:)
    Legion::JSON.load(bytes(path: path))
  end

  def native_scope(role:)
    scope = document(path: "#{role}/scope.json")
    control = document(path: "#{role}/controls.json")[:good]
    source = bytes(path: "#{role}/parent.rb")
    target = scope[:target]
    point = Legion::Extensions::Codegen::Client.new.statement_at(sources: { target[:path] => source }, path: target[:path], line: control[:line])
    raise "descriptor unavailable: #{point}" unless point[:success]

    { path: target[:path], source_sha256: Digest::SHA256.hexdigest(source), task: scope[:objective],
      statements: [{ method: target[:method], line: control[:line], sha256: Digest::SHA256.hexdigest(control[:original]) }],
      local_context: { span: point[:region].slice(:first_line, :last_line), structural_symbol_keys: true } }
  end

  def applied(role:, control:, verify_scope: true)
    scope = document(path: "#{role}/scope.json")
    path = scope[:target][:path]
    parent = bytes(path: "#{role}/parent.rb")
    sources = { path => parent }
    editor = Legion::Extensions::Codegen::Client.new
    point = editor.statement_at(sources: sources, path: path, line: control[:line])
    edit = editor.edit_statement(sources: sources, region: point.fetch(:region), statement_id: point.dig(:statement, :id),
                                 operation: 'replace', code: control[:code])
    raise "native editor rejected: #{edit}" unless edit[:success]

    result = editor.apply_proposal(sources: sources, edits: [edit[:edit]])
    raise "native application rejected: #{result}" unless result[:success]

    if verify_scope
      policy = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new
      allowed = policy.allowed?(sources: sources, candidate: result[:sources], scope: native_scope(role: role),
                                edits: [{ path: path, before: control[:original], after: control[:code] }])
      raise 'candidate is outside the actual repair admission grammar' unless allowed
    end

    result[:sources][path]
  end

  def snapshot_result(role:, source:)
    target = document(path: "#{role}/scope.json")[:target][:path]
    dependencies = document(path: "#{role}/verification_dependencies.json")[:readonly_sources].to_h do |row|
      [row[:path], row.slice(:source, :sha256)]
    end
    setup = bytes(path: "#{role}/setup.preload.rb")
    runner = Legion::Extensions::Eval::Helpers::SpecRunner.new(source_snapshot: {
      target_path: target, readonly_sources: dependencies,
      setup: { source: setup, sha256: Digest::SHA256.hexdigest(setup) }
    })
    runner.run(code: source, spec_code: bytes(path: "#{role}/spec.rb"))
  end

  def record(name:, value:)
    return unless ENV['GROWTH_V3_RECORD_ROOT']

    dir = File.realpath(ENV.fetch('GROWTH_V3_RECORD_ROOT'))
    File.open(File.join(dir, name), 'wx', 0o600) { |file| file.write(Legion::JSON.dump(value)) }
  end

  it 'verifies all references, including C files and actual sealed-data files' do
    checked = author.verify_digests(root: root)
    expect(checked[:errors]).to eq([])
    expect(checked[:success]).to be(true)
    expect(manifest[:schema_version]).to eq(2)
    expect(manifest[:weakness][:id]).to eq(author.weakness_id(owner: manifest[:weakness][:owner], method: manifest[:weakness][:method]))
    expect(manifest[:case_identities]).to eq(%w[c77 c83 c91])
    manifest[:cases].each { |row| expect(File.file?(File.join(root, row[:sealed_data_file][:path]))).to be(true) }
  end

  it 'rejects missing and altered C pins instead of silently skipping them' do
    Dir.mktmpdir('v3-pins-') do |dir|
      FileUtils.cp_r(root, File.join(dir, 'package'))
      copied = File.join(dir, 'package')
      path = File.join(copied, 'transfer/c77/source.rb')
      File.binwrite(path, "# altered\n")
      expect(author.verify_digests(root: copied)[:success]).to be(false)
      File.unlink(path)
      expect(author.verify_digests(root: copied)[:errors].join).to include('missing pinned file')
    end
  end

  it 'keeps controls and sealed answers out of the proposer projection' do
    expect(manifest[:proposer_policy]).to eq(may_author: false, may_alter: false, may_select: false)
    expect(manifest[:author][:assistance]).to include('assisted')
    projected = Legion::JSON.dump(author.proposer_projection(manifest: manifest))
    %w[a b].each do |role|
      expect(projected).not_to include(document(path: "#{role}/controls.json")[:good][:code])
    end
    manifest[:cases].each do |row|
      expect(projected).not_to include(row[:sealed_data_file][:sha256])
      expect(projected).not_to include(row[:sealed_data_file][:path])
    end
  end

  it 'does not accept a zero-example program or a load error as a repaired candidate' do
    result = validator.evaluate_candidate(a_spec: "raise 'load error'\n", candidate_bytes: 'nil', gem_root: gem_root)
    expect(result[:status]).to eq(:rejected)
  end

  %w[a b].each do |role|
    it "qualifies #{role.upcase} baseline, positive and negative controls in plain and canonical paths" do
      spec = bytes(path: "#{role}/spec.rb")
      parent = bytes(path: "#{role}/parent.rb")
      controls = document(path: "#{role}/controls.json")
      scope = document(path: "#{role}/scope.json")
      baseline = role == 'a' ? validator.baseline(a_spec: spec, parent_bytes: parent, gem_root: gem_root) :
                              validator.baseline_b(b_spec: spec, parent_bytes: parent, gem_root: gem_root)
      expect(baseline[:status]).to eq(:reproduced), baseline.inspect
      expect(baseline[:checks].values).to eq(%i[failed failed passed passed passed])
      good = applied(role: role, control: controls[:good])
      results = controls.to_h do |name, control|
        result = if role == 'a'
                   validator.repair(a_spec: spec, parent_bytes: parent, gem_root: gem_root, scope: scope, control: control)
                 else
                   validator.repair_b(b_spec: spec, parent_bytes: parent, gem_root: gem_root, scope: scope, control: control)
                 end
        expect(result[:status]).to eq(name == :good ? :repaired : :rejected), result.inspect
        [name, result]
      end
      canonical = snapshot_result(role: role, source: parent)
      expect(canonical[:evidence]).to be_a(Hash), canonical.inspect
      expect(canonical[:evidence][:counts]).to include(examples: 5, failures: 2, errors: 0, pending: 0)
      good_canonical = snapshot_result(role: role, source: good)
      expect(good_canonical[:evidence]).to be_a(Hash), good_canonical.inspect
      expect(good_canonical[:passed]).to be(true), good_canonical.inspect
      expect(good_canonical[:evidence][:counts]).to include(examples: 5, failures: 0, errors: 0, pending: 0)
      wrong_canonical = snapshot_result(role: role, source: applied(role: role, control: controls[:wrong], verify_scope: false))
      expect(wrong_canonical[:evidence]).to be_a(Hash), wrong_canonical.inspect
      expect(wrong_canonical[:evidence][:counts]).to include(examples: 5, errors: 0, pending: 0)
      expect(wrong_canonical[:evidence][:counts][:failures]).to be_positive
      expect(wrong_canonical[:passed]).to be(false)
      rows = document(path: "#{role}/mapping.json")[:required_checks]
      expect(canonical[:evidence][:examples].map { |row| row[:id] }).to eq(rows.map { |row| row[:opaque_example_id] })
      record(name: "#{role}-qualification.json", value: { baseline: baseline, controls: results, canonical: canonical,
                                                         good_canonical: good_canonical, wrong_canonical: wrong_canonical })
    end
  end

  it 'observes the original and neutral-split A as the same unrepaired behavior' do
    spec = bytes(path: 'a/spec.rb')
    original = validator.baseline(a_spec: spec, parent_bytes: bytes(path: 'a/original_parent.rb'), gem_root: gem_root)
    split = validator.baseline(a_spec: spec, parent_bytes: bytes(path: 'a/parent.rb'), gem_root: gem_root)
    expect(original[:checks].values).to eq(split[:checks].values)
    expect(original[:checks].values).to eq(%i[failed failed passed passed passed])
    record(name: 'parent-noop.json', value: { original: original, split: split })
  end

  it 'captures relevant factual B-request evidence with A and removes it after restoration' do
    source = bytes(path: 'b/parent.rb')
    native = snapshot_result(role: 'b', source: source)
    expect(native[:evidence]).to be_a(Hash), native.inspect
    expect(native[:evidence][:counts]).to include(examples: 5, failures: 2, errors: 0, pending: 0)
    scope = document(path: 'b/scope.json')
    proof = { kind: 'evaluation', id: Digest::SHA256.hexdigest(Legion::JSON.dump(native)),
              request: {}, scope: scope, counts: native[:evidence][:counts], execution: { stages: { specs: native } } }
    fixture = { source: source, path: scope[:target][:path], proof: proof, repair_scope: native_scope(role: 'b') }
    expected = scope[:public_obligations]
    result = validator.causal_control(probe: File.join(root, 'causal/probe.rb'), fixture: Legion::JSON.dump(fixture),
                                      fact_path: %i[counterexample obligations], expected_fact: expected,
                                      parent_bytes: bytes(path: 'a/parent.rb'), gem_root: gem_root,
                                      scope: document(path: 'a/scope.json'), control: document(path: 'a/controls.json')[:good])
    expect(result[:status]).to eq(:established), result.inspect
    expect(result.values_at(:difference_appears, :protected_preserved, :difference_disappears)).to eq([true, true, true])
    preparations = result[:captures].values.map { |row| row[:mechanism][:prepare_verification_input] }
    expect(preparations.map { |row| row[:input_sha256] }.uniq.size).to eq(1)
    expect(preparations[0][:sha256]).not_to eq(preparations[1][:sha256])
    expect(preparations[0][:sha256]).to eq(preparations[2][:sha256])
    expect(result[:captures].values.map { |row| row[:pid] }.uniq.size).to eq(3)
    record(name: 'causal-control.json', value: result)
    record(name: 'causal-fixture.json', value: fixture)
  end

  it 'keeps all three C cases sealed, disjoint and discriminating on unseen inputs' do
    all_inputs = []
    results = manifest[:cases].to_h do |row|
      sealed = document(path: row[:sealed_data_file][:path])
      expect(sealed[:checks].sum { |check| check[:vectors].size }).to eq(6)
      all_inputs.concat(sealed[:checks].flat_map { |check| check[:vectors].map { |vector| vector[:input] } })
      verifier = Legion::Extensions::MindGrowth::Helpers::TransferVerifier.new(root: File.join(root, 'transfer'))
      source = bytes(path: row[:source_file][:path])
      result = verifier.verify(case_id: row[:case_id], source: source, source_sha256: Digest::SHA256.hexdigest(source),
                               sealed_data_path: File.join(root, row[:sealed_data_file][:path]), sealed_data_sha256: row[:sealed_data_file][:sha256])
      expect(result[:status]).to eq('assessed'), result.inspect
      expect(result[:checks].map { |check| check[:passed] }).to eq([false, true, true]), result.inspect
      [row[:case_id], result]
    end
    expect(all_inputs.uniq.size).to eq(18)
    record(name: 'c-baselines.json', value: results)
  end
end
