# frozen_string_literal: true

require 'digest'
require 'legion/json'

module NativeGrowthIntegration
  # Independent assertions over real daemon output. Constructing this object
  # cannot create evaluation, approval, selection, or model evidence.
  class Contract
    VERIFY = 'Legion::Extensions::MindGrowth::Helpers::CandidateVerification'
    EVAL = 'Legion::Extensions::Eval::Runners::CodeReview'

    def initialize(configuration:, pid:, growth_root:, **)
      @configuration = configuration
      @pid = pid
      @growth_root = growth_root
    end

    def check(record:, rows:, **)
      require_true(rows.none? { |row| row[:event] == 'unexpected_model_call' }, 'unexpected model request')
      startup = rows.find { |row| row[:startup] && row[:pid] == @pid }&.fetch(:startup)
      require_true(startup && startup[:ready] && startup[:role] == 'full', 'full native host did not become ready')
      require_true(File.realpath(startup.fetch(:growth_path)) == @growth_root, 'host loaded another Growth source')
      identity(record: record)
      execution(record: record)
      native_returns(record: record, rows: rows)
      { evaluation_id: record[:evaluation_id], worker_pid: @pid,
        child_pid: record.dig(:evaluation, :stages, :specs, :evidence, :pid), counts: record[:counts],
        source_sha256: digest(@configuration.source), spec_sha256: digest(@configuration.checks),
        loaded_sources: rows.select { |row| row[:source_path] }.map { |row| row.slice(:owner, :source_path, :source_sha256) }.uniq }
    end

    private

    def require_true(value, message)
      raise "Native integration failed: #{message}" unless value
    end

    def digest(bytes) = Digest::SHA256.hexdigest(bytes)
    def identity_digest(value) = digest(Legion::JSON.dump(value))

    def identity(record:)
      require_true(record[:classification] == 'independent_baseline', 'wrong evidence origin')
      require_true(record[:evaluation_id] == identity_digest(record.except(:evaluation_id)), 'invalid record identity')
      require_true(record.fetch(:binding).fetch(:request) == @configuration.request, 'request does not match startup input')
      require_true(record.fetch(:binding).fetch(:scope) == @configuration.scope, 'scope does not match frozen input')
      expected = { @configuration.request.fetch(:path).to_sym => @configuration.source }
      require_true(record.fetch(:input_sources) == expected, 'evaluated different source bytes')
    end

    def execution(record:)
      stage = record.fetch(:evaluation).fetch(:stages).fetch(:specs)
      evidence = stage.fetch(:evidence)
      expected = if @configuration.enrolled?
                   enrolled_counts(record: record, evidence: evidence)
                 else
                   { examples: 3, failures: 1, passed: 2, pending: 0, errors: 0 }
                 end
      require_true(stage[:passed] == false && stage[:exit_code] == 1, 'fixture did not genuinely fail')
      require_true(evidence[:counts] == expected, 'missing, pending, or unexpected examples')
      require_true(evidence[:pid].is_a?(Integer) && evidence[:pid].positive? && evidence[:pid] != @pid, 'no independent child')
      require_true(evidence[:code_sha256] == digest(@configuration.code), 'wrong executed code')
      require_true(evidence[:spec_sha256] == digest(@configuration.checks), 'wrong independent checks')
      require_true(evidence[:evidence_sha256] == identity_digest(evidence.except(:evidence_sha256)), 'invalid execution evidence')
    end

    def enrolled_counts(record:, evidence:)
      require_true(record.dig(:binding, :repair, :enabled) == false, 'enrolled generation was not disabled')
      require_true(Dir.glob(@configuration.path(name: 'workspace/repair-*.json')).empty?, 'unexpected enrolled proposal')
      request = @configuration.request
      snapshot = evidence.fetch(:source_snapshot)
      require_true(snapshot[:target_path] == request[:path] && snapshot[:setup_sha256] == request[:prelude_sha256], 'wrong canonical loader')
      suite = Legion::JSON.load(File.read(request[:suite_path]))
      groups = suite.fetch(:qualification_partition)
      checks = suite.fetch(:required_checks).to_h { |row| [row[:opaque_example_id], row[:check_id]] }
      actual = evidence.fetch(:examples).group_by { |row| row[:status] }
      %w[passed failed].each do |status|
        ids = actual.fetch(status).map { |row| checks.fetch(row[:id]) }
        expected = groups.fetch(status == 'passed' ? :guard_check_ids : :omission_check_ids)
        require_true(ids.sort == expected.sort, 'unexpected enrolled baseline vector')
      end
      { examples: 12, failures: 4, passed: 8, pending: 0, errors: 0 }
    end

    def native_returns(record:, rows:)
      evaluated = rows.select { |row| row[:owner] == EVAL && row[:method] == 'evaluate_behavior' }
      verified = rows.select { |row| row[:owner] == VERIFY && row[:method] == 'verify' }
      require_true(evaluated.size == 1 && verified.size >= 2, 'no native evaluation plus durable replay')
      (evaluated + verified).each { |row| scheduled(row: row) }
      code = @configuration.code
      require_true(evaluated.first[:arguments] == { code: code, spec_code: @configuration.checks }, 'wrong native Eval arguments')
      require_true(evaluated.first[:result] == record.fetch(:evaluation), 'native Eval and record disagree')
      expected = { success: true, status: 'baseline_recorded', evaluation_id: record[:evaluation_id], approved: false }
      require_true(verified.all? { |row| row.fetch(:result).slice(*expected.keys) == expected }, 'replay changed outcome or granted approval')
      require_true(verified.map { |row| row.fetch(:record_sha256) }.uniq.size == 1, 'replay changed immutable record bytes')
    end

    def scheduled(row:)
      paths = row.fetch(:callers).map { |entry| entry.fetch(:path) }
      require_true(row[:pid] == @pid && paths.any? { |path| path.end_with?('/legion/runner.rb') } &&
                   paths.any? { |path| path.end_with?('/extensions/actors/every.rb') }, 'operation bypassed native actor/runner')
    end
  end
end
