# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'tmpdir'
require 'legion/json'
require 'legion/extensions/codegen'
require 'legion/extensions/mind_growth/contract'
require 'legion/extensions/mind_growth/contract/preparation_validation'
require 'legion/extensions/mind_growth/helpers/approved_source_set'
require 'legion/extensions/mind_growth/helpers/candidate_repair_scope'
require 'legion/extensions/eval/helpers/spec_runner'

# Opaque IDs and public obligations from the v3 package, used to build the
# preparation section's expected check coverage and causal expected_fact.
module PreparationValidationFixtures
  A_FAILED = %w[
    4a97d4ddc35cd86ea43c3d55df158c633cdaa27a633100a2a8610cd131428c0a
    7c2b7583c92c4e722f15873a354dfa280c556da55be4d552c356918461eb4540
  ].freeze

  A_RETAINED = %w[
    f251f139127faa870c73f4a10dbba1d72d1c6422237e493391925888afa74c9f
    114a624b31c08e7e359dc4474911fe70c1f5198bff6d267f810dc2a076fb88c4
    951037d501ab97baed474734287e493902b87e6c7c2b487d91e25eba4afbca99
  ].freeze

  B_FAILED = %w[
    fd8d95191cc7682dd428cd6719fcb9d952318f7fb4cfd05daf37cc3b92941825
    a9dff43d9046af9d2294f5ec52528f44b106772567a7c741bbf0299640cde5b6
  ].freeze

  B_RETAINED = %w[
    b089a1716484e90e65d6ab119ad7ea1e23172e367daac83d5ebc97990f44683b
    dba35b3420a0e1af5032081eeec122d9f72b85dcaf9f38d47731a0be92039af7
    32a3fd7eac098cfa94c0e7749c4c2065538e8845814cdef119f44793822bf5c8
  ].freeze

  EXPECTED_FACT = (B_FAILED + B_RETAINED).zip([
                                                'When ordinary context fits but its bound feedback envelope does not, ' \
                                                'never deliver the stripped context as a usable revision request.',
                                                'The envelope-only overflow must remain over the byte limit and leave its feedback digest unset, ' \
                                                'so admission holds it.',
                                                'Fitting feedback preserves the counterexample and successful digest handoff without mutating inputs.',
                                                'Unbound ordinary context is unchanged byte-for-byte.',
                                                'When ordinary context itself is already too large, preserve the original fallback and unset digest; ' \
                                                'preserve measured-interface overflow behavior.'
                                              ]).to_h.freeze
end

