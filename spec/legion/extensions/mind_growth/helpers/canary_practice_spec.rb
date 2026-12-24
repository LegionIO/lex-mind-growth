# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::CanaryPractice do
  let(:client) { Legion::Extensions::MindGrowth::Client.new }
  let(:editor) { double('local source editor') }
  let(:evaluator) { double('independent reviewer') }
  let(:contract) do
    { method:       'static_public_interface',
      requirements: { scope: 'Keep the authorized path.', syntax: 'Use valid Ruby.',
                      call_preserved: 'Preserve guards.', public_interface: 'Use the supported API.' } }
  end
  let(:path) { 'report.rb' }
  let(:line) { 'printer.output(text)' }
  let(:source) { "def report\n  #{line}\nend\n" }
  let(:answer) { 'printer.display(text)' }
  let(:location) { { path: path, line: 2 } }
  let(:region) { { id: 'region_1', path: path, first_line: 1, match_line: 2, last_line: 3, before: source.chomp } }
  let(:point) { { id: 'statement_1', line: 2, text: line } }
  let(:literal) { { path: path, before: line, after: answer } }
  let(:statement) { { statement_id: point[:id], operation: 'replace', code: answer } }
  let(:scope) do
    { repository: 'example/repo', source: 'operator', base_revision: 'a' * 40, objective: 'Fix the failing call.',
      files: [{ path: path, sha256: Digest::SHA256.hexdigest(source) }], location: location, comparison: contract[:method] }
  end
  let(:settings) { { enabled: true, autonomous_build: true, base_path: @root, canary: scope } }
  let(:old_case) { 'b' * 64 }
  let(:reference) { { path => "independent review\n" } }
  let(:private_api) { location.merge(receiver: :printer, method: String.public_instance_method(:display)) }
  let(:local) { Legion::Extensions::MindGrowth::Client.new(public_interface: private_api) }

  around do |example|
    Dir.mktmpdir('practice', Etc.systmpdir) do |dir|
      @root = File.realpath(dir)
      Dir.mkdir(File.join(@root, 'source'))
      File.write(File.join(@root, 'source', path), source)
      File.write(File.join(@root, 'source', 'prior.rb'), "read_setting\n")
      Legion::Settings.with_overlay(extensions: { mind_growth: settings }) { example.run }
    end
  end

  before do
    stub_const('Legion::Extensions::Codegen::Client', Class.new)
    stub_const('Legion::Extensions::Eval::Client', Class.new)
    allow(Legion::Extensions::Codegen::Client).to receive(:new).and_return(editor)
    allow(Legion::Extensions::Eval::Client).to receive(:new).and_return(evaluator)
    allow(evaluator).to receive(:comparison_contract) do |method:|
      { 'static_fixture_checks' => Legion::Extensions::MindGrowth::Helpers::CandidateReview::LEGACY,
        contract[:method]       => contract }[method]
    end
    allow(editor).to receive(:statement_at).with(sources: { path => source }, **location)
                                           .and_return(success: true, region: region, statement: point)
    allow(editor).to receive(:edit_statement) do |code:, **|
      { success: true, edit: { path: path, before: region[:before], after: region[:before].sub(line, code) } }
    end
    allow(editor).to receive(:apply_proposal) do |sources:, edits:|
      change = edits.first
      target = change[:path]
      updated = sources.fetch(target).sub(change[:before], change[:after])
      { success: true, sources: sources.merge(target => updated) }
    end
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |schema:, **|
      fields = schema.dig(:schema, :properties, :edits, :items, :properties)
      reply(fields.key?(:statement_id) ? statement : literal)
    end
  end

  def reply(edit)
    { valid: true, data: { edits: [edit] }, metadata: { stop: { reason: :end_turn } } }
  end

  def store(name, record)
    File.write(File.join(@root, "#{name}.json"), Legion::JSON.dump(record))
  end

  def previous(text:, original: nil, failure: 'isolated_settings', repo: scope[:repository], offset: 0, identity: old_case, **extra)
    identifier = Digest::SHA256.hexdigest(Legion::JSON.dump([identity, { 'prior.rb' => "#{text}\n" }]))
    common = { case_id: identity, candidate_id: identifier, original_candidate_id: original }
    grade = common.merge(assessment_status: 'failed', failed_checks: [failure], method: 'static_fixture_checks',
                         assessment_reason: 'static_fixture_checks', executed: false)
    store("assessment-#{identifier}", grade.merge(extra))
    edit = { path: 'prior.rb', before: 'read_setting', after: text }
    proposal = common.merge(repository: repo, files: ['prior.rb'], evidence: { source: 'operator' },
                            base_revision: 'b' * 40, status: 'proposed', activated: false, verified: false, edits: [edit])
    proposal[:original_failed_checks] = ['isolated_settings'] if original
    store("#{original ? 'revision' : 'candidate'}-#{identity}", proposal)
    store("#{'revision-' if original}attempt-#{identity}", common.merge(started_at: Time.now.utc.to_i - offset))
    identifier
  end

  def pair(**)
    first = previous(text: 'lookup', offset: 60)
    [first, previous(text: 'read_setting_again', original: first, **)]
  end

  def measure(files, passed:, **checks)
    grades = contract[:requirements].keys.to_h { |label| [label, true] }.merge(checks)
    { passed: passed, status: passed ? :passed : :failed, checks: grades,
      source_digests: files.transform_values { |text| Digest::SHA256.hexdigest(text) } }
  end

  def compare
    passed = measure({ path => source.sub(line, answer) }, passed: true)
    { method: contract[:method], status: :passed, success: true, verified: true, executed: false,
      before: measure({ path => source }, passed: false, public_interface: false), candidate: passed,
      reference: measure(reference, passed: true) }
  end

  it 'changes the actual editing operation after two measured attempts on one earlier case' do
    expect(client.growth_status[:canary]).not_to have_key(:decision)
    ids = pair
    expect(Legion::LLM).not_to have_received(:structured)
    result = client.run_growth_cycle.fetch(:canary)
    decision = result.fetch(:decision)
    expect(decision).to include(strategy: 'statement', comparison: contract[:method], location: location)
    record = decision.fetch(:practice)
    expect(record).to include(cases: 1, attempts: 2, failures: 2, target: 'literal', focus: 'isolated_settings')
    expect(record[:sources].map { |row| row[:candidate_id] }).to eq(ids)
    expect(Legion::LLM).to have_received(:structured).once do |schema:, messages:, **|
      fields = schema.dig(:schema, :properties, :edits, :items, :properties)
      expect(fields.dig(:statement_id, :enum)).to eq([point[:id]])
      expect(fields.dig(:operation, :enum)).to eq(['replace'])
      input = Legion::JSON.load(messages.last[:content])
      expect(input).to include(statement: point, location: location, previous_outcomes: include(cases: 1, attempts: 2))
      expect(input.to_s).not_to include('display', 'prior.rb', 'lookup', 'independent review', *ids)
    end

    allow(evaluator).to receive(:compare_fixtures).and_return(compare)
    expect(local.compare_candidate(reference: reference)).to include(assessment_status: :passed, success: true)
    expect(Legion::Extensions::Eval::Client).to have_received(:new).with(public_interface: private_api).once
    cold = Legion::Extensions::MindGrowth::Client.new
    expect(cold.growth_status[:canary]).to include(assessment_status: :passed, generated: false, decision: decision)
    expect(cold.run_growth_cycle).to include(status: 'task.skipped')
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'preserves the ordinary operation when there is no relevant history' do
    before = client.run_growth_cycle.fetch(:canary)
    expect(before[:decision]).to eq(comparison: contract[:method], location: location, strategy: 'literal')
    pair
    expect(client.growth_status.dig(:canary, :decision)).to eq(before[:decision])
    expect(Legion::LLM).to have_received(:structured).once do |schema:, messages:, **|
      expect(schema.dig(:schema, :properties, :edits, :items, :properties).keys).to contain_exactly(:path, :before, :after)
      expect(Legion::JSON.load(messages.last[:content])).not_to have_key(:previous_outcomes)
    end
  end

  context 'when the approved manifest includes separate Ruby declarations' do
    let(:declaration_path) { 'context/receiver.rb' }
    let(:declaration) { "class Printer\n  def display(value)\n  end\n  def reset\n  end\nend\n" }
    let(:context_file) { File.join(@root, 'source', declaration_path) }
    let(:files) { { path => source, declaration_path => declaration } }

    before do
      Dir.mkdir(File.dirname(context_file))
      File.write(context_file, declaration)
      scope[:files] << { path: declaration_path, sha256: Digest::SHA256.hexdigest(declaration) }
      allow(editor).to receive(:statement_at).with(sources: files, **location)
                                             .and_return(success: true, region: region, statement: point)
    end

    def expect_context
      expect(Legion::LLM).to have_received(:structured).once do |messages:, schema:, **|
        input = Legion::JSON.load(messages.last[:content])
        expect(input[:caller_context]).to eq(declaration_path.to_sym => declaration)
        expect(input[:statement]).to eq(point)
        expect(input.to_s).not_to include('independent review', 'prior.rb', source)
        edits = schema.dig(:schema, :properties, :edits)
        expect(edits[:maxItems]).to eq(1)
        expect(edits.dig(:items, :properties, :path, :enum)).to eq([path]) unless edits.dig(:items, :properties, :statement_id)
      end
      expect(File.read(context_file)).to eq(declaration)
      expect(client.growth_status[:canary]).to include(files: [path], generated: false)
    end

    it 'provides the other approved files as read-only context for the literal decision' do
      expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
      expect_context
    end

    context 'with a receiver using two positional arguments and a keyword' do
      let(:line) { 'inventory.book(sku, qty, zone: depot)' }
      let(:answer) { 'inventory.reserve(sku, qty, zone: depot)' }
      let(:declaration) { "class Inventory\n  def reserve(item, amount, zone:)\n  end\n  def lookup(item)\n  end\nend\n" }

      it 'gives the statement strategy the same read-only context' do
        pair
        expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('statement')
        expect_context
      end
    end

    it 'refuses a literal edit to a declaration regardless of the requested schema' do
      allow(Legion::LLM).to receive(:structured).and_return(reply({ path: declaration_path, before: 'reset', after: 'other' }))
      expect(client.run_growth_cycle).to include(error: :outside_scope)
      expect(File.read(context_file)).to eq(declaration)
      expect(Dir.glob('candidate-*.json', base: @root)).to be_empty
    end

    it 'declines a reply if approved declarations changed during inference' do
      allow(Legion::LLM).to receive(:structured) do
        File.write(context_file, declaration.sub('display', 'unknown'))
        reply(literal)
      end
      expect(client.run_growth_cycle).to include(error: :stale_scope)
      expect(Dir.glob('candidate-*.json', base: @root)).to be_empty
    end
  end

  it 'does not let a different approved interface silently overwrite an earlier verdict' do
    client.run_growth_cycle
    allow(evaluator).to receive(:compare_fixtures).and_return(compare)
    expect(local.compare_candidate(reference: reference)).to include(success: true)
    other = Legion::Extensions::MindGrowth::Client.new(public_interface: private_api.merge(method: String.public_instance_method(:reverse)))
    expect(other.compare_candidate(reference: reference)).to include(success: false, reason: :conflicting_comparison)
    expect(local.compare_candidate(reference: { path => 'different source' })).to include(reason: :conflicting_comparison)
    expect(client.growth_status.dig(:canary, :assessment_status)).to eq(:passed)
  end

  context 'with a rejected original and one approved revision' do
    let(:settings) { super().merge(canary_limits: { max_revisions: 1 }) }
    let(:first) { 'printer.show(text)' }
    let(:rejection) do
      candidate = measure({ path => source.sub(line, first) }, passed: false, public_interface: false)
      compare.merge(candidate: candidate, success: false, status: :failed)
    end

    before do
      allow(Legion::LLM).to receive(:structured).and_return(reply(literal.merge(after: first)), reply(literal))
      allow(evaluator).to receive(:compare_fixtures).and_return(rejection, compare)
      @original = client.run_growth_cycle.fetch(:canary)
      expect(local.compare_candidate(reference: reference)).to include(assessment_status: :failed)
      @revised = client.run_growth_cycle.fetch(:canary)
      expect(@revised).to include(original_candidate_id: @original[:candidate_id], assessment_status: :pending)
    end

    def replace_grade(candidate, **attributes)
      name = "assessment-#{candidate.fetch(:candidate_id)}"
      grade = Legion::JSON.load(File.read(File.join(@root, "#{name}.json")))
      store(name, grade.merge(attributes))
    end

    it 'binds the first revision comparison to the initial method and exact reference bytes' do
      other = Legion::Extensions::MindGrowth::Client.new(public_interface: private_api.merge(method: String.public_instance_method(:reverse)))
      denied = { success: false, reason: :conflicting_comparison, assessment_status: :unassessed }
      expect(other.compare_candidate(reference: reference)).to include(denied)
      expect(local.compare_candidate(reference: { path => 'changed reference' })).to include(denied)
      expect(evaluator).to have_received(:compare_fixtures).once
      expect(client.growth_status[:canary]).to include(assessment_status: :pending, effect: :unassessed)
      expect(local.compare_candidate(reference: reference)).to include(success: true, effect: :resolved)
      expect(client.growth_status[:canary]).to include(assessment_status: :passed, effect: :resolved)
      expect(Legion::LLM).to have_received(:structured).twice
    end

    it 'refuses a changed control or missing control on restart even when the stored revision passed' do
      expect(local.compare_candidate(reference: reference)).to include(assessment_status: :passed)
      ['b' * 64, 'invalid', nil].each do |control|
        replace_grade(@revised, control_id: control)
        expect(client.growth_status[:canary]).to include(assessment_status: :unassessed, effect: :unassessed)
      end
      replace_grade(@original, control_id: nil)
      expect(client.growth_status[:canary]).to include(assessment_status: :unassessed, candidate_id: @original[:candidate_id])
      expect(client.run_growth_cycle).to include(status: 'task.skipped')
      expect(Legion::LLM).to have_received(:structured).twice
    end

    it 'only transfers two independent failures on the same control' do
      candidate = measure({ path => source.sub(line, answer) }, passed: false, public_interface: false)
      allow(evaluator).to receive(:compare_fixtures).and_return(rejection.merge(candidate: candidate))
      expect(local.compare_candidate(reference: reference)).to include(assessment_status: :failed, effect: :unchanged)
      scope[:base_revision] = 'c' * 40
      allow(Legion::LLM).to receive(:structured).and_return(reply(statement))
      expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('statement')
      replace_grade(@revised, control_id: 'b' * 64)
      expect(client.growth_status[:canary]).to include(reason: :stale_decision)
      scope[:base_revision] = 'd' * 40
      allow(Legion::LLM).to receive(:structured).and_return(reply(literal))
      expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
    end
  end

  it 'requires the same assessment contract, all controls and a known target' do
    scope[:comparison] = 'arbitrary'
    expect(client.run_growth_cycle).to include(error: :unsupported_comparison)
    scope[:comparison] = contract[:method]
    scope[:location] = { path: 'other.rb', line: 2 }
    expect(client.run_growth_cycle).to include(error: :invalid_location)
    scope[:location] = location
    client.run_growth_cycle
    allow(evaluator).to receive(:compare_fixtures).and_return(compare.merge(method: 'static_fixture_checks'))
    expect(local.compare_candidate(reference: reference)).to include(success: false, assessment_status: :unassessed)
    broken = compare
    broken[:candidate][:checks].delete(:public_interface)
    allow(evaluator).to receive(:compare_fixtures).and_return(broken)
    expect(local.compare_candidate(reference: reference)).to include(success: false, assessment_status: :unassessed)
  end

  it 'does not consume rejected edits or incomplete comparison records as assessed trials' do
    store('attempt-failure', case_id: old_case, reason: 'invalid_edit')
    policy = { practice: { min_failures: 3 } }
    pair
    Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
      expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
    end
  end

  it 'excludes the current verdict before applying a full evidence window' do
    pair
    policy = { practice: { history_limit: 2, attempt_limit: 2 } }
    Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
      expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('statement')
      allow(evaluator).to receive(:compare_fixtures).and_return(compare)
      expect(local.compare_candidate(reference: reference)).to include(success: true)
      expect(client.growth_status.dig(:canary, :assessment_status)).to eq(:passed)
    end
  end

  [{ failure: 'inert_actors' }, { assessment_status: 'unassessed' }, { assessment_status: 'passed', failed_checks: [] },
   { executed: true }, { repo: 'different/project' }, { offset: 60 * 60 * 24 * 365 }].each do |attrs|
    it "keeps unrelated, stale or invalid evidence neutral for #{attrs.inspect}" do
      pair(**attrs)
      expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
    end
  end

  it 'rejects mixed attempts, an altered prior source, and an edited receipt' do
    pair
    File.write(File.join(@root, 'source', 'prior.rb'), "changed\n")
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
  end

  it 'withdraws a saved decision when the referenced assessment disappears' do
    _, revision = pair
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('statement')
    store("assessment-#{revision}", {})
    expect(client.growth_status[:canary]).to include(reason: :stale_decision)
    expect(client.run_growth_cycle).to include(error: :stale_decision)
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'keeps a later held attempt as context without counting it as another outcome' do
    first, revision = pair
    marker = 'e' * 64
    ids = { case_id: old_case, original_candidate_id: first, revision_candidate_id: revision, decision_id: marker }
    store("attempt-#{marker}", ids.merge(started_at: Time.now.utc.to_i))
    store("attempt-#{marker}-failure", ids.merge(reason: 'invalid_edit'))
    expected = { attempts: 2, failures: 2, cases: 1, last_hold: include(candidate_id: revision, reason: 'invalid_edit') }
    expect(client.run_growth_cycle.dig(:canary, :decision, :practice)).to include(expected)
    expect(client.growth_status.dig(:canary, :decision, :practice)).to include(expected)
    expect(Legion::LLM).to have_received(:structured).once do |messages:, **|
      input = Legion::JSON.load(messages.last[:content])
      expect(input).to include(last_ungraded_attempt: 'invalid_edit', previous_outcomes: include(cases: 1, attempts: 2))
    end
  end

  it 'identifies only a verified exact repetition and leaves it ungraded after restart' do
    pair
    allow(editor).to receive(:edit_statement).and_return(success: false, reason: :invalid_edit)
    allow(Legion::LLM).to receive(:structured).and_return(reply(statement.merge(code: line)))
    expect(client.run_growth_cycle.fetch(:canary)).to include(reason: :invalid_edit, diagnosis: :unchanged_statement)
    expect(client.growth_status[:canary]).to include(attempt_reason: 'invalid_edit', diagnosis: :unchanged_statement)
    expect(client.run_growth_cycle).to include(status: 'task.skipped')
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'does not infer equality from an error code or change the approved operation' do
    pair
    allow(editor).to receive(:edit_statement).and_return(success: false, reason: :invalid_edit)
    expect(client.run_growth_cycle.fetch(:canary)).not_to have_key(:diagnosis)
    expect(client.growth_status[:canary]).not_to have_key(:diagnosis)
  end

  it 'withholds insertion or a changed caller outside the declared location' do
    pair
    allow(Legion::LLM).to receive(:structured).and_return(reply(statement.merge(operation: 'insert_after')))
    expect(client.run_growth_cycle).to include(error: :invalid_selection)
  end

  it 'does not compute a fresh practice decision for an operator status read' do
    pair
    expect(Legion::Extensions::MindGrowth::Helpers::Practice).not_to receive(:recommend)
    expect(client.growth_status[:canary]).to include(reason: :not_started)
    expect(client.review_changes).not_to have_key(:canary_question)
    expect(Legion::LLM).not_to have_received(:structured)
  end

  it 'selects by admission time beyond the history window and ignores later unrelated growth on restart' do
    ids = pair
    3.times do |index|
      previous(text: "other_#{index}", identity: index.to_s * 64, offset: 100 + index,
               assessment_status: 'passed', failed_checks: [])
    end

    policy = { practice: { history_limit: 2, attempt_limit: 2 } }
    Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
      decision = client.run_growth_cycle.dig(:canary, :decision)
      expect(decision[:strategy]).to eq('statement')
      expect(decision.dig(:practice, :sources).map { |row| row[:candidate_id] }).to eq(ids)
      4.times { |index| previous(text: "newer_#{index}", identity: (index + 3).to_s * 64, repo: 'other/repository') }

      expect(Legion::Extensions::MindGrowth::Helpers::Practice).not_to receive(:recommend)
      expect(client.growth_status.dig(:canary, :decision)).to eq(decision)
      expect(client.run_growth_cycle).to include(status: 'task.skipped')
    end
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'uses a later independent pass as a recovery boundary despite rewritten older files' do
    previous(text: 'successful', identity: 'c' * 64, assessment_status: 'passed', failed_checks: [])
    pair(offset: 5)
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
  end

  it 'does not admit a later pass from another repository as a recovery' do
    pair(offset: 5)
    previous(text: 'successful', identity: 'c' * 64, repo: 'other/repository', assessment_status: 'passed', failed_checks: [])
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('statement')
  end

  it 'revokes an earlier source that has been independently regraded' do
    pair
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('statement')
    pair(assessment_status: 'passed', failed_checks: [])
    expect(client.growth_status[:canary]).to include(reason: :stale_decision)
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'withholds an in-flight transfer when the source is revoked' do
    _, revision = pair
    allow(Legion::LLM).to receive(:structured) do
      store("assessment-#{revision}", {})
      reply(statement)
    end
    expect(client.run_growth_cycle).to include(error: :stale_scope)
    expect(client.run_growth_cycle).to include(error: :already_attempted)
    expect(Legion::LLM).to have_received(:structured).once
  end
end
