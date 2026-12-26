# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'legion/json'

module NativeGrowthIntegration
  # Creates only disposable inputs for an actual host. No outcome is supplied.
  class Configuration
    PACKAGES = %w[lex-mind-growth lex-codegen lex-eval].freeze
    PRELUDE = "# frozen_string_literal: true\n"

    attr_reader :root, :scope, :request, :source, :checks

    def initialize(root:, **)
      @root = root
      @enrollment = ENV.fetch('LEGION_GROWTH_ENROLLMENT_FILE', nil)
      @source = File.read(File.join(__dir__, 'fixture.rb'))
      @checks = File.read(File.join(__dir__, 'checks.rb'))
      prepare
    end

    def path(name:, **) = File.join(root, name)
    def code = @enrollment ? source : "#{PRELUDE}\n#{source}"
    def enrolled? = !@enrollment.nil?

    private

    def prepare
      %w[home settings tmp data workspace/source].each { |name| FileUtils.mkdir_p(path(name: name), mode: 0o700) }
      return prepare_enrollment if enrolled?

      File.write(path(name: 'workspace/source/fixture.rb'), source)
      File.write(path(name: 'checks.rb'), checks)
      File.write(path(name: 'prelude.rb'), prelude)
      @scope = { source: 'operator', objective: 'Normalize case, trim surrounding whitespace, and retain punctuation.',
                 asset: { kind: 'behavioral_fixture', id: 'native-growth-mechanics', sha256: digest(source) },
                 files: [{ path: 'fixture.rb', sha256: digest(source) }] }
      write(name: 'scope.json', value: scope)
      write(name: 'suite.json', value: suite)
      @request = verification_request
      write(name: 'settings/native.json', value: settings)
    end

    # Exercise the enrolled job on a disposable host without importing any
    # router or service configuration from the operator profile.
    def prepare_enrollment
      require 'legion/extensions/mind_growth/settings'
      profile = Legion::JSON.load(File.read(@enrollment))
      growth = profile.fetch(:extensions).fetch(:mind_growth)
      growth[:base_path] = path(name: 'workspace')
      growth[:growth_cycle_seconds] = 2
      growth.fetch(:local_verification).fetch(:repair)[:enabled] = false
      growth.fetch(:local_adoption)[:enabled] = false
      approved = Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.new.build(
        configured: growth, defaults: Legion::Extensions::MindGrowth.default_settings
      )
      job = approved.fetch(:local_verification).fetch(:enrollment).fetch(:job)
      @scope = job.fetch(:canary)
      @request = job.fetch(:local_verification).fetch(:request)
      @source = File.read(File.join(@request[:source_root], @request[:path]))
      @checks = File.read(@request[:spec_path])
      configuration = settings
      configuration[:extensions][:mind_growth] = growth
      write(name: 'settings/native.json', value: configuration)
    end

    def digest(bytes) = Digest::SHA256.hexdigest(bytes)

    def write(name:, value:, **)
      File.write(path(name: name), Legion::JSON.dump(value), mode: 'wx', perm: 0o600)
    end

    def checksum(name:, **) = Digest::SHA256.file(path(name: name)).hexdigest

    def suite
      rows = (1..3).map do |index|
        id = "./spec/generated_spec.rb[1:#{index}]"
        { check_id: "native.#{index}", native_rspec_id: id,
          opaque_example_id: digest(Legion::JSON.dump([digest(checks), id])) }
      end
      { schema_version: 1, source_sha256: digest(source), spec_sha256: digest(checks),
        prelude_sha256: digest(prelude), verifier_sha256: digest(checks),
        case_manifest_sha256: digest(Legion::JSON.dump(scope)), required_checks: rows,
        required_pending: 0, required_suite_errors: 0, required_example_count: rows.size }
    end

    def verification_request
      { mode: 'baseline', trial_id: 'native-growth-integration', run_id: 'native-baseline', path: 'fixture.rb',
        source_root: path(name: 'workspace/source'), scope_path: path(name: 'scope.json'), scope_sha256: checksum(name: 'scope.json'),
        spec_path: path(name: 'checks.rb'), spec_sha256: checksum(name: 'checks.rb'),
        prelude_path: path(name: 'prelude.rb'), prelude_sha256: checksum(name: 'prelude.rb'),
        suite_path: path(name: 'suite.json'), suite_sha256: checksum(name: 'suite.json') }
    end

    def settings
      { process: { role: 'full' }, role: { profile: 'custom', extensions: PACKAGES },
        client: { name: "native-growth-#{Process.pid}" }, api: { enabled: true, bind: '127.0.0.1' },
        logging: { level: 'debug', log_file: path(name: 'daemon.log') },
        data: { adapter: 'sqlite', creds: { database: path(name: 'data/shared.sqlite3') },
                local: { enabled: true, database: path(name: 'data/local.sqlite3') } },
        cache: { driver: 'memory' }, cache_local: { driver: 'memory' },
        gaia: { enabled: false }, llm: { enabled: false }, rbac: { enabled: true },
        codegen: { self_generate: { validation: { syntax_check: true, run_specs: true, llm_review: true } } },
        extensions: { blocked: Gem.loaded_specs.keys.grep(/\Alex-/) - PACKAGES,
                      mind_growth: growth_settings, eval: { enabled: true }, codegen: { enabled: true },
                      exec: { enabled: false, remote_invocable: false, mcp_tools: false } } }
    end

    def growth_settings
      { enabled: true, autonomous_build: true, base_path: path(name: 'workspace'), canary: nil,
        growth_cycle_seconds: 1,
        canary_limits: { max_revisions: 0, max_recovery_attempts: 0, output_tokens: 2048 },
        local_verification: { enabled: true, request: request, repair: { enabled: false } },
        local_adoption: { enabled: false } }
    end
  end
end
