# frozen_string_literal: true

# Permanent integration child. Prior approval/comparison and the confirmation
# panel are explicit upstream fixtures, not earned scores. Adoption, cold
# recovery, retention, the next Eval child, request production, scoped editor,
# proposal publication and observation-based confirmation all use real consumers.
require 'bundler/setup'
require 'tmpdir'
require 'etc'
require 'digest/sha2'
require 'fileutils'
require 'rbconfig'
require 'socket'
require 'legion/json'
require 'legion/settings'
require 'legion/extensions/codegen'
require 'legion/extensions/eval'
require 'legion/extensions/mind_growth/helpers/candidate_repair'
require 'legion/extensions/mind_growth/helpers/candidate_verification'
require 'legion/extensions/mind_growth/helpers/local_adoption'
require 'legion/extensions/mind_growth/helpers/retained_repair_use'
require 'legion/extensions/mind_growth/helpers/retention_decision'
require 'legion/extensions/mind_growth/helpers/successor_worker'
require 'legion/extensions/mind_growth/helpers/successor_settings'
require_relative '../cold_handoff/fixture'

def sha(value:) = Digest::SHA256.hexdigest(value)

def cold_probe(worker:, fixture:)
  parent, child = UNIXSocket.pair
  script = File.expand_path('../cold_handoff/probe_worker.rb', __dir__)
  pid = Process.spawn(worker.send(:worker_environment), RbConfig.ruby, script, 3 => child,
                      unsetenv_others: true, close_others: true, in: File::NULL)
  child.close
  channel = Legion::Extensions::MindGrowth::Helpers::SuccessorWorker::Channel.new(socket: parent)
  channel.write(root: fixture.root, profile: worker.send(:profile), job: fixture.probe_job,
                parent: fixture.probe_parent, connected: false)
  message = channel.read
  _, status = Process.waitpid2(pid)
  raise "cold probe failed: #{message.inspect}" unless status.success?

  message.fetch(:result).merge(pid: message.fetch(:pid))
ensure
  parent&.close
  child&.close unless child&.closed?
end

def confirmation_boundary(root:, enrollment:, winner:)
  cases = (1..20).map { |index| "p#{index.to_s.rjust(2, '0')}" }
  rule = {
    schema_version: 1, native_path: { sealed_case_ids: %w[c07 c19 c31], min_case_lead: 1 },
    winner_confirmation: { planned: true, additional_case_ids: cases, min_case_lead_per_control: 2,
                           protected_losses_allowed: 0, blind_assignment: true },
    assistance_cost_bounds: { max_output_tokens: 65_536, max_revisions: 1 },
    decisions: { decline_reasons: %w[margin_missed regression bounds_exceeded],
                 defer_reasons:   %w[panel_unavailable_at_freeze incomplete_evidence execution_uncertain] }
  }
  rule_path = File.join(root, 'confirmation-rule.json')
  File.write(rule_path, Legion::JSON.dump(rule))
  rule_pin = { path: rule_path, sha256: Digest::SHA256.file(rule_path).hexdigest }
  materials = { rule: rule, rule_pin: rule_pin, cases: nil, package_root: root, manifest: {}, feature_set: 'mind_growth_context_v1' }
  Legion::Extensions::MindGrowth::Helpers::SuccessorEnrollment.define_singleton_method(:retention_materials) do |enrollment:|
    raise 'unexpected confirmation contract' unless enrollment[:trial_id] == 'retained-use-prior'

    materials
  end
  panel = {
    success: true, status: :scored, parent: winner.fetch(:parent), trial_id: enrollment[:trial_id],
    reference: { kind: 'successor_confirmation', id: sha(value: 'panel'), record_sha256: sha(value: 'panel-record') },
    rule: rule, rule_pin: rule_pin,
    case_results: cases.each_with_index.map do |case_id, index|
      { case_id: case_id, subject_passed: true, g0_passed: index < 18, unchanged_passed: index < 18, protected_losses: 0 }
    end,
    implementations: {
      subject:   { reference: winner[:reference], sha256: winner[:candidate_sha256] },
      g0:        { reference: { kind: 'repair_generation', arm_id: 'upstream-g0' }, sha256: sha(value: 'upstream-g0') },
      unchanged: { reference: { kind: 'unchanged', arm_id: 'upstream-unchanged' }, sha256: sha(value: 'upstream-unchanged') }
    },
    native: { plan_id: sha(value: 'panel-plan'), scorecard_id: sha(value: 'panel-scorecard'),
              decision_id: sha(value: 'panel-decision'), status: 'win' },
    costs: { output_tokens: 1000, max_output_tokens: 500, max_revisions: 1, provider_calls: 20 }
  }
  confirmation = Object.new
  confirmation.define_singleton_method(:advance) { |**| { success: true, status: :complete } }
  confirmation.define_singleton_method(:read) { |**| panel }
  Legion::Extensions::MindGrowth::Helpers::SuccessorConfirmation.define_singleton_method(:new) do |root:|
    raise 'unexpected confirmation workspace' unless root == materials[:package_root]

    confirmation
  end
