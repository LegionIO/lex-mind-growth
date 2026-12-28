# frozen_string_literal: true

# Permanent regression: enrolled policy handoff through for_contract, resolve_package,
# SuccessorSettings.with_job and cold worker identity.  Uses real temporary workspaces
# and registered package fixtures — no mocked handoffs.

require 'tmpdir'
require 'etc'
require 'digest/sha2'
require 'legion/json'
require 'legion/extensions/mind_growth/helpers/successor_enrollment'
require 'legion/extensions/mind_growth/helpers/successor_settings'
require 'legion/extensions/mind_growth/helpers/approved_source_set'

RSpec.describe 'enrolled policy handoff' do
  let(:enrollment_class) { Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment }
  let(:settings_module) { Legion::Extensions::MindGrowth::Helpers::SuccessorSettings }
  let(:source_set) { Legion::Extensions::MindGrowth::Helpers::ApprovedSourceSet }
  let(:controls) { enrollment_class::CONTROLS }
  let(:gem_root) { enrollment_class::ROOT }

  around do |example|
    Dir.mktmpdir('enrolled-policy-', Etc.systmpdir) do |directory|
      @root = File.realpath(directory)
      example.run
    end
  end

  # ── resolve_package: authenticated prepared package ──────────────

  describe '.resolve_package' do
    it 'resolves a prepared enrollment package by its pinned root and digest' do
      package = File.join(@root, 'prepared-pkg')
      FileUtils.mkdir_p(package)
      manifest = { trial_id: 'test-prepared-pkg', feature_set: 'mind_growth_context_v1', dummy: true }
      File.binwrite(File.join(package, 'manifest.json'), Legion::JSON.dump(manifest))
      sha = Digest::SHA256.file(File.join(package, 'manifest.json')).hexdigest

      enrollment = { trial_id: 'test-prepared-pkg', package_root: File.realpath(package), package_sha256: sha }
      resolved = enrollment_class.resolve_package(trial_id: 'test-prepared-pkg', enrollment: enrollment)

      expect(resolved[:package_root]).to eq(File.realpath(package))
      expect(resolved[:manifest][:trial_id]).to eq('test-prepared-pkg')
      expect(resolved[:feature_set]).to eq('mind_growth_context_v1')
    end

    it 'rejects a prepared package when the digest no longer matches' do
      package = File.join(@root, 'stale-pkg')
      FileUtils.mkdir_p(package)
      manifest = { trial_id: 'stale-pkg', feature_set: 'mind_growth_context_v1' }
      File.binwrite(File.join(package, 'manifest.json'), Legion::JSON.dump(manifest))

      enrollment = { trial_id: 'stale-pkg', package_root: File.realpath(package), package_sha256: '0' * 64 }
      expect do
        enrollment_class.resolve_package(trial_id: 'stale-pkg', enrollment: enrollment)
      end.to raise_error(ArgumentError, /prepared enrollment package changed/)
    end

    it 'rejects a prepared package when the trial_id disagrees' do
      package = File.join(@root, 'wrong-trial')
      FileUtils.mkdir_p(package)
      manifest = { trial_id: 'actual-trial', feature_set: 'mind_growth_context_v1' }
      File.binwrite(File.join(package, 'manifest.json'), Legion::JSON.dump(manifest))
      sha = Digest::SHA256.file(File.join(package, 'manifest.json')).hexdigest

      enrollment = { trial_id: 'claimed-trial', package_root: File.realpath(package), package_sha256: sha }
      expect do
        enrollment_class.resolve_package(trial_id: 'claimed-trial', enrollment: enrollment)
      end.to raise_error(ArgumentError, /prepared enrollment trial mismatch/)
    end

    it 'falls back to the controls root for unprepared enrollments' do
      resolved = enrollment_class.resolve_package(trial_id: 'nonexistent-trial', enrollment: {})
      expect(resolved[:package_root]).to eq(File.realpath(controls))
      expect(resolved[:feature_set]).to eq('mind_growth_context_v1')
    end

    it 'includes transfer_root when the package has a transfer/ directory' do
      package_dir = File.join(controls, 'growth-factory-2ea672633ead4548')

      manifest = Legion::JSON.load(File.binread(File.join(package_dir, 'manifest.json')))
      sha = Digest::SHA256.file(File.join(package_dir, 'manifest.json')).hexdigest
      enrollment = { trial_id: manifest[:trial_id], package_root: File.realpath(package_dir), package_sha256: sha }
      resolved = enrollment_class.resolve_package(trial_id: manifest[:trial_id], enrollment: enrollment)

      expect(resolved[:transfer_root]).to eq(File.realpath(File.join(package_dir, 'transfer')))
    end

    it 'rejects route drift at cold package resolution without changing the frozen package' do
      package = File.join(@root, 'routed-package')
      FileUtils.mkdir_p(package)
      route = { provider: 'ollama', instance: 'separate-trial', model: 'fixed-model' }
      manifest = { trial_id: 'routed-trial', feature_set: 'codegen_sibling_v1', route: route, route_policy: 'enrollment_pinned_v1' }
      path = File.join(package, 'manifest.json')
      bytes = Legion::JSON.dump(manifest)
      File.binwrite(path, bytes)
      enrollment = { trial_id: manifest[:trial_id], route: route, package_root: package, package_sha256: Digest::SHA256.hexdigest(bytes) }

      substitutions = route.keys.map { |key| route.merge(key => 'fallback') }
      substitutions.push(nil, route.merge(model: ' '), route.merge(fallback: true))
      substitutions.each do |substitute|
        serialized = Legion::JSON.load(Legion::JSON.dump(enrollment.merge(route: substitute)))
        expect do
          enrollment_class.resolve_package(trial_id: manifest[:trial_id], enrollment: serialized)
        end.to raise_error(ArgumentError)
      end
      expect(File.binread(path)).to eq(bytes)
    end

    it 'keeps a historical package local-only and refuses unknown route policies' do
      package = File.join(@root, 'route-policy')
      FileUtils.mkdir_p(package)
      route = { provider: 'ollama', instance: 'separate-trial', model: 'fixed-model' }
      manifest = { trial_id: 'route-policy', feature_set: 'mind_growth_context_v1', route: route }
      [nil, 'unknown_policy'].each do |policy|
        document = policy ? manifest.merge(route_policy: policy) : manifest
        bytes = Legion::JSON.dump(document)
        File.binwrite(File.join(package, 'manifest.json'), bytes)
        enrollment = { trial_id: manifest[:trial_id], route: route, package_root: package, package_sha256: Digest::SHA256.hexdigest(bytes) }
        expect do
          enrollment_class.resolve_package(trial_id: manifest[:trial_id], enrollment: enrollment)
        end.to raise_error(ArgumentError)
      end
    end
  end

  # ── for_contract: scope mapping rejection ────────────────────────

  describe '.for_contract' do
    it 'rejects a contract whose weakness does not match its registered feature' do
      package_dir = File.join(controls, 'growth-factory-2ea672633ead4548')

      manifest = Legion::JSON.load(File.binread(File.join(package_dir, 'manifest.json')))
      # Build a contract with a mismatched weakness owner
      contract = {
        feature_set: manifest[:feature_set], role: 'context',
        trial_id: manifest[:trial_id],
        weakness: manifest[:weakness].merge(owner: 'Fake::Owner'),
        weakness_id: manifest.dig(:weakness, :id),
        package_path: File.realpath(package_dir),
        manifest_path: File.join(File.realpath(package_dir), 'manifest.json'),
        manifest: manifest,
        route: manifest[:route], limits: manifest[:limits],
        gem_root: gem_root
      }
      expect do
        enrollment_class.for_contract(contract: contract, configured: { enabled: true }, root: @root)
      end.to raise_error(ArgumentError)
    end

    it 'rejects a contract whose manifest does not match its descriptor' do
      package_dir = File.join(controls, 'growth-factory-2ea672633ead4548')

      manifest = Legion::JSON.load(File.binread(File.join(package_dir, 'manifest.json')))
      contract = {
        feature_set: manifest[:feature_set], role: 'context',
        trial_id: manifest[:trial_id],
        weakness: manifest[:weakness],
        weakness_id: manifest.dig(:weakness, :id),
        package_path: File.realpath(package_dir),
        manifest_path: File.join(File.realpath(package_dir), 'manifest.json'),
        manifest: manifest,
        route: manifest[:route].merge(model: 'tampered'),
        limits: manifest[:limits],
        gem_root: gem_root
      }
      expect do
        enrollment_class.for_contract(contract: contract, configured: { enabled: true }, root: @root)
      end.to raise_error(ArgumentError, /contract descriptor does not match/)
    end

    it 'rejects the Factory contract before dispatch when its cross-gem source root is unavailable' do
      package_dir = File.join(controls, 'growth-factory-2ea672633ead4548')

      manifest = Legion::JSON.load(File.binread(File.join(package_dir, 'manifest.json')))
      features = source_set.features(feature_set: manifest[:feature_set])
      role = features.find { |_, e| e[:owner] == manifest[:weakness][:owner] }&.first

      contract = {
        feature_set: manifest[:feature_set], role: role,
        trial_id: manifest[:trial_id],
        weakness: manifest[:weakness],
        weakness_id: manifest.dig(:weakness, :id),
        package_path: File.realpath(package_dir),
        manifest_path: File.join(File.realpath(package_dir), 'manifest.json'),
        manifest: manifest,
        route: manifest[:route], limits: manifest[:limits],
        gem_root: @root # deliberately wrong: Factory source not here
      }
      # A contract cannot authorize a target absent from its source root.
      expect do
        enrollment_class.for_contract(contract: contract, configured: { enabled: true }, root: @root)
      end.to raise_error(ArgumentError)
    end

    it 'builds a complete historical v3 fixture policy and projects its B descriptors through the overlay' do
      package_dir = File.join(controls, 'growth-v3-e9e0f4fc71247d6d')

      manifest = Legion::JSON.load(File.binread(File.join(package_dir, 'manifest.json')))
      features = source_set.features(feature_set: manifest[:feature_set])
      role = features.find { |_, e| e[:owner] == manifest[:weakness][:owner] }&.first

      contract = {
        feature_set: manifest[:feature_set], role: role,
        trial_id: manifest[:trial_id],
        weakness: manifest[:weakness],
        weakness_id: manifest.dig(:weakness, :id),
        package_path: File.realpath(package_dir),
        manifest_path: File.join(File.realpath(package_dir), 'manifest.json'),
        manifest: manifest,
        route: manifest[:route], limits: manifest[:limits],
        gem_root: gem_root
      }

      policy = enrollment_class.for_contract(contract: contract, configured: { enabled: true }, root: @root)

      # Policy structure
      expect(policy[:enabled]).to be(true)
      expect(policy[:base_path]).to eq(@root)
      expect(policy.dig(:local_adoption, :feature_set)).to eq('mind_growth_context_v3')
      expect(policy.dig(:local_adoption, :worker_id)).to match(enrollment_class::IDENTIFIER)
      expect(policy.dig(:local_adoption, :mode)).to eq('verified_scope')
      expect(policy.dig(:local_adoption, :source_scopes)).to include(:context, :feedback)
      expect(policy.dig(:canary_limits, :output_tokens)).to eq(manifest[:limits][:output_tokens])
      expect(policy.dig(:canary_limits, :max_revisions)).to eq(1)

      # Enrollment job carries full contract policy
      enrolled_job = policy.dig(:local_verification, :enrollment, :job)
      expect(enrolled_job).to be_a(Hash)
      expect(enrolled_job[:base_path]).to eq(@root)
      expect(enrolled_job[:canary_limits]).to eq(policy[:canary_limits])
      expect(enrolled_job[:local_adoption]).to eq(policy[:local_adoption])
      expect(enrolled_job.dig(:local_verification, :enrollment, :route)).to eq(manifest[:route])
      expect(enrolled_job.dig(:local_verification, :enrollment, :package_root)).to eq(File.realpath(package_dir))

      # Successor (B) targets the feedback feature
      successor = policy.dig(:local_verification, :successor)
      expect(successor).to be_a(Hash)
      b_path = features.fetch('feedback')[:path]
      expect(successor.dig(:request, :path)).to eq(b_path)
      expect(successor.dig(:request, :source_root)).to eq(gem_root)
      expect(successor.dig(:repair, :scope, :path)).to eq(b_path)
      expect(successor[:cases]).to be_a(Array)
      expect(successor[:cases]).not_to be_empty

      # Overlay projects enrolled job and B descriptors without contamination
      Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
        settings_module.with_job(job: enrolled_job) do
          reader = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new
          result = reader.settings
          expect(result.dig(:local_verification, :enrollment, :route)).to eq(manifest[:route])
          expect(result.dig(:local_verification, :successor, :request, :path)).to eq(b_path)
          expect(result.dig(:local_adoption, :feature_set)).to eq('mind_growth_context_v3')
        end
      end

      # Worker identity is stable across repeated calls
      policy2 = enrollment_class.for_contract(contract: contract, configured: { enabled: true }, root: @root)
      expect(policy2.dig(:local_adoption, :worker_id)).to eq(policy.dig(:local_adoption, :worker_id))
    end
  end

  # ── SuccessorSettings.with_job: outer v3 cannot poison B role ────

  describe 'SuccessorSettings.with_job contract isolation' do
    let(:v3_enrollment) do
      { trial_id: 'growth-v3-stale', route: { provider: 'vllm', instance: 'old', model: 'old' } }
    end
    let(:v3_successor) do
      { canary: { objective: 'stale v3' }, request: { path: 'stale/v3.rb' },
        repair: { enabled: true, scope: { path: 'stale/v3.rb' } }, cases: [] }
    end
    let(:v3_adoption) do
      { enabled: true, worker_id: 'v3-worker', mode: 'verified_scope',
        feature_set: 'mind_growth_context_v3', source_scopes: { context: 'a' * 64, feedback: 'b' * 64 } }
    end

    let(:contract_enrollment) do
      { trial_id: 'contract-trial', route: { provider: 'vllm', instance: 'new', model: 'new' },
        package_root: @root, package_sha256: 'c' * 64 }
    end
    let(:contract_successor) do
      { canary: { objective: 'contract B' }, request: { path: 'contract/b.rb' },
        repair: { enabled: true, scope: { path: 'contract/b.rb', task: 'contract B', statements: ['s1'] } },
        cases: [] }
    end
    let(:contract_adoption) do
      { enabled: true, worker_id: 'contract-worker', mode: 'verified_scope',
        feature_set: 'factory_context_v1', source_scopes: { context: 'd' * 64, feedback: 'e' * 64 } }
    end
    let(:contract_job) do
      {
        canary:             { operator: 'contract-canary' },
        base_path:          @root,
        canary_limits:      { output_tokens: 2048, max_revisions: 1, max_recovery_attempts: 0 },
        local_adoption:     contract_adoption,
        local_verification: {
          enabled: true, input_action: 'dispatch',
          request: { id: 'contract-request' },
          repair: { enabled: true, scope: { path: 'contract/b.rb', task: 'contract B', statements: ['s1'] },
                    provider: 'vllm', instance: 'new', model: 'new', seed: nil, temperature: 0.0, top_p: 1.0 },
          enrollment: contract_enrollment,
          successor: contract_successor
        }
      }
    end

    let(:outer_settings) do
      {
        canary:             { operator: 'outer-v3' },
        local_adoption:     v3_adoption,
        local_verification: {
          enabled: true, input_action: 'dispatch', request: nil,
          repair: { enabled: true, scope: nil },
          enrollment: v3_enrollment,
          successor: v3_successor
        }
      }
    end

    it 'projects contract enrollment/successor/adoption, not the outer v3 entries' do
      Legion::Settings.with_overlay(extensions: { mind_growth: outer_settings }) do
        result = nil
        settings_module.with_job(job: contract_job) do
          reader = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new
          result = reader.settings
        end

        # Contract policy must be projected
        expect(result[:canary]).to eq(contract_job[:canary])
        expect(result.dig(:local_verification, :enrollment)).to eq(contract_enrollment)
        expect(result.dig(:local_verification, :successor)).to eq(contract_successor)
        expect(result.dig(:local_adoption, :feature_set)).to eq('factory_context_v1')
        expect(result.dig(:local_adoption, :worker_id)).to eq('contract-worker')

        # Outer v3 must NOT leak through
        expect(result.dig(:local_verification, :enrollment)).not_to eq(v3_enrollment)
        expect(result.dig(:local_verification, :successor)).not_to eq(v3_successor)
        expect(result.dig(:local_adoption, :feature_set)).not_to eq('mind_growth_context_v3')
      end
    end

    it 'preserves outer enrollment/successor for legacy jobs without contract policy' do
      legacy_job = {
        canary:             { operator: 'legacy-canary' },
        local_verification: {
          enabled: true, input_action: 'dispatch',
          request: { id: 'legacy-request' },
          repair: { enabled: true, scope: { path: 'legacy.rb', task: 'legacy', statements: ['s1'] },
                    provider: 'vllm', instance: 'old', model: 'old', seed: nil, temperature: 0.0, top_p: 1.0 }
        }
      }

      Legion::Settings.with_overlay(extensions: { mind_growth: outer_settings }) do
        result = nil
        settings_module.with_job(job: legacy_job) do
          reader = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new
          result = reader.settings
        end

        # Legacy job must inherit outer enrollment/successor
        expect(result.dig(:local_verification, :enrollment)).to eq(v3_enrollment)
        expect(result.dig(:local_verification, :successor)).to eq(v3_successor)
        expect(result.dig(:local_adoption, :feature_set)).to eq('mind_growth_context_v3')
      end
    end

    it 'restores outer settings after both normal and exceptional contract job exits' do
      Legion::Settings.with_overlay(extensions: { mind_growth: outer_settings }) do
        reader = Legion::Extensions::MindGrowth::Helpers::CandidateRepair.new
        before = reader.settings

        settings_module.with_job(job: contract_job) do
          inner = reader.settings
          expect(inner.dig(:local_verification, :enrollment)).to eq(contract_enrollment)
        end

        after = reader.settings
        expect(after.dig(:local_verification, :enrollment)).to eq(v3_enrollment)
        expect(after.dig(:local_verification, :successor)).to eq(v3_successor)
        expect(after.dig(:local_adoption, :feature_set)).to eq(before.dig(:local_adoption, :feature_set))

        expect do
          settings_module.with_job(job: contract_job) { raise 'test explosion' }
        end.to raise_error('test explosion')

        restored = reader.settings
        expect(restored.dig(:local_verification, :enrollment)).to eq(v3_enrollment)
      end
    end
  end

  # ── Terminal yield without rerunning A ───────────────────────────

  describe 'GrowthReactor terminal yield' do
    it 'returns terminal_rejection for a baseline selection without dispatching A' do
      require 'legion/extensions/mind_growth/helpers/growth_reactor'
      reactor = Legion::Extensions::MindGrowth::Helpers::GrowthReactor.new(root: @root)

      selection = { status: :baseline }
      result = reactor.advance(selection: selection)

      expect(result).to include(success: false, status: :terminal_rejection, reason: :baseline_generation_required)
      # No dispatch artifacts should exist
      expect(Dir.glob(File.join(@root, 'repair-*.json'))).to be_empty
      expect(Dir.glob(File.join(@root, 'successor-b-progress.json'))).to be_empty
    end

    it 'returns the existing terminal record without re-dispatching when selection matches' do
      require 'legion/extensions/mind_growth/helpers/growth_reactor'
      reactor = Legion::Extensions::MindGrowth::Helpers::GrowthReactor.new(root: @root)

      terminal = { success: false, status: :held, reason: :test_terminal, selection_id: 'sel-001' }
      FileUtils.mkdir_p(@root, mode: 0o700)
      File.open(File.join(@root, 'successor-terminal.json'), 'w', 0o600) do |f|
        f.write(Legion::JSON.dump(terminal))
      end

      selection = { status: :active, generation_id: 'g' * 64, selection_id: 'sel-001' }
      result = reactor.advance(selection: selection)

      expect(result).to include(success: false, status: 'held', reason: 'test_terminal')
    end
  end
end
