# frozen_string_literal: true

require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe 'Mind Growth with companion extensions' do
  it 'uses the installed verification, review and workflow contracts without enabling external work' do
    versions = { 'lex-exec' => '0.1.15', 'lex-codegen' => '0.2.16', 'lex-eval' => '0.3.20', 'lex-synapse' => '0.4.48',
                 'lex-agentic-learning' => '0.1.17' }
    missing = versions.reject { |name, version| Gem.loaded_specs.key?(name) && Gem.loaded_specs.fetch(name).version >= Gem::Version.new(version) }
    if missing.any?
      expect(File.directory?('.ci-dependencies')).to be(false), "Missing staged companions: #{missing.keys.join(', ')}"
      expect(Legion::Extensions::MindGrowth::Runners::Monitor.review_workflow).to include(measured: false, checks: [], recoveries: [])
      expect(Legion::Extensions::MindGrowth::Helpers::BuildWorkspace.verifier_available?).to be_falsey
      next
    end

    # Keep discovery, settings, local-only policies and approval state in a fresh worker.
    probe = <<~'RUBY'
      require 'legion/logging'
      require 'legion/settings'
      require 'legion/extensions/exec'
      require 'legion/extensions/mind_growth'
      require 'legion/extensions/eval'
      require 'legion/extensions/codegen'
      require 'legion/extensions/synapse/client'
      require 'legion/extensions/agentic/learning/outcome_listener/client'

      approval = Legion::Extensions::MindGrowth::Client.new
      check = Legion::Extensions::MindGrowth::Runners::Monitor
      raise 'workflow is remotely exposed' unless check.definition_for(:review_workflow).slice(:remote_invocable, :mcp_exposed) == { remote_invocable: false, mcp_exposed: false }
      raise 'unexpected workflow result without Data' unless approval.review_workflow[:reason] == :unavailable
      raise 'unexpected evidence without local Apollo' unless approval.review_outcomes[:reason] == :unavailable
      raise 'model must be inactive' if Legion::LLM.started?
      raise 'operational build permission remained closed' unless check.settings[:autonomous_build] == true
      raise 'unexpected scope' unless check.settings[:canary].nil?
      raise 'omitted options fabricated a request' unless check.settings[:approved_build][:request].nil? &&
                                                        check.settings[:local_verification][:request].nil?
      raise 'omitted options fabricated a selection' unless check.settings[:local_adoption][:worker_id].nil?
      raise 'unexpected revision budget' unless check.settings[:canary_limits][:max_revisions] == 1
      raise 'unexpected repository claim' unless approval.review_changes[:checks].empty?
      raise 'disconnected history became independent evidence' unless approval.review_changes(independent_only: true)[:references].empty?
      unavailable = Legion::Extensions::Synapse::Client.new.issue_reviews(tenant_id: nil, since: Time.now.utc, limit: 1)
      raise 'missing route produced a reference' unless !unavailable[:success] && unavailable[:reviews].empty?
      invalid = Legion::Extensions::Eval::Client.new.compare_fixtures(before: {}, candidate: {}, reference: {})
      raise 'missing controls graded' unless !invalid[:success] && !invalid[:executed] && !invalid[:verified] && invalid[:status] == :unassessed
      raise 'change review is remotely exposed' unless check.definition_for(:review_changes).slice(:remote_invocable, :mcp_exposed) == { remote_invocable: false, mcp_exposed: false }
      editor = Legion::Extensions::Codegen::Client.new
      sources = { 'target.rb' => "def state = :pending\n" }
      edit = { path: 'target.rb', before: ':pending', after: ':ready' }
      applied = editor.apply_proposal(sources: sources, edits: [edit])
      raise 'proposal was not applied as data' unless applied[:success] && applied[:sources].fetch('target.rb') == "def state = :ready\n"
      raise 'source was changed' unless sources.fetch('target.rb') == "def state = :pending\n"
      invalid = editor.apply_proposal(sources: sources, edits: [edit.merge(after: 'bad(')])
      raise 'invalid candidate accepted' unless invalid[:reason] == :invalid_syntax

      repeated = { 'target.rb' => "def current = :pending\ndef previous = :pending\n" }
      choices = editor.edit_regions(sources: repeated, edits: [edit], limit: 2)
      raise 'missing alternatives' unless choices[:success] && choices[:match_count] == 2
      raise 'incorrect locations' unless choices[:regions].map { |row| row[:match_line] } == [1, 2]
      last = choices[:regions].last.slice(:path, :before).merge(after: 'def previous = :ready')
      scoped = editor.apply_proposal(sources: repeated, edits: [last])
      raise 'wrong occurrence changed' unless scoped.dig(:sources, 'target.rb') == "def current = :pending\ndef previous = :ready\n"

      calls = { 'target.rb' => "def one\n  read\nend\ndef two\n  read\nend\n" }
      denied = { path: 'target.rb', before: '  read', after: '  next_read' }
      block = editor.edit_regions(sources: calls, edits: [denied], limit: 2)[:regions].last
      statement = editor.statement_regions(sources: calls, region: block, limit: 2)[:statements].first
      raise 'wrong statement offered' unless statement == { id: 'statement_1', line: 5, text: 'read' }
      decision = editor.edit_statement(sources: calls, region: block, statement_id: statement[:id], operation: 'insert_after', code: 'observe')
      change = editor.apply_proposal(sources: calls, edits: [decision.fetch(:edit)])
      raise 'block not preserved' unless change.dig(:sources, 'target.rb') == "def one\n  read\nend\ndef two\n  read\n  observe\nend\n"

      api = Class.new do
        def publish(text)
          raise "unexpected execution #{text}"
        end
      end
      before = { 'target.rb' => "def emit(printer, item)\n  printer.unknown(item)\nend\n" }
      location = { path: 'target.rb', line: 2 }
      target = editor.statement_at(sources: before, **location)
      raise 'wrong location' unless target.dig(:statement, :text) == 'printer.unknown(item)'
      joined = editor.edit_statement(sources: before, region: target[:region], statement_id: target[:statement][:id],
                                     operation: 'replace', code: 'printer.first(item); printer.second(item)')
      raise 'joined statements accepted' if joined[:success]
      changed = editor.edit_statement(sources: before, region: target[:region], statement_id: target[:statement][:id],
                                      operation: 'replace', code: 'printer.publish(item)')
      proposed = editor.apply_proposal(sources: before, edits: [changed.fetch(:edit)]).fetch(:sources)
      reference = { 'target.rb' => "def emit(printer, item)\n  printer.publish item\nend\n" }
      interface = location.merge(receiver: :printer, method: api.public_instance_method(:publish))
      evaluator = Legion::Extensions::Eval::Client.new(public_interface: interface)
      report = evaluator.compare_fixtures(before: before, candidate: proposed, reference: reference)
      review = Legion::Extensions::MindGrowth::Helpers::CandidateReview
      contract = review.contract(method: 'static_public_interface')
      assessment = review.measure(report: report, before: before, candidate: proposed, reference: reference, contract: contract)
      raise 'unsupported control' unless assessment[:assessment_status] == :passed && !report[:executed]

      if Gem.loaded_specs.fetch('lex-codegen').version >= Gem::Version.new('0.2.17') &&
         Gem.loaded_specs.fetch('lex-eval').version >= Gem::Version.new('0.3.24')
        class MeasuredText
          def bytes(value) = value.bytesize
          def symbols(value) = value.length
          def clusters(value) = value.grapheme_clusters.size
        end
        declarations = "class MeasuredText\n  def bytes(value); end\n  def symbols(value); end\n  def clusters(value); end\nend\n"
        program = "def report(counter, value)\n  if value\n    counter.bytes(value)\n  end\nend\n"
        files = { 'target.rb' => program, 'interface.rb' => declarations }
        sample = "e\u0301"
        readings = MeasuredText.public_instance_methods(false).to_h do |name|
          method = MeasuredText.public_instance_method(name)
          [method, { units: method.bind_call(MeasuredText.new, sample) }]
        end
        source = Legion::Extensions::Eval::Helpers::InterfaceEvidence
        evidence = source.new(caller_sha256: Digest::SHA256.hexdigest(program), declarations: declarations,
                              probe_sha256: Digest::SHA256.hexdigest(sample), readings: readings)
        choices = evidence.member_choices
        raise 'unverified declarations' unless source.declared_choices?(declarations: declarations, choices: choices)
        menu = editor.member_edits(sources: files, path: 'target.rb', line: 3, names: choices[:names])
        raise 'wrong member set' unless menu[:choices].keys == %w[clusters symbols]
        repaired = files.merge('target.rb' => program.sub('.bytes(', '.clusters('))
        site = { path: 'target.rb', line: 3, receiver: :counter, method: MeasuredText.public_instance_method(:clusters) }
        verifier = Legion::Extensions::Eval::Client.new(public_interface: site, comparison: 'measured_public_interface',
                                                        fixture_measurements: evidence, measurement_id: evidence.id)
        if Gem.loaded_specs.fetch('lex-eval').version >= Gem::Version.new('0.3.25')
          retained = Legion::Extensions::Eval::Client.new(public_interface: site, comparison: 'measured_public_interface',
                                                          fixture_measurements: evidence, measurement_id: evidence.id, retain_checks: true)
        end
        menu[:choices].each do |name, change|
          candidate = editor.apply_proposal(sources: files, edits: [change]).fetch(:sources)
          result = verifier.compare_fixtures(before: files, candidate: candidate, reference: repaired)
          raise 'invalid measured edit' unless result[:verified] && !result[:executed] && result[:success] == (name == 'clusters')
          next unless retained

          observed = retained.compare_fixtures(before: files, candidate: candidate, reference: repaired)
          raise 'changed static result' unless observed.except(:measures) == result
          failed = result[:success] ? [] : [:public_interface]
          raise 'invalid retained measures' unless source.valid_measures?(measures: observed[:measures], failures: failed)
        end
      end

      validate = Legion::Extensions::Codegen::Runners::Validate
      raise 'invalid source structure' unless validate.validate_structure(path: Dir.pwd)[:valid]
      raise 'invalid source metadata' unless validate.validate_gemspec(path: Dir.pwd)[:valid]
      candidate = Legion::Extensions::Codegen::Runners::FromGap.implement_stub(file_path: 'missing.rb', context: {})
      raise 'code generation started' unless candidate[:reason] == :llm_unavailable

      policy = { codegen: { self_generate: { validation: { llm_review: true, run_specs: false } } } }
      Legion::Settings.with_overlay(**policy) do
        code = File.read('lib/legion/extensions/mind_growth/version.rb')
        review = Legion::Extensions::Eval::Runners::CodeReview.review_generated(code: code, spec_code: nil, context: { source: :mind_growth })
        raise 'missing reviewer approved code' if review[:passed] || review[:verdict] != 'reject'
      end

      root = ARGV.fetch(0)
      Dir.mkdir(File.join(root, 'lex-unprepared'))
      proposal = approval.propose_concept(name: 'lex-unprepared', category: :communication, enrich: false)
      id = proposal.fetch(:proposal).fetch(:id)
      local = { mind_growth: { base_path: root }, exec: { remote_invocable: true, mcp_tools: true } }
      Legion::Settings.with_overlay(extensions: local) do
        raise 'ordinary fleet availability changed' unless Legion::Extensions::Exec.remote_invocable? && Legion::Extensions::Exec.mcp_tools?
        raise 'unreviewed build admitted' unless approval.build_approved_extension(proposal_id: id)[:error] == :not_approved
        approval.approve_proposal(proposal_id: id)
        item = Legion::Extensions::MindGrowth::Runners::Proposer.get_proposal_object(id)
        workspace = Legion::Extensions::MindGrowth::Helpers::BuildWorkspace
        allowed = workspace.new.prepare(proposal: item, writing: true, require_review: true)
        raise 'approved local scope refused' unless allowed[:success] && allowed[:path] == File.realpath(root)
        denied = workspace.new.prepare(proposal: item, base_path: File.dirname(root), writing: true, require_review: true)
        raise 'outside local scope admitted' unless denied[:success] == false && denied[:error] == :invalid_base_path
        result = approval.validate_proposal(proposal_id: id, verify_project: true)
        raise "unprepared project accepted #{result.inspect}" unless result.dig(:project, :error) == :invalid_project
        raise 'verification promoted a proposal' unless approval.build_status(proposal_id: id)[:status] == :approved
        raise 'preflight wrote a scaffold' unless Dir.empty?(File.join(root, 'lex-unprepared'))
      end
    RUBY

    Dir.mktmpdir('mind-growth-validation', Etc.systmpdir) do |dir|
      environment = { 'HOME' => dir, 'LEGION_DNS_BOOTSTRAP' => 'false', 'RACK_ENV' => 'test' }
      _, error, status = Open3.capture3(environment, RbConfig.ruby, '-rbundler/setup', '-Ilib', '-e', probe, dir)
      expect(status).to be_success, error
    end
  end
end