end

def next_request(root:, loaded:, source:, path:, objective:)
  scope = { source: 'operator', repository: 'LegionIO/lex-mind-growth', base_revision: 'c' * 40,
            objective: objective, files: [{ path: path, sha256: sha(value: source) }] }
  checks = <<~RUBY
    RSpec.describe('retained feedback next task') do
      let(:repairer) do
        Class.new do
          include Legion::JSON::Helper
          include Legion::Extensions::MindGrowth::Helpers::RevisionFeedback
        end.new.tap do |instance|
          instance.instance_variable_set(:@parent, {})
          instance.instance_variable_set(:@feedback, { failed: ['next-check'] })
          instance.instance_variable_set(:@scope, {})
          instance.instance_variable_set(:@limits, { input_bytes: 131_072 })
        end
      end
      let(:input) { Legion::JSON.load(repairer.send(:feedback_input, context: { task: 'next' })) }
      it('carries the next repair marker') { expect(input[:followup_mark]).to eq('s2') }
      it('preserves the retained behavior') { expect(input[:revision_mark]).to eq('s1') }
      it('preserves the counterexample') { expect(input[:counterexample]).to eq(failed: ['next-check']) }
    end
  RUBY
  source_root = File.join(File.dirname(loaded.fetch(:selected_manifest_path)), "generation-#{loaded.fetch(:generation_id)}")
  request = { mode: 'baseline', source_layout: 'canonical', trial_id: 'retained-use-next', run_id: 'first',
              source_root: source_root, path: path, selected_baseline: loaded.fetch(:reference) }
  { scope: Legion::JSON.dump(scope), spec: checks, prelude: "require 'legion/json/helper'\n" }.each do |name, bytes|
    filename = File.join(root, "#{name}.rb")
    File.write(filename, bytes)
    request[:"#{name}_path"] = filename
    request[:"#{name}_sha256"] = sha(value: bytes)
  end
  rows = (1..3).map do |index|
    native = "./spec/generated_spec.rb[1:#{index}]"
    { check_id: "next.#{index}", native_rspec_id: native, opaque_example_id: sha(value: Legion::JSON.dump([request[:spec_sha256], native])) }
  end
  mapping = { schema_version: 1, source_sha256: sha(value: source), spec_sha256: request[:spec_sha256], prelude_sha256: request[:prelude_sha256],
              verifier_sha256: request[:spec_sha256], case_manifest_sha256: request[:scope_sha256],
              required_example_count: 3, required_pending: 0, required_suite_errors: 0, required_checks: rows }
  bytes = Legion::JSON.dump(mapping)
  request[:suite_path] = File.join(root, 'suite.json')
  request[:suite_sha256] = sha(value: bytes)
  File.write(request[:suite_path], bytes)
  [request, scope]
end