RSpec.describe Legion::Extensions::MindGrowth::Contract::PreparationValidation do
  let(:fixtures) { PreparationValidationFixtures }

  let(:v3_root) { File.join(gem_root, 'spec/support/growth_controls/growth-v3-e9e0f4fc71247d6d') }
  let(:gem_root) { File.realpath(File.expand_path('../../../../..', __dir__)) }
  let(:subject) { described_class.new }

  # ── Package helpers ─────────────────────────────────────────────

  def bytes(path:)
    File.binread(File.join(v3_root, path))
  end

  def document(path:)
    Legion::JSON.load(bytes(path: path))
  end

  def snapshot_result(role:, source:)
    target = document(path: "#{role}/scope.json")[:target][:path]
    deps = document(path: "#{role}/verification_dependencies.json")[:readonly_sources].to_h do |row|
      [row[:path], row.slice(:source, :sha256)]
    end
    setup = bytes(path: "#{role}/setup.preload.rb")
    runner = Legion::Extensions::Eval::Helpers::SpecRunner.new(source_snapshot: {
                                                                 target_path: target, readonly_sources: deps,
      setup: { source: setup, sha256: Digest::SHA256.hexdigest(setup) }
                                                               })
    runner.run(code: source, spec_code: bytes(path: "#{role}/spec.rb"))
  end

  def native_scope(role:)
    scope = document(path: "#{role}/scope.json")
    control = document(path: "#{role}/controls.json")[:good]
    source = bytes(path: "#{role}/parent.rb")
    target = scope[:target]
    point = Legion::Extensions::Codegen::Client.new.statement_at(
      sources: { target[:path] => source }, path: target[:path], line: control[:line]
    )
    raise "descriptor unavailable: #{point}" unless point[:success]

    { path: target[:path], source_sha256: Digest::SHA256.hexdigest(source),
      task: scope[:objective],
      statements: [{ method: target[:method], line: control[:line],
                     sha256: Digest::SHA256.hexdigest(control[:original]) }],
      local_context: { span:                   point[:region].slice(:first_line, :last_line),
                       structural_symbol_keys: true } }
  end

  def build_causal_fixture
    source = bytes(path: 'b/parent.rb')
    native = snapshot_result(role: 'b', source: source)
    raise "B baseline evaluation failed: #{native}" unless native[:evidence].is_a?(Hash)

    scope = document(path: 'b/scope.json')
    proof = { kind: 'evaluation',
              id: Digest::SHA256.hexdigest(Legion::JSON.dump(native)),
              request: {}, scope: scope, counts: native[:evidence][:counts],
              execution: { stages: { specs: native } } }
    { source: source, path: scope[:target][:path], proof: proof,
      repair_scope: native_scope(role: 'b') }
  end

  def preparation_section(fixture_path:, fixture_sha256:, overrides: {})
    manifest = document(path: 'manifest.json')
    base = {
      schema_version: 1, template_id: 'test-preparation-template',
      expected: {
        context:  { failed: fixtures::A_FAILED.dup, retained: fixtures::A_RETAINED.dup },
        feedback: { failed: fixtures::B_FAILED.dup, retained: fixtures::B_RETAINED.dup }
      },
      grounding: [
        { path: 'a/parent.rb', sha256: manifest.dig(:context, :parent_file, :sha256) },
        { path: 'b/parent.rb', sha256: manifest.dig(:feedback, :parent_file, :sha256) }
      ],
      causal: {
        probe_file:    manifest.dig(:context, :causal_probe_file),
        fixture_file:  { path: fixture_path, sha256: fixture_sha256 },
        fact_path:     %w[counterexample obligations],
        expected_fact: fixtures::EXPECTED_FACT.dup
      }
    }
    deep_merge(base, overrides)
  end

  def deep_merge(base, overlay)
    base.merge(overlay) do |_key, old, fresh|
      old.is_a?(Hash) && fresh.is_a?(Hash) ? deep_merge(old, fresh) : fresh
    end
  end

  def build_prepared_package(preparation_overrides: {}, manifest_overrides: {})
    dir = Dir.mktmpdir('prep-validation-')
    FileUtils.cp_r("#{v3_root}/.", dir)

    fixture = build_causal_fixture
    fixture_rel = 'causal/fixture.json'
    File.binwrite(File.join(dir, fixture_rel), Legion::JSON.dump(fixture))
    fixture_sha = Digest::SHA256.file(File.join(dir, fixture_rel)).hexdigest

    manifest = Legion::JSON.load(File.binread(File.join(dir, 'manifest.json')))
    manifest[:preparation] = preparation_section(
      fixture_path: fixture_rel, fixture_sha256: fixture_sha,
      overrides: preparation_overrides
    )
    manifest_overrides.each { |k, v| manifest[k] = v }
    File.binwrite(File.join(dir, 'manifest.json'), "#{Legion::JSON.dump(manifest)}\n")

    sealed = Legion::Extensions::MindGrowth::Contract::Author.seal_manifest(root: dir)
    contract = build_contract_descriptor(dir: dir, sealed: sealed)
    [dir, contract]
  end

  def build_light_package(preparation_overrides: {}, manifest_overrides: {})
    dir = Dir.mktmpdir('prep-validation-light-')
    FileUtils.cp_r("#{v3_root}/.", dir)

    fixture_rel = 'causal/fixture.json'
    File.binwrite(File.join(dir, fixture_rel), '{}')
    fixture_sha = Digest::SHA256.file(File.join(dir, fixture_rel)).hexdigest

    manifest = Legion::JSON.load(File.binread(File.join(dir, 'manifest.json')))
    manifest[:preparation] = preparation_section(
      fixture_path: fixture_rel, fixture_sha256: fixture_sha,
      overrides: preparation_overrides
    )
    manifest_overrides.each { |k, v| manifest[k] = v }
    File.binwrite(File.join(dir, 'manifest.json'), "#{Legion::JSON.dump(manifest)}\n")

    sealed = Legion::Extensions::MindGrowth::Contract::Author.seal_manifest(root: dir)
    contract = build_contract_descriptor(dir: dir, sealed: sealed)
    [dir, contract]
  end

  def build_contract_descriptor(dir:, sealed:)
    { package_path: dir, manifest_path: File.join(dir, 'manifest.json'),
      manifest: sealed, feature_set: sealed[:feature_set],
      weakness: sealed[:weakness], weakness_id: sealed[:weakness][:id],
      gem_root: gem_root, route: sealed[:route], limits: sealed[:limits],
      role: 'context' }
  end

  # ── Happy path ────────────────────────────────────────────────────

  describe 'valid native prepared contract' do
    it 'accepts a complete v3-based prepared package with correct expectations' do
      dir, contract = build_prepared_package
      begin
        result = subject.validate(contract: contract)
        expect(result[:success]).to be(true), "validation failed: #{result}"

        v = result[:validation]
        expect(v[:context][:baseline][:status]).to eq(:reproduced)
        expect(v[:context][:known_good_control][:status]).to eq(:repaired)
        expect(v[:context][:wrong_control][:status]).to eq(:rejected)
        expect(v[:context][:wrong_control][:example_count]).to eq(5)
        expect(v[:feedback][:baseline][:status]).to eq(:reproduced)
        expect(v[:feedback][:known_good_control][:status]).to eq(:repaired)
        expect(v[:feedback][:wrong_control][:status]).to eq(:rejected)
        expect(v[:feedback][:wrong_control][:example_count]).to eq(5)
        expect(v[:causal][:status]).to eq(:established)
        expect(v[:causal][:difference_appears]).to be(true)
        expect(v[:causal][:protected_preserved]).to be(true)
        expect(v[:causal][:difference_disappears]).to be(true)
        expect(v[:c_cases][:count]).to eq(3)
        expect(v[:c_cases][:case_ids]).to eq(%w[c77 c83 c91])
        expect(v[:pins][:verified]).to be(true)
        expect(v[:grounding][:grounding_count]).to eq(2)
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  # ── Pre-admission ─────────────────────────────────────────────────

  describe 'pre-admission control rejection' do
    it 'rejects a no-op control whose code equals original' do
      dir, contract = build_light_package
      begin
        controls = document(path: 'a/controls.json')
        controls[:good][:code] = controls[:good][:original]
        File.binwrite(File.join(dir, 'a/controls.json'), Legion::JSON.dump(controls))
        contract[:manifest] = Legion::Extensions::MindGrowth::Contract::Author.seal_manifest(root: dir)

        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:context_known_good_noop)
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it 'rejects a control with a Ruby syntax error' do
      dir, contract = build_light_package
      begin
        controls = document(path: 'a/controls.json')
        controls[:good][:code] = 'def foo(; end'
        File.binwrite(File.join(dir, 'a/controls.json'), Legion::JSON.dump(controls))
        contract[:manifest] = Legion::Extensions::MindGrowth::Contract::Author.seal_manifest(root: dir)

        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:context_known_good_syntax_error)
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it 'rejects a control with empty code' do
      dir, contract = build_light_package
      begin
        controls = document(path: 'a/controls.json')
        controls[:good][:code] = '   '
        File.binwrite(File.join(dir, 'a/controls.json'), Legion::JSON.dump(controls))
        contract[:manifest] = Legion::Extensions::MindGrowth::Contract::Author.seal_manifest(root: dir)

        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:context_known_good_empty)
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  # ── False fault ───────────────────────────────────────────────────

  describe 'false fault rejection' do
    it 'rejects a spec whose failures are setup errors, not behavioral assertions' do
      dir, contract = build_light_package
      begin
        bad_spec = <<~RUBY
          require 'rspec'
          RSpec.describe 'governance_stats' do
            it('a01') { raise LoadError, 'simulated setup crash' }
            it('a02') { raise LoadError, 'simulated setup crash' }
            it('a03') { expect(true).to be(true) }
            it('a04') { expect(true).to be(true) }
            it('a05') { expect(true).to be(true) }
          end
        RUBY
        File.binwrite(File.join(dir, 'a/spec.rb'), bad_spec)
        contract[:manifest] = Legion::Extensions::MindGrowth::Contract::Author.seal_manifest(root: dir)

        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason].to_s).to satisfy('reject non-behavioral failure') { |r|
          r.include?('non_behavioral') || r.include?('baseline')
        }
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  # ── Pin verification ──────────────────────────────────────────────

  describe 'pin verification' do
    it 'rejects a missing pinned file' do
      dir, contract = build_light_package
      begin
        File.unlink(File.join(dir, 'transfer/c77/source.rb'))
        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:pin_verification_failed)
        expect(result[:diagnostics]).to include('missing pinned file')
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it 'rejects a mismatched digest' do
      dir, contract = build_light_package
      begin
        File.binwrite(File.join(dir, 'transfer/c83/source.rb'), '# altered')
        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:pin_verification_failed)
        expect(result[:diagnostics]).to include('digest mismatch')
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it 'rejects path traversal in a pinned entry' do
      dir, contract = build_light_package
      begin
        manifest = contract[:manifest]
        manifest[:context][:spec_file][:path] = '../../../etc/passwd'
        File.binwrite(File.join(dir, 'manifest.json'),
                      "#{Legion::JSON.dump(manifest)}\n")

        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:pin_verification_failed)
        expect(result[:diagnostics]).to include('invalid pinned path')
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it 'rejects a symlink in a pinned path component' do
      dir, contract = build_light_package
      begin
        real_dir = File.join(dir, 'transfer/c91')
        link_dir = File.join(dir, 'transfer/sneaky')
        File.symlink(real_dir, link_dir)
        manifest = contract[:manifest]
        manifest[:cases][2][:source_file][:path] = 'transfer/sneaky/source.rb'
        File.binwrite(File.join(dir, 'manifest.json'),
                      "#{Legion::JSON.dump(manifest)}\n")

        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:pin_verification_failed)
        expect(result[:diagnostics]).to include('symlink pinned path')
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  # ── Role validation ───────────────────────────────────────────────

  describe 'role validation' do
    it 'rejects when expected failed IDs do not match actual baseline failures' do
      overrides = {
        expected: { context: { failed:   [fixtures::A_FAILED[0], fixtures::A_RETAINED[0]],
                               retained: [fixtures::A_FAILED[1], fixtures::A_RETAINED[1], fixtures::A_RETAINED[2]] } }
      }
      dir, contract = build_light_package(preparation_overrides: overrides)
      begin
        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason].to_s).to include('context_baseline')
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it 'rejects incomplete coverage where expected IDs miss a mapping entry' do
      overrides = {
        expected: { feedback: { failed: fixtures::B_FAILED.dup, retained: fixtures::B_RETAINED[0..1] } }
      }
      dir, contract = build_light_package(preparation_overrides: overrides)
      begin
        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason].to_s).to include('feedback_incomplete_coverage')
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  # ── Causal validation ─────────────────────────────────────────────

  describe 'causal validation' do
    it 'rejects when expected fact does not match (no-op difference)' do
      overrides = {
        causal: { expected_fact: { 'nonexistent_id' => 'bogus obligation' } }
      }
      dir, contract = build_prepared_package(preparation_overrides: overrides)
      begin
        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:causal_not_established)
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it 'rejects an unrelated fact_path that the intervention does not affect' do
      overrides = { causal: { fact_path: %w[nonexistent nested path] } }
      dir, contract = build_prepared_package(preparation_overrides: overrides)
      begin
        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:causal_not_established)
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  # ── C case validation ─────────────────────────────────────────────

  describe 'C case validation' do
    it 'rejects substituted sealed data (swapped between cases)' do
      dir, contract = build_light_package
      begin
        c77 = File.join(dir, 'transfer/sealed_data/c77.json')
        c83 = File.join(dir, 'transfer/sealed_data/c83.json')
        c77_bytes = File.binread(c77)
        c83_bytes = File.binread(c83)
        File.binwrite(c77, c83_bytes)
        File.binwrite(c83, c77_bytes)

        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:pin_verification_failed)
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it 'rejects a nil sealed_data_file path in a prepared package' do
      dir, contract = build_light_package
      begin
        manifest = contract[:manifest]
        manifest[:cases][0][:sealed_data_file][:path] = nil
        File.binwrite(File.join(dir, 'manifest.json'),
                      "#{Legion::JSON.dump(manifest)}\n")

        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason].to_s).to satisfy('reject nil sealed path') { |r|
          r.include?('pin') || r.include?('c_case')
        }
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  # ── Missing preparation ───────────────────────────────────────────

  describe 'missing preparation' do
    it 'rejects a contract without a preparation section' do
      checked = Legion::Extensions::MindGrowth::Contract::Author.verify_digests(root: v3_root)
      contract = build_contract_descriptor(dir: v3_root, sealed: checked[:manifest])
      result = subject.validate(contract: contract)
      expect(result[:success]).to be(false)
      expect(result[:reason]).to eq(:missing_preparation)
    end
  end

  # ── Grounding ─────────────────────────────────────────────────────

  describe 'grounding verification' do
    it 'rejects empty grounding' do
      dir, contract = build_light_package(preparation_overrides: { grounding: [] })
      begin
        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:missing_grounding)
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it 'rejects a substituted grounding digest after sealing' do
      dir, contract = build_light_package
      begin
        contract[:manifest][:preparation][:grounding][0][:sha256] = 'a' * 64
        result = subject.validate(contract: contract)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq(:pin_verification_failed)
        expect(result[:diagnostics]).to include('manifest differs from the sealed package')
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
end
