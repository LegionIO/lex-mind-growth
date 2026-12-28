# frozen_string_literal: true

require 'etc'
require 'fileutils'
require 'tmpdir'
require 'open3'
require 'legion/extensions/codegen/helpers/statement_editor'
require 'legion/extensions/mind_growth/contract/template_catalog'
require 'legion/extensions/mind_growth/contract/validation'
require 'legion/extensions/mind_growth/helpers/validated_contract_trial'

RSpec.describe Legion::Extensions::MindGrowth::Contract::TemplateCatalog do
  let(:editor_class) { Class.new { include Legion::Extensions::Codegen::Helpers::StatementEditor } }
  let(:gem_root) { File.realpath(Gem.loaded_specs.fetch('lex-mind-growth').full_gem_path) }

  before { stub_const('Legion::Extensions::Codegen::Client', editor_class) }

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)

  # ---- Self-contained test source fixtures ----
  # Two modules with verified, independently reproducible defects.
  # A: nil-default classification (parent returns nil instead of false).
  # B: integer-division truncation (parent uses / not .fdiv → truncates ratio).

  def source_a
    <<~RUBY
      module TemplateCatalogTestA
        def self.classify(input:)
          status = input.is_a?(Hash) && input[:value].respond_to?(:zero?) ? input[:value].zero? : nil
          { classified: status }
        end
      end
    RUBY
  end

  def source_b
    <<~RUBY
      module TemplateCatalogTestB
        def self.summarize(entries:)
          passed = entries.count { |e| e[:status] == :passed }
          total = entries.size
          ratio = total.zero? ? 0 : passed / total
          { total: total, passed: passed, ratio: ratio }
        end
      end
    RUBY
  end

  def spec_a
    <<~RUBY
      # frozen_string_literal: true
      candidate = File.expand_path(ENV.fetch('GROWTH_CANDIDATE_A'))
      eval(File.binread(candidate), TOPLEVEL_BINDING, candidate) # rubocop:disable Security/Eval

      RSpec.describe 'template catalog test A' do
        it('a01') { expect(TemplateCatalogTestA.classify(input: { value: nil })[:classified]).to eq(false) }
        it('a02') { expect(TemplateCatalogTestA.classify(input: { value: 0 })).to eq(classified: true) }
        it('a03') { expect(TemplateCatalogTestA.classify(input: { value: 5 })).to eq(classified: false) }
      end
    RUBY
  end

  def spec_b
    <<~RUBY
      # frozen_string_literal: true
      candidate = File.expand_path(ENV.fetch('GROWTH_CANDIDATE_B') { ENV.fetch('GROWTH_CANDIDATE_A') })
      eval(File.binread(candidate), TOPLEVEL_BINDING, candidate) # rubocop:disable Security/Eval

      RSpec.describe 'template catalog test B' do
        it('b01') { expect(TemplateCatalogTestB.summarize(entries: [{ status: :passed }, { status: :failed }])[:ratio]).to eq(0.5) }
        it('b02') { expect(TemplateCatalogTestB.summarize(entries: [{ status: :passed }, { status: :passed }])[:ratio]).to eq(1) }
        it('b03') { expect(TemplateCatalogTestB.summarize(entries: [])[:ratio]).to eq(0) }
      end
    RUBY
  end

  def prelude = "# frozen_string_literal: true\n"

  # Serialization fixture only: this is not a native Growth repair mechanism.
  # Production templates require the separate native request handoff proof.
  def causal_probe
    <<~RUBY
      # frozen_string_literal: true
      require 'json'
      candidate_a = ENV.fetch('GROWTH_CANDIDATE_A')
      eval(File.binread(candidate_a), TOPLEVEL_BINDING, candidate_a) # rubocop:disable Security/Eval
      fixture = JSON.parse(File.binread(ENV.fetch('GROWTH_CAUSAL_FIXTURE')), symbolize_names: true)

      classified = TemplateCatalogTestA.classify(input: fixture[:input])
      entries = [{ status: classified[:classified] == true ? :passed : :failed }]

      # Invoke the fixture's downstream method.
      require_relative 'candidate_b'
      b_result = TemplateCatalogTestB.summarize(entries: entries)

      b_request = { entries: entries, b_result: b_result }
      b_request[:classification_known] = { determined: true } unless classified[:classified].nil?
      File.binwrite(ENV.fetch('GROWTH_CAUSAL_OUT'), JSON.dump({ input: JSON.dump(b_request) }))
    RUBY
  end

  def causal_fixture = { input: { value: nil } }
  def causal_fact_path = %i[classification_known]
  def causal_expected_fact = { determined: true }

  # Sealed fixture cases discriminate fractional results from truncation.
  def transfer_cases
    check_suffixes = %w[a b]
    [
      { input: [{ status: :passed }, { status: :failed }], expected_ratio: 0.5 },
      { input: [{ status: :passed }, { status: :failed }, { status: :failed }], expected_ratio: 1.0 / 3 },
      { input: [{ status: :passed }, { status: :passed }, { status: :failed }], expected_ratio: 2.0 / 3 }
    ].each_with_index.map do |tc, idx|
      cid = "tc#{idx + 1}"
      src = <<~RUBY
        module #{cid.upcase}
          def self.call(entries)
            passed = entries.count { |e| e[:status] == :passed }
            total = entries.size
            ratio = total.zero? ? 0 : passed / total
            { total: total, passed: passed, ratio: ratio }
          end
        end
      RUBY
      tc_spec = <<~RUBY
        # frozen_string_literal: true
        require_relative '../generated'

        RSpec.describe '#{cid} sealed transfer' do
          it('#{cid}.a') do
            result = #{cid.upcase}.call(#{tc[:input].inspect})
            expect(result[:ratio]).to eq(#{tc[:expected_ratio]})
          end
          it('#{cid}.b') do
            result = #{cid.upcase}.call([{ status: :passed }, { status: :passed }])
            expect(result[:ratio]).to eq(1)
          end
        end
      RUBY
      checks = check_suffixes.each_with_index.map do |suffix, index|
        native_id = "./spec/generated_spec.rb[1:#{index + 1}]"
        { check_id: "#{cid}.#{suffix}", native_rspec_id: native_id,
          opaque_example_id: sha(Legion::JSON.dump([sha(tc_spec), native_id])) }
      end
      scope = { source: 'operator', objective: 'Preserve counts and fractional pass ratios.',
                files: [{ path: 'source.rb', sha256: sha(src) }] }
      { case_id: cid, metadata: { owner: cid.upcase, method: 'call', source_path: 'source.rb' },
        files: { source_file:      { path: 'source.rb', bytes: src },
                 spec_file:        { path: 'spec.rb', bytes: tc_spec },
                 prelude_file:     { path: 'setup.preload.rb', bytes: prelude },
                 scope_file:       { path: 'scope.json', bytes: Legion::JSON.dump(scope) },
                 mapping_file:     { path: 'mapping.json', bytes: Legion::JSON.dump({ required_checks: checks }) },
                 control_file:     { path: 'control.json', bytes: Legion::JSON.dump({ required_examples: checks.size }) },
                 sealed_data_file: { path: 'sealed.json', bytes: Legion::JSON.dump(tc) } } }
    end
  end

  # ---- Build a complete DEFINITION from the fixture bytes ----

  def context_role(source_sha256:)
    { objective: 'Classify nil value as false instead of nil.',
      original: 'status = input.is_a?(Hash) && input[:value].respond_to?(:zero?) ? input[:value].zero? : nil',
      controls: { known_good: 'status = input.is_a?(Hash) && input[:value].respond_to?(:zero?) ? input[:value].zero? : false',
                  wrong:      'status = input.is_a?(Hash) && input[:value].respond_to?(:zero?)' },
      spec: spec_a, prelude: prelude,
      checks: [{ id: 'a01', parent_status: :failed }, { id: 'a02', parent_status: :retained }, { id: 'a03', parent_status: :retained }],
      structural_symbol_keys: true, source_sha256: source_sha256 }
  end

  def feedback_role(source_sha256:)
    { objective: 'Use fdiv for fractional ratio instead of integer division.',
      original: 'ratio = total.zero? ? 0 : passed / total',
      controls: { known_good: 'ratio = total.zero? ? 0 : passed.fdiv(total)', wrong: 'ratio = passed' },
      spec: spec_b, prelude: prelude,
      checks: [{ id: 'b01', parent_status: :failed }, { id: 'b02', parent_status: :retained }, { id: 'b03', parent_status: :retained }],
      structural_symbol_keys: true, source_sha256: source_sha256 }
  end

  def build_definition(source_root:)
    grounding_path = 'spec/grounding_check.rb'
    grounding_bytes = File.binread(File.join(source_root, grounding_path))
    { id: 'test_fixture_v1', feature_set: 'test_fixture_v1', repository: 'test/template-catalog',
      assistance: 'Test fixture: authored by permanent regression spec.',
      features: { 'context'  => { path: 'lib/test_a.rb', feature: 'context', owner: 'TemplateCatalogTestA', method: 'classify' },
                  'feedback' => { path: 'lib/test_b.rb', feature: 'feedback', owner: 'TemplateCatalogTestB', method: 'summarize' } },
      roles: { context: context_role(source_sha256: sha(source_a)), feedback: feedback_role(source_sha256: sha(source_b)) },
      manifest: { scorer:    { a: { required_example_count: 3, weakness_check_ids: ['a01'], guard_check_ids: %w[a02 a03] },
                               b: { required_example_count: 3, weakness_check_ids: ['b01'], guard_check_ids: %w[b02 b03] } },
                  retention: { policy: 'durable_create_once', description: 'Test fixture retention.' },
                  evaluator: { kind: 'independent', binding: 'same pinned route; qualification does not grant approval' },
                  author:    { name: 'permanent-regression', assistance: 'Test fixture template_catalog_spec.rb' } },
      input_comparison: { mode: 'baseline' },
      grounding: [{ path: grounding_path, sha256: sha(grounding_bytes) }],
      causal: { probe: causal_probe, fixture: causal_fixture, fact_path: causal_fact_path, expected_fact: causal_expected_fact },
      cases: transfer_cases }
  end

  # ---- Create a git repo with the fixture source ----

  def create_source_repo(root)
    FileUtils.mkdir_p(File.join(root, 'lib'))
    FileUtils.mkdir_p(File.join(root, 'spec'))
    File.binwrite(File.join(root, 'lib/test_a.rb'), source_a)
    File.binwrite(File.join(root, 'lib/test_b.rb'), source_b)
    File.binwrite(File.join(root, 'spec/grounding_check.rb'),
                  "# Independent grounding: verifies classify and summarize contracts.\n")
    system('git', '-C', root, 'init', '-q', exception: true)
    system('git', '-C', root, 'add', 'lib/test_a.rb', 'lib/test_b.rb', 'spec/grounding_check.rb', exception: true)
    system('git', '-C', root, 'commit', '-q', '-m', 'initial', '--allow-empty',
           '--author', 'test <test@test>', exception: true)
    out, = Open3.capture2('git', '-C', root, 'rev-parse', 'HEAD')
    out.strip
  end

  # ---- Build a test builder module from a DEFINITION ----

  def test_builder(definition)
    mod = Module.new
    mod.extend(Legion::Extensions::MindGrowth::Contract::Templates::PinnedMaterials)
    mod.const_set(:DEFINITION, definition.freeze)
    mod
  end

  # ---- Catalog interface ----

  describe '.entries' do
    it 'returns a frozen Array of descriptor Hashes sorted by feature_set and id' do
      entries = described_class.entries
      expect(entries).to be_a(Array).and be_frozen
      expect(entries).to eq(entries.sort_by { |e| [e[:feature_set], e[:id]] })
    end
  end

  describe '.builder_for' do
    it 'returns nil for an unregistered operation' do
      expect(described_class.builder_for(weakness: { runner_class: 'Fake', function: 'missing', repository: 'x/y' })).to be_nil
    end
  end

  # Materialization uses the real statement editor with isolated fixture code.

  describe 'PinnedMaterials full materialization' do
    around do |example|
      Dir.mktmpdir('template-catalog-spec-', Etc.systmpdir) do |dir|
        @source_root = File.realpath(dir)
        @revision = create_source_repo(@source_root)
        example.run
      end
    end

    let(:definition) { build_definition(source_root: @source_root) }
    let(:builder) { test_builder(definition) }
    let(:route) { { provider: 'vllm', instance: 'local', model: 'fixture' } }
    let(:limits) { { input_bytes: 131_072, output_tokens: 65_536, max_revisions: 1, max_recovery_attempts: 0 } }
    let(:trial_id) { 'growth-prepared-test-abc123' }
    let(:weakness) do
      { runner_class: 'TemplateCatalogTestA', function: 'classify', repository: 'test/template-catalog',
        revision: @revision, source_sha256: sha(source_a) }
    end
    let(:validator) { Legion::Extensions::MindGrowth::Contract::Validation.new }

    def materialized
      @materialized ||= builder.materialize(weakness: weakness, source_root: @source_root, route: route, limits: limits, trial_id: trial_id)
    end

    it 'materializes a complete package with correct manifest structure and all file pins' do
      manifest = materialized[:manifest]
      expect(manifest[:schema_version]).to eq(2)
      expect(manifest[:trial_id]).to eq(trial_id)
      expect(manifest[:feature_set]).to eq('test_fixture_v1')
      expect(manifest[:weakness][:id]).to be_a(String).and match(/\A[0-9a-f]{16}\z/)
      expect(manifest[:weakness][:base_revision]).to eq(@revision)
      expect(manifest[:proposer_policy]).to eq(may_author: false, may_alter: false, may_select: false)

      pinned_files = %i[parent_file scope_file controls_file spec_file mapping_file case_manifest_file]
      %i[context feedback].each do |role|
        section = manifest[role]
        pinned_files.each do |key|
          pin = section[key]
          expect(pin[:sha256]).to match(/\A[0-9a-f]{64}\z/)
          expect(sha(materialized[:files][pin[:path]])).to eq(pin[:sha256])
        end
      end

      prep = manifest[:preparation]
      expect(prep[:template_id]).to eq('test_fixture_v1')
      expect(prep[:expected][:context][:failed]).not_to be_empty
      expect(prep[:expected][:context][:retained]).not_to be_empty
      expect(prep[:expected][:feedback][:failed]).not_to be_empty
      expect(prep[:expected][:feedback][:retained]).not_to be_empty
      expect(manifest[:cases].size).to eq(3)
    end

    it 'enrolls a materialized package with both scoped targets and its exact readonly dependency' do
      entry = definition.slice(:id, :feature_set, :repository, :features).merge(builder: builder)
      stub_const("#{described_class}::ENTRIES", [entry].freeze)
      installed = double('installed template fixture', full_gem_path: @source_root)
      allow(Gem.loaded_specs).to receive(:[]).and_call_original
      allow(Gem.loaded_specs).to receive(:[]).with('template-catalog').and_return(installed)
      package = File.join(@source_root, 'package')
      materialized[:files].each do |path, bytes|
        destination = File.join(package, path)
        FileUtils.mkdir_p(File.dirname(destination), mode: 0o700)
        File.binwrite(destination, bytes)
      end
      manifest_path = File.join(package, 'manifest.json')
      File.binwrite(manifest_path, Legion::JSON.dump(materialized[:manifest]))
      registry = Legion::Extensions::MindGrowth::Helpers::ValidatedContractTrial
      contract = registry.registered_contract(manifest_path: manifest_path, gem_root: @source_root)
      enrolled = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.for_contract(
        contract: contract, root: @source_root,
        configured: { enabled: true, autonomous_build: true, local_verification: { input_action: 'preview' } }
      )
      context = enrolled.dig(:local_verification, :enrollment, :job)
      feedback = enrolled.dig(:local_verification, :successor)
      descriptor = Legion::Extensions::MindGrowth::Helpers::CandidateRepairScope.new
      a_scope = context.dig(:local_verification, :repair, :scope)
      b_scope = feedback.dig(:repair, :scope)
      expect(descriptor.descriptors(sources: { 'lib/test_a.rb' => source_a }, scope: a_scope).first[:method]).to eq('classify')
      expect(descriptor.descriptors(sources: { 'lib/test_b.rb' => source_b }, scope: b_scope).first[:method]).to eq('summarize')
      dependency = Legion::JSON.load(File.binread(context.dig(:local_verification, :request, :verification_dependencies_path)))
      expect(dependency).to eq(schema_version: 1, readonly_sources: [{ path: 'lib/test_b.rb', sha256: sha(source_b), source: source_b }])
      expect(feedback[:cases].map { |row| row[:case_id] }).to eq(%w[tc1 tc2 tc3])
    end

    it 'reproduces the A fixture weakness on parent bytes in a child process' do
      baseline = validator.baseline(a_spec: spec_a, parent_bytes: source_a, gem_root: gem_root)
      expect(baseline[:status]).to eq(:reproduced)
      expect(baseline[:checks].values).to include(:failed, :passed)
    end

    it 'reproduces the B fixture weakness on parent bytes in a child process' do
      baseline = validator.baseline_b(b_spec: spec_b, parent_bytes: source_b, gem_root: gem_root)
      expect(baseline[:status]).to eq(:reproduced)
      expect(baseline[:checks].values).to include(:failed, :passed)
    end

    it 'repairs A with the known-good control through the real statement editor' do
      controls = Legion::JSON.load(materialized[:files]['a/controls.json'])
      scope = Legion::JSON.load(materialized[:files]['a/scope.json'])
      repair = validator.repair(a_spec: spec_a, parent_bytes: source_a, gem_root: gem_root,
                                scope: scope, control: controls[:known_good])
      expect(repair[:status]).to eq(:repaired)
      expect(repair[:checks].values).to all(eq(:passed))
    end

    it 'rejects the A wrong control through the real statement editor' do
      controls = Legion::JSON.load(materialized[:files]['a/controls.json'])
      scope = Legion::JSON.load(materialized[:files]['a/scope.json'])
      repair = validator.repair(a_spec: spec_a, parent_bytes: source_a, gem_root: gem_root,
                                scope: scope, control: controls[:wrong])
      expect(repair[:status]).to eq(:rejected)
      expect(repair[:checks].values).to include(:failed)
    end

    it 'repairs B with the known-good control through the real statement editor' do
      controls = Legion::JSON.load(materialized[:files]['b/controls.json'])
      scope = Legion::JSON.load(materialized[:files]['b/scope.json'])
      repair = validator.repair_b(b_spec: spec_b, parent_bytes: source_b, gem_root: gem_root,
                                  scope: scope, control: controls[:known_good])
      expect(repair[:status]).to eq(:repaired)
      expect(repair[:checks].values).to all(eq(:passed))
    end

    it 'rejects the B wrong control through the real statement editor' do
      controls = Legion::JSON.load(materialized[:files]['b/controls.json'])
      scope = Legion::JSON.load(materialized[:files]['b/scope.json'])
      repair = validator.repair_b(b_spec: spec_b, parent_bytes: source_b, gem_root: gem_root,
                                  scope: scope, control: controls[:wrong])
      expect(repair[:status]).to eq(:rejected)
      expect(repair[:checks].values).to include(:failed)
    end

    it 'checks appearance and restoration of a root-level fact in a fixture request' do
      controls = Legion::JSON.load(materialized[:files]['a/controls.json'])
      scope = Legion::JSON.load(materialized[:files]['a/scope.json'])
      probe_file = File.join(@source_root, 'causal_probe.rb')
      File.binwrite(probe_file, materialized[:files]['causal/probe.rb'])
      # The probe requires candidate_b.rb — write the B source next to it
      File.binwrite(File.join(@source_root, 'candidate_b.rb'), source_b)
      fixture_bytes = materialized[:files]['causal/fixture.json']
      causal = validator.causal_control(
        probe: probe_file, fixture: fixture_bytes,
        fact_path: materialized[:manifest][:preparation][:causal][:fact_path].map(&:to_sym),
        expected_fact: materialized[:manifest][:preparation][:causal][:expected_fact],
        parent_bytes: source_a, gem_root: gem_root, scope: scope, control: controls[:known_good]
      )
      expect(causal[:status]).to eq(:established)
      expect(causal[:difference_appears]).to be(true)
      expect(causal[:protected_preserved]).to be(true)
      expect(causal[:difference_disappears]).to be(true)
    end

    # A changed definition remains independent author assistance, not new autonomous work.

    it 'pins a revised independent definition to the exact changed source' do
      source_a_v2 = source_a.sub('input[:value].zero? : nil', 'input[:value].zero? : 0')
      File.binwrite(File.join(@source_root, 'lib/test_a.rb'), source_a_v2)
      system('git', '-C', @source_root, 'add', 'lib/test_a.rb', exception: true)
      system('git', '-C', @source_root, 'commit', '-q', '-m', 'v2', '--author', 'test <test@test>', exception: true)
      rev2, = Open3.capture2('git', '-C', @source_root, 'rev-parse', 'HEAD')
      rev2 = rev2.strip

      definition_v2 = build_definition(source_root: @source_root)
      definition_v2[:roles][:context][:source_sha256] = sha(source_a_v2)
      definition_v2[:roles][:context][:original] = source_a_v2.lines.fetch(2).strip
      builder_v2 = test_builder(definition_v2)
      weakness_v2 = weakness.merge(revision: rev2, source_sha256: sha(source_a_v2))
      result_v2 = builder_v2.materialize(weakness: weakness_v2, source_root: @source_root, route: route, limits: limits,
                                         trial_id: 'growth-prepared-test-def456')

      expect(result_v2).to have_key(:manifest)
      expect(result_v2[:manifest][:weakness][:base_revision]).to eq(rev2)
      expect(result_v2[:manifest][:parent_provenance][:original_a_sha256]).to eq(sha(source_a_v2))
      expect(result_v2[:manifest][:parent_provenance][:original_a_sha256]).not_to eq(sha(source_a))

      # v2 baseline still reproduces (0 is not false)
      baseline = validator.baseline(a_spec: spec_a, parent_bytes: source_a_v2, gem_root: gem_root)
      expect(baseline[:status]).to eq(:reproduced)
    end

    # ---- Fail-closed ----

    it 'returns :unsupported_observation for an unmatched operation' do
      result = builder.materialize(weakness: weakness.merge(runner_class: 'Other'), source_root: @source_root,
                                   route: route, limits: limits, trial_id: trial_id)
      expect(result).to eq(reason: :unsupported_observation)
    end

    it 'returns :stale_observation when revision or source sha do not match' do
      expect(builder.materialize(weakness: weakness.merge(revision: '0' * 40), source_root: @source_root,
                                 route: route, limits: limits, trial_id: trial_id)).to eq(reason: :stale_observation)
      expect(builder.materialize(weakness: weakness.merge(source_sha256: '0' * 64), source_root: @source_root,
                                 route: route, limits: limits, trial_id: trial_id)).to eq(reason: :stale_observation)
    end

    it 'returns :unsupported_source when a role file is missing' do
      File.delete(File.join(@source_root, 'lib/test_b.rb'))
      result = builder.materialize(weakness: weakness, source_root: @source_root, route: route, limits: limits, trial_id: trial_id)
      expect(result).to eq(reason: :unsupported_source)
    end

    it 'returns :unsupported_requirements when grounding pin mismatches' do
      bad = build_definition(source_root: @source_root)
      bad[:grounding] = [{ path: 'spec/grounding_check.rb', sha256: '0' * 64 }]
      result = test_builder(bad).materialize(weakness: weakness, source_root: @source_root, route: route, limits: limits, trial_id: trial_id)
      expect(result).to eq(reason: :unsupported_requirements)
    end

    it 'raises on empty trial_id' do
      expect { builder.materialize(weakness: weakness, source_root: @source_root, route: route, limits: limits, trial_id: '') }
        .to raise_error(ArgumentError, /trial_id/)
    end

    it 'produces no disk mutation during materialize' do
      before = Dir.glob(File.join(@source_root, '**/*'))
      builder.materialize(weakness: weakness, source_root: @source_root, route: route, limits: limits, trial_id: trial_id)
      expect(Dir.glob(File.join(@source_root, '**/*'))).to eq(before)
    end
  end
end