helpers = Legion::Extensions::MindGrowth::Helpers
summary = nil
Dir.mktmpdir('retained-prior-', Etc.systmpdir) do |prior_dir|
  prior_root = File.realpath(prior_dir)
  route = { provider: 'vllm', instance: 'fixture-instance', model: 'fixture-model' }
  validation = { syntax_check: true, run_specs: true, llm_review: true, review_k: 1,
                 review_models: [route.merge(maximum_attempts: 1, max_tokens: 2048)] }
  review_receipt = {
    passed: true, recommendation: 'approve',
    metadata: { request_id: 'upstream-fixture-review', routing: route, stop: { reason: 'end_turn' },
                output_limit: { requested_max_tokens: 2048, effective_max_tokens: 2048 }, tokens: { output: 32 } }
  }
  fixture = Legion::Settings.with_overlay(codegen: { self_generate: { validation: validation } }) do
    Legion::Extensions::MindGrowth::SpecSupport::ColdHandoffFixture.build(
      root: prior_root, worker_id: 'retained-use', review_receipt: review_receipt
    )
  end
  Legion::Settings.with_overlay(extensions: { mind_growth: fixture.manager_settings },
                                codegen:    { self_generate: { validation: validation } }) do
    adoption = helpers::LocalAdoption.new
    baseline = adoption.select(verification_id: fixture.v_b_id)
    raise "baseline selection failed: #{baseline.inspect}" unless baseline[:success]

    fixture.record_baseline!(selection: baseline)
    baseline_manifest = File.binread(fixture.baseline_manifest_path)
    worker = helpers::SuccessorWorker.new(root: prior_root)
    probe = cold_probe(worker: worker, fixture: fixture)
    raise "baseline invocation failed: #{probe.inspect}" unless probe.dig(:probe, :success)

    fixture.complete_successor!(baseline: probe)
    successor = adoption.select(verification_id: fixture.v_s_id)
    raise "successor selection failed: #{successor.inspect}" unless successor[:success]

    recovery = nil
    expected = %i[activation_recorded rolled_back original_behavior_restored]
    expected.each do |reason|
      recovery = worker.resume(selection: adoption.pending_selection)
      raise "cold recovery failed: #{recovery.inspect}" unless recovery[:success] && recovery[:reason] == reason
    end
    raise 'baseline archive changed during recovery' unless File.binread(fixture.baseline_manifest_path) == baseline_manifest

    enrollment = { trial_id: 'retained-use-prior', package_root: nil, package_sha256: nil, route: route }
    winner = helpers::SuccessorOutcome.new(root: prior_root).winner(parent: fixture.parent)
    raise "upstream fixture is not readable: #{winner.inspect}" unless winner[:success] && winner[:promotable]

    confirmation_boundary(root: prior_root, enrollment: enrollment, winner: winner.merge(parent: fixture.parent))
    Legion::Settings.with_overlay(extensions: { mind_growth: { local_verification: { enrollment: enrollment } } }) do
      retained = helpers::RetentionDecision.advance(root: prior_root, enrollment: enrollment, recovery: recovery)
      raise "retention failed: #{retained.inspect}" unless retained[:success] && retained[:decision] == 'retained'

      require 'legion/extensions/mind_growth/helpers/canary'
      loaded = helpers::LocalAdoption.loaded
      raise 'ordinary discovery did not load the retained worker' unless loaded&.dig(:loaded) && loaded[:worker_store_path] == prior_root

      authenticated = helpers::RetainedRepairUse.authenticate(root: prior_root)
      raise 'retained decision could not authenticate its selected source' unless authenticated && authenticated[:snapshot][:reference] == loaded[:reference]

      path = fixture.class::FEEDBACK
      source = authenticated[:snapshot][:sources].fetch(path)
      statement = fixture.class::AFTER_FEEDBACK
      raise 'retained source did not contain its approved behavior' unless source.scan(statement).one?

      Dir.mktmpdir('retained-next-', Etc.systmpdir) do |next_dir|
        next_root = File.realpath(next_dir)
        objective = 'Carry the next repair marker while preserving the retained marker and counterexample.'
        request, scope = next_request(root: next_root, loaded: loaded, source: source, path: path, objective: objective)
        repair_scope = { path: path, source_sha256: sha(value: source), task: objective,
                         statements: [{ method: 'feedback_input', line: source.lines.index { |line| line.strip == statement } + 1,
                                        sha256: sha(value: statement) }] }
        policy = fixture.repair.merge(scope: repair_scope)
        next_settings = {
          enabled: true, autonomous_build: true, base_path: next_root, canary: scope, canary_limits: fixture.limits,
          local_verification: { enabled: true, input_action: 'dispatch', request: request, repair: policy, enrollment: nil, successor: nil }
        }
        host_settings = next_settings.except(:canary, :local_verification).merge(local_verification: { enrollment: nil, successor: nil })
        Legion::Settings.with_overlay(extensions: { mind_growth: host_settings }) do
          helpers::SuccessorSettings.with_job(job: next_settings) do
            measured = helpers::CandidateVerification.new.verify(request: request, canary: nil)
            raise "next native baseline failed to measure: #{measured.inspect}" unless measured[:success] && measured[:assessment_status] == :failed

            parent = { kind: 'evaluation', id: measured.fetch(:evaluation_id) }
            proof = helpers::CandidateVerification.new.execution_evidence(**parent)
            raise 'next parent did not preserve the selected retained source' unless proof&.dig(:selected_baseline, :reference) == loaded[:reference]
            raise "unexpected native counts: #{proof[:counts].inspect}" unless proof[:counts] == { examples: 3, failures: 1, pending: 0 }

            measurement_pid = proof.dig(:execution, :stages, :specs, :evidence, :pid)
            raise 'baseline did not execute in a real Eval child' unless measurement_pid.is_a?(Integer) && measurement_pid != Process.pid

            edit = { path: path, before: statement,
                     after: "data = context.merge(counterexample: @feedback, revision_mark: 's1', followup_mark: 's2')" }
            reply = { valid: true, data: { edits: [edit] }, raw: Legion::JSON.dump({ edits: [edit] }),
                      metadata: { request_id: 'retained-use-request', routing: { provider: 'unit', instance: nil, model: 'unit-model' },
                                  output_limit: { requested_max_tokens: 2048, effective_max_tokens: 2048 },
                                  stop: { reason: 'end_turn' }, tokens: { output: 32 } } }
            calls = []
            router = Object.new
            router.define_singleton_method(:llm_connected?) { true }
            router.define_singleton_method(:llm_structured) do |**arguments|
              calls << arguments
              raise 'spent repair was sent twice' unless calls.one?

              reply
            end
            repair = helpers::CandidateRepair.new(router: router)
            result = repair.advance(parent: parent)
            raise "native repair publication failed: #{result.inspect}" unless result[:success] && result[:status] == :revision_generated

            delivered = Legion::JSON.load(calls.fetch(0).fetch(:messages).fetch(0).fetch(:content))
            raise 'retained effect did not reach the provider boundary' unless delivered[:revision_mark] == 's1'

            use = Legion::JSON.load(File.binread(File.join(prior_root, 'retention-use-confirmed.json')))
            raise 'use was not bound to the published repair' unless use[:next_repair_generation_id] == result[:generation_id] &&
                                                                     use[:retained_generation_id] == loaded[:generation_id] &&
                                                                     use[:next_root] == next_root && use[:native_request_id] == 'retained-use-request'
            raise 'invoked bytes differ from the retained source' unless use[:invocation_sha256] == sha(value: source)

            discarded = helpers::RetainedRepairUse.new
            discarded.capture_input do
              packet = helpers::Canary.new.verification_request_input(parent: parent, scope: repair_scope)
              packet.merge(input: "#{packet[:input]}\n")
            end
            discarded.observe_reply(reply: reply)
            published = Legion::JSON.load(File.binread(File.join(next_root, result[:artifact])))
            raise 'discarded retained output earned use evidence' if discarded.evidence(proposal: published, next_root: next_root)

            replay = helpers::CandidateRepair.new(router: router).advance(parent: parent)
            raise "saved proposal did not resume: #{replay.inspect}" unless replay[:success] && replay[:status] == :revision_ready && calls.one?
            raise 'baseline archive changed during retained use' unless File.binread(fixture.baseline_manifest_path) == baseline_manifest

            summary = { use: use[:status], provider_calls: calls.size, delivered_revision: delivered[:revision_mark],
                        baseline_counts: proof[:counts], measurement_pid: measurement_pid, producer_pid: Process.pid,
                        next_generation: result[:generation_id], confirmed_generation: use[:next_repair_generation_id],
                        invoked_sha256: use[:invocation_sha256], retained_sha256: sha(value: source) }
          end
        end
      end
    end
  end
end
puts Legion::JSON.dump(summary)
