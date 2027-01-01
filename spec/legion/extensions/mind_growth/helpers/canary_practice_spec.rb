# frozen_string_literal: true

require 'tmpdir'
require 'digest/sha2'
require 'support/scheduled_examples'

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
  let(:settings) do
    { enabled: true, autonomous_build: true, base_path: @root, canary: scope,
                     canary_limits: { max_revisions: 1, max_recovery_attempts: 0 } }
  end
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
    # Practice examples keep their deterministic response fixture at the
    # boundary. Production Canary calls the public chat facade directly.
    allow(Legion::LLM).to receive(:chat) do |message:, system:, schema:, **options|
      Legion::LLM.structured(messages: [{ role: :user, content: message }], system: system, schema: schema, **options)
    end
  end

  def reply(edit)
    { valid: true, data: { edits: [edit] }, metadata: { stop: { reason: :end_turn } } }
  end

  def store(name, record)
    File.write(File.join(@root, "#{name}.json"), Legion::JSON.dump(record))
  end

  def saved(name)
    Legion::JSON.load(File.read(File.join(@root, "#{name}.json")))
  end

  def checksum(value)
    Digest::SHA256.hexdigest(Legion::JSON.dump(value))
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

  # Model separate, independently graded one-line problems. Changing an
  # objective, base commit or edit alone must not create a second baseline.
  def peer(index:, offset:, source_index: index, revision: nil, failed: ['public_interface'], baseline: ['public_interface'], **extra)
    identity = Digest::SHA256.hexdigest("problem-#{index}")
    name = "item_#{index}.rb"
    before = "item.lookup_#{source_index}(input)"
    after = "item.select_#{index}(input)"
    text = "def find(item, input)\n  #{before}\nend\n"
    File.write(File.join(@root, 'source', name), text)
    manifest = [{ path: name, sha256: Digest::SHA256.hexdigest(text) }]
    id = Digest::SHA256.hexdigest(Legion::JSON.dump([identity, { name => text.sub(before, after) }]))
    decision = { strategy: 'literal', comparison: contract[:method], location: { path: name, line: 2 } }
    claim = { case_id: identity, started_at: Time.now.utc.to_i - offset, decision: decision }
    proposal = { case_id: identity, candidate_id: id, repository: scope[:repository], files: [name], evidence: { source: 'operator' },
                 base_revision: revision || Digest::SHA256.hexdigest("revision-#{index}")[0, 40], status: 'proposed', activated: false, verified: false,
                 edits: [{ path: name, before: before, after: after }], manifest: manifest, decision: decision }
    grade = { case_id: identity, candidate_id: id, assessment_status: failed.empty? ? 'passed' : 'failed',
              method: contract[:method], assessment_reason: contract[:method], executed: false, failed_checks: failed, baseline_failed_checks: baseline,
              control_id: Digest::SHA256.hexdigest("reference-#{index}"), criteria: contract[:requirements].keys }
    store("attempt-#{identity}", claim)
    store("candidate-#{identity}", proposal)
    store("assessment-#{id}", grade.merge(extra))
    id
  end

  def peers(**)
    [peer(index: 1, offset: 90), peer(index: 2, offset: 60, **)]
  end

  def reject_literal(sources: { path => source }, failed: [:public_interface], baseline: [:public_interface])
    wrong = line.sub(/\.\w+/, '.unexpected')
    allow(Legion::LLM).to receive(:structured).and_return(reply(literal.merge(after: wrong)))
    first = client.run_growth_cycle.fetch(:canary)
    expect(first.dig(:decision, :strategy)).to eq('literal')
    before = measure(sources, passed: false, **baseline.to_h { |name| [name, false] })
    proposed = sources.merge(path => source.sub(line, wrong))
    candidate = measure(proposed, passed: false, **failed.to_h { |name| [name, false] })
    allow(evaluator).to receive(:compare_fixtures).and_return(compare.merge(before: before, candidate: candidate, status: :failed, success: false))
    expect(local.compare_candidate(reference: reference)).to include(assessment_status: :failed, failed_checks: failed, baseline_failed_checks: baseline)
    allow(Legion::LLM).to receive(:structured) do |schema:, **|
      fields = schema.dig(:schema, :properties, :edits, :items, :properties)
      reply(fields.key?(:statement_id) ? statement : literal)
    end
    first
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

  it 'uses two independent matching problems for a single experimental revision after the direct control fails' do
    expect(client.growth_status[:canary]).not_to have_key(:decision)
    ids = peers
    expect(Legion::LLM).not_to have_received(:structured)
    original = reject_literal
    result = client.run_growth_cycle.fetch(:canary)
    expect(result[:original_candidate_id]).to eq(original[:candidate_id])
    decision = result.fetch(:decision)
    expect(decision).to include(strategy: 'statement', comparison: contract[:method], location: location)
    record = decision.fetch(:practice)
    expect(record).to include(cases: 2, attempts: 2, failures: 2, target: 'literal', focus: 'public_interface', experimental: true)
    expect(record[:sources].map { |row| row[:candidate_id] }).to eq(ids)
    expect(Legion::LLM).to have_received(:structured).twice do |schema:, messages:, system:, **|
      expect(system).to include('exactly one Ruby statement', 'Do not join statements with semicolons')
      expect(Legion::JSON.load(messages.last[:content])[:requirements]).to eq(contract[:requirements].values)
      fields = schema.dig(:schema, :properties, :edits, :items, :properties)
      next unless fields.key?(:statement_id)

      expect(fields.dig(:statement_id, :enum)).to eq([point[:id]])
      expect(fields.dig(:operation, :enum)).to eq(['replace'])
      input = Legion::JSON.load(messages.last[:content])
      expect(input).to include(statement: point, location: location, previous_outcomes: include(cases: 2, attempts: 2))
      expect(input.to_s).not_to include('display', 'prior.rb', 'lookup', 'independent review', *ids)
    end

    allow(evaluator).to receive(:compare_fixtures).and_return(compare)
    expect(local.compare_candidate(reference: reference)).to include(assessment_status: :passed, success: true)
    expect(Legion::Extensions::Eval::Client).to have_received(:new).with(public_interface: private_api).twice
    cold = Legion::Extensions::MindGrowth::Client.new
    expect(cold.growth_status[:canary]).to include(assessment_status: :passed, generated: false, decision: decision)
    expect(cold.run_growth_cycle).to include(status: 'task.skipped')
    expect(Legion::LLM).to have_received(:structured).twice
  end

  it 'uses the fixture criteria without imposing a public method substitution on a selected line' do
    fixture = Legion::Extensions::MindGrowth::Helpers::CandidateReview::LEGACY
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary: { comparison: fixture[:method] } } }) do
      expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
      expect(Legion::LLM).to have_received(:structured).once do |messages:, system:, **|
        expect(system).to include('exactly one Ruby statement', 'Do not join statements with semicolons')
        expect(system).not_to include('Preserve its arguments, receiver')
        input = Legion::JSON.load(messages.last[:content])
        expect(input[:requirements]).to eq(fixture[:requirements].values)
        expect(input.to_s).not_to include(answer, reference.fetch(path))
      end
    end
  end

  it 'keeps an out-of-scope location attempt ungraded and closed on the next poll' do
    allow(editor).to receive(:edit_statement).and_return(success: false, reason: :invalid_statement)
    expect(client.run_growth_cycle).to include(error: :outside_scope)
    cold = Legion::Extensions::MindGrowth::Client.new
    expect(cold.growth_status[:canary]).to include(reason: :already_attempted, attempt_reason: 'outside_scope')
    expect(cold.run_growth_cycle).to include(error: :already_attempted)
    expect(Legion::LLM).to have_received(:structured).once
    expect(Dir.glob('{candidate,assessment,revision}-*.json', base: @root)).to be_empty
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

  it 'never spends a second call on a comparison without an approved revision budget' do
    peers
    policy = { canary_limits: { max_revisions: 0 } }
    Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
      original = reject_literal
      expect(client.run_growth_cycle).to include(status: 'task.skipped', canary: include(candidate_id: original[:candidate_id]))
      expect(client.growth_status.dig(:canary, :decision, :strategy)).to eq('literal')
      expect(Dir.glob('revision-*.json', base: @root)).to be_empty
      expect(Legion::LLM).to have_received(:structured).once
    end
  end

  it 'keeps the direct comparison when the original issue was resolved but another criterion failed' do
    peers
    reject_literal(failed: [:call_preserved])
    result = client.run_growth_cycle[:canary]
    expect(result[:decision]).to include(strategy: 'literal')
    expect(result[:decision]).not_to have_key(:practice)
    expect(Legion::LLM).to have_received(:structured).twice do |messages:, **|
      expect(Legion::JSON.load(messages.last[:content])).not_to have_key(:previous_outcomes)
    end
  end

  it 'keeps a failed call with changed arguments out of an experimental revision' do
    peers
    reject_literal(failed: %i[call_preserved public_interface])
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
  end

  it 'does not transfer a repeated legacy failure to an unrelated comparison' do
    pair
    reject_literal
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
    expect(Legion::LLM).to have_received(:structured).twice
  end

  [{ source_index: 1 }, { revision: Digest::SHA256.hexdigest('revision-1')[0, 40] },
   { baseline: nil }, { baseline: ['call_preserved'] }, { failed: ['call_preserved'] }, { control_id: nil },
   { baseline: ['unknown'] }, { failed: %w[call_preserved public_interface] }].each do |attrs|
    it "rejects duplicated or incomparable prior evidence #{attrs.inspect}" do
      peers(**attrs)
      reject_literal
      expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
    end
  end

  it 'replays the immutable pre-upgrade statement and grade without selecting a strategy again' do
    ids = pair
    citations = ids.each_with_index.map do |id, index|
      grade = saved("assessment-#{id}")
      admission = saved("#{'revision-' if index.positive?}attempt-#{old_case}")
      proposal = saved("#{index.positive? ? 'revision' : 'candidate'}-#{old_case}")
      grade.slice(:case_id, :candidate_id, :method, :failed_checks).merge(provenance: checksum([admission, proposal, grade]))
    end
    practice = { target: 'literal', focus: 'isolated_settings', attempts: 2, failures: 2, cases: 1,
                 sources: citations, history_id: checksum(citations) }
    decision = { comparison: contract[:method], location: location, strategy: 'statement', practice: practice }
    identity = checksum(scope.values_at(:repository, :base_revision, :objective, :files) + [{ source: 'operator' }])
    changed = source.sub(line, answer)
    candidate = checksum([identity, { path => changed }])
    store("attempt-#{identity}", case_id: identity, started_at: Time.now.utc.to_i, decision: decision, practice_inputs: { ids: ids })
    store("candidate-#{identity}", case_id: identity, candidate_id: candidate, decision: decision, region: region.except(:before),
                                   statement: point.slice(:id, :line).merge(operation: 'replace', code: answer),
                                   edits: [{ path: path, before: source.chomp, after: changed.chomp }])
    store("assessment-#{candidate}", case_id: identity, candidate_id: candidate, method: contract[:method], control_id: 'a' * 64,
                                     assessment_reason: contract[:method], assessment_status: 'failed', executed: false,
                                     failed_checks: ['call_preserved'], criteria: contract[:requirements].keys)
    expected = { generated: false, candidate_id: candidate, decision: decision, assessment_status: :failed, failed_checks: [:call_preserved] }
    expect(Legion::Extensions::MindGrowth::Helpers::Practice).not_to receive(:recommend)
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { max_revisions: 0 } } }) do
      expect(client.growth_status[:canary]).to include(expected)
      expect(client.run_growth_cycle[:canary]).to include(expected)
    end
    expect(Legion::LLM).not_to have_received(:structured)
  end

  context 'with declared inputs to the selected statement' do
    let(:source) do
      <<~RUBY
        def report(printer, region:, locale: :private_default, **options, &callback)
          entries.each do |text; region|
            #{line}
          end
        end

        def unrelated(private_name)
          printer.output(private_name)
        end
      RUBY
    end
    let(:location) { { path: path, line: 3 } }
    let(:region) { { id: 'region_1', path: path, first_line: 2, match_line: 3, last_line: 4, before: source.lines[1..3].join.chomp } }
    let(:point) { { id: 'statement_1', line: 3, text: line } }

    it 'shows only visible names, honors block shadowing and leaves the edit anchored to the selected statement' do
      expect(client.run_growth_cycle[:canary]).to include(status: :proposed, activated: false)
      expect(Legion::LLM).to have_received(:structured).once do |messages:, schema:, **|
        input = Legion::JSON.load(messages.last[:content])
        expect(input).to include(caller_parameters: %w[text printer locale options callback], location: location, statement: point)
        expect(messages.last[:content]).not_to include('private_default', 'private_name', 'entries.each', 'unrelated')
        expect(schema.dig(:schema, :properties, :edits, :items, :properties, :path, :enum)).to eq([path])
      end
      expect(File.read(File.join(@root, 'source', path))).to eq(source)
    end

    it 'keeps the original request if names would displace the approved input' do
      initial = { objective: scope[:objective], evidence: { source: 'operator' }, location: location, statement: point,
                  requirements: contract[:requirements].values }
      settings[:canary_limits][:input_bytes] = Legion::JSON.dump(initial).bytesize
      expect(client.run_growth_cycle[:canary]).to include(status: :proposed)
      expect(Legion::LLM).to have_received(:structured).once do |messages:, **|
        expect(Legion::JSON.load(messages.last[:content])).to eq(initial)
      end
    end

    it 'leaves an unrelated fixture comparison unchanged' do
      scope[:comparison] = 'static_fixture_checks'
      expect(client.run_growth_cycle[:canary]).to include(status: :proposed)
      expect(Legion::LLM).to have_received(:structured).once do |messages:, **|
        expect(Legion::JSON.load(messages.last[:content])).not_to have_key(:caller_parameters)
      end
    end

    it 'withholds a proposal if the caller signature changes after admission' do
      allow(Legion::LLM).to receive(:structured) do
        File.write(File.join(@root, 'source', path), source.sub('locale:', 'language:'))
        reply(literal)
      end
      expect(client.run_growth_cycle).to include(error: :stale_scope)
      expect(Dir.glob('candidate-*.json', base: @root)).to be_empty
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

    def expect_context(calls: 1)
      expect(Legion::LLM).to have_received(:structured).exactly(calls).times do |messages:, schema:, **|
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
        peers
        reject_literal(sources: files)
        expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('statement')
        expect_context(calls: 2)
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

  context 'with an operator-approved measured interface' do
    let(:contract) { super().merge(method: 'measured_public_interface') }
    let(:line) { 'printer.write(text)' }
    let(:evidence_id) { '2' * 64 }
    let(:scope) { super().merge(feedback_id: evidence_id) }
    let(:measurements) { stub_const('Legion::Extensions::Eval::Helpers::InterfaceEvidence', Struct.new(:id)).new(evidence_id) }
    let(:reader) { Legion::Extensions::MindGrowth::Client.new(fixture_measurements: measurements, public_interface: private_api) }
    let(:attempted) { 'printer.show(text)' }
    let(:detail) do
      { source: 'trusted_host_control', measured: true, criterion: 'public_interface', control: 'records',
        attempted_operation: 'show', expected_count: 2, observed_count: 1 }
    end
    let(:failure) do
      candidate = measure({ path => source.sub(line, attempted) }, passed: false, public_interface: false)
      compare.merge(candidate: candidate, success: false, status: :failed, measurement_id: evidence_id,
                    counterexample: { evidence_id: evidence_id, observation: detail })
    end

    before do
      measurements.class.define_singleton_method(:valid?) { |observation:, failures:| observation.is_a?(Hash) && failures.any? }
      allow(Legion::LLM).to receive(:structured).and_return(reply(literal.merge(after: attempted)), reply(literal))
      allow(evaluator).to receive(:compare_fixtures).and_return(failure, compare.merge(measurement_id: evidence_id))
    end

    context 'with a sealed operation list' do
      let(:declarations) { "class Printer\n  def display(text); end\n  def show(text); end\n  def write(text); end\nend\n" }
      let(:choices) { { owner: 'Printer', names: %w[display show write] } }
      let(:scope) do
        approval = super()
        approval[:files] << { path: 'api.rb', sha256: Digest::SHA256.hexdigest(declarations) }
        approval.merge(member_choices: choices, member_projection: checksum(choices))
      end
      let(:measurements) do
        stub_const('Legion::Extensions::Eval::Helpers::InterfaceEvidence', Struct.new(:id, :member_choices)).new(evidence_id, choices)
      end
      let(:files) { { path => source, 'api.rb' => declarations } }
      let(:reference) { files.merge(path => source.sub(line, answer)) }
      let(:options) { { 'display' => literal, 'show' => literal.merge(after: attempted) } }

      def member_report(passed)
        updated = files.merge(path => source.sub(line, passed ? answer : attempted))
        report = compare.merge(measurement_id: evidence_id, before: measure(files, passed: false, public_interface: false),
                               candidate: measure(updated, passed: passed, public_interface: passed))
        return report if passed

        report.merge(status: :failed, success: false, counterexample: { evidence_id: evidence_id, observation: detail })
      end

      before do
        File.write(File.join(@root, 'source', 'api.rb'), declarations)
        allow(measurements.class).to receive(:declared_choices?).with(declarations: declarations, choices: choices).and_return(true)
        allow(editor).to receive(:member_edits).with(sources: files, names: choices[:names], **location)
                                               .and_return(success: true, statement: point, choices: options)
        allow(Legion::LLM).to receive(:structured).and_return(reply({ member: 'show' }), reply({ member: 'display' }))
        allow(evaluator).to receive(:compare_fixtures).and_return(member_report(false), member_report(true))
      end

      context 'when retaining the passing measurements' do
        let(:scope) { super().merge(retain_checks: true) }
        let(:choices) { { owner: 'Printer', names: %w[display notify show write] } }
        let(:options) { super().merge('notify' => literal.merge(after: 'printer.notify(text)')) }
        let(:declarations) { super().sub("class Printer\n", "class Printer\n  def notify(text); end\n") }
        let(:preserved) do
          { evidence_id: evidence_id, attempted_operation: 'show', retain: { copies: 1 },
            repair: { records: { expected: 2, observed: 1 } } }
        end
        let(:changed) do
          { evidence_id: evidence_id, attempted_operation: 'notify', retain: { records: 2 },
            repair: { copies: { expected: 1, observed: 0 } } }
        end
        let(:complete) { { evidence_id: evidence_id, attempted_operation: 'display', retain: { copies: 1, records: 2 }, repair: {} } }
        let(:movements) { { retained: [], resolved: ['records'], regressed: ['copies'], unresolved: [] } }
        let(:initial_report) { member_report(false).merge(measures: preserved) }
        let(:followup_report) do
          revised = measure(files.merge(path => source.sub(line, 'printer.notify(text)')), passed: false, public_interface: false)
          issue = detail.merge(attempted_operation: 'notify', control: 'copies', expected_count: 1, observed_count: 0)
          member_report(false).merge(measures: changed, candidate: revised, counterexample: { evidence_id: evidence_id, observation: issue })
        end

        before do
          measurements.class.define_singleton_method(:valid_measures?) do |measures:, failures:|
            measures.is_a?(Hash) && measures[:repair].empty? == failures.empty?
          end
          changes = movements
          measurements.class.define_singleton_method(:measure_changes) do |before:, after:|
            changes if before[:evidence_id] == after[:evidence_id]
          end
          samples = { 'show' => preserved, 'notify' => changed, 'display' => complete }
          measurements.define_singleton_method(:measures) { |attempted_operation:, **| samples[attempted_operation] }
          allow(evaluator).to receive(:compare_fixtures).and_return(initial_report, followup_report)
          allow(Legion::LLM).to receive(:structured).and_return(reply({ member: 'show' }), reply({ member: 'notify' }))
        end

        def measured_repair(retained: ['copies'])
          movements.merge!(retained: retained, regressed: [])
          allow(evaluator).to receive(:compare_fixtures).and_return(initial_report, member_report(true).merge(measures: complete))
          allow(Legion::LLM).to receive(:structured).and_return(reply({ member: 'show' }), reply({ member: 'display' }))
          first = client.run_growth_cycle.fetch(:canary)
          expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :failed)
          correction = client.run_growth_cycle.fetch(:canary)
          expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :passed, measurement_changes: movements)
          [first, correction]
        end

        def approve_new_caller(name: 'notice', revision: 'c', probe: '6')
          next_path = "#{name}.rb"
          next_source = source.sub('def report', "def #{name}")
          next_files = { next_path => next_source, 'api.rb' => declarations }
          scope.delete(:retain_checks)
          scope.merge!(objective: "Send a #{name}.", base_revision: revision * 40, feedback_id: probe * 64,
                       location: location.merge(path: next_path), files: next_files.map { |name, text| { path: name, sha256: Digest::SHA256.hexdigest(text) } })
          File.write(File.join(@root, 'source', next_path), next_source)
          edits = options.transform_values { |edit| edit.merge(path: next_path) }
          allow(editor).to receive(:member_edits).with(sources: next_files, names: choices[:names], **scope[:location])
                                                 .and_return(success: true, statement: point, choices: edits)
          next_files
        end

        def preview(**overrides)
          Legion::Settings.with_overlay(extensions: { mind_growth: { practice: { min_failures: 1 }.merge(overrides) } }) do
            probe = Legion::Extensions::MindGrowth::Helpers::Canary.new
            expect(probe.send(:prepare)).to include(success: true)
            expect(probe.send(:prepare_decision)).to be_nil
            expect(probe.send(:current?)).to be(true)
            probe.instance_variable_get(:@decision)[:practice]
          end
        end

        def preview_with_earlier_recoveries
          approve_new_caller
          observer = Legion::Extensions::MindGrowth::Helpers::Canary.new
          expect(observer.send(:prepare)).to include(success: true)
          earlier = [1, 2].map do |id|
            { at: Time.now.utc.to_i - 60 - id, preserved: true, revision_id: id, fingerprint: id, id: id, citation: { case_id: id } }
          end
          allow(observer).to(receive(:measured_trials).and_wrap_original { |read, **args| read.call(**args) + earlier })
          expect(observer.send(:prepare_decision)).to be_nil
          observer.instance_variable_get(:@decision)[:practice]
        end

        it 'neither credits nor suppresses preservation when the correction fixes every count from zero matches' do
          preserved.merge!(retain: {}, repair: preserved[:repair].merge(changed[:repair]))
          movements[:resolved] = %w[copies records]
          measured_repair(retained: [])
          expect(client.growth_status[:canary]).to include(assessment_status: :passed, measurement_effect: :resolved)
          expect(preview_with_earlier_recoveries).to include(cases: 2)
        end

        it 'stops reuse when a correction loses both passing counts and leaves the third unresolved' do
          preserved[:retain][:pages] = 1
          changed.merge!(retain: {}, repair: changed[:repair].merge(preserved[:repair]).merge(pages: { expected: 1, observed: 2 }))
          movements.merge!(resolved: [], regressed: %w[copies pages], unresolved: ['records'])
          client.run_growth_cycle
          expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :failed)
          client.run_growth_cycle
          expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :failed, measurement_effect: :regressed)
          expect(preview_with_earlier_recoveries).to be_nil
        end

        it 'selects only a general approach on a new call and restores the cited result after restart' do
          first, revision = measured_repair
          approve_new_caller
          expect(Legion::Extensions::MindGrowth.default_settings.dig(:practice, :min_failures)).to eq(2)
          expect(preview(min_failures: 2)).to be_nil
          Legion::Settings.with_overlay(extensions: { mind_growth: { practice: { min_failures: 1 } } }) do
            proposal = client.run_growth_cycle.fetch(:canary)
            practice = proposal.dig(:decision, :practice)
            expect(practice).to include(experimental: true, cases: 1, reason: 'prior_verified_recovery')
            expect(saved("attempt-#{proposal[:case_id]}")[:practice_inputs]).to eq(ids: [revision[:candidate_id]])
            expect(Legion::Extensions::MindGrowth::Client.new.growth_status.dig(:canary, :decision, :practice)).to eq(practice)
            inputs = []
            expect(Legion::LLM).to have_received(:structured).exactly(3).times do |messages:, schema:, **|
              inputs << Legion::JSON.load(messages.last[:content])
              expected = inputs.size == 2 ? options.keys - ['show'] : options.keys
              expect(schema.dig(:schema, :properties, :edits, :items, :properties, :member, :enum)).to eq(expected)
            end
            expect(inputs.last[:approach]).to include('Preserve')
            expect(inputs.last.keys - inputs.first.keys).to eq([:approach])
            expect(inputs.last.to_s).not_to include(first[:case_id], practice[:history_id], evidence_id)
            store("assessment-#{first[:candidate_id]}", {})
            expect(client.growth_status[:canary]).to include(reason: :stale_scope)
          end
        end

        it 'filters malformed files before taking the window and respects policy limits, scope and opt-out' do
          measured_repair
          approve_new_caller
          file = File.join(@root, "assessment-#{'0' * 64}.json")
          File.write(file, '{')
          expect(preview(history_limit: 1, attempt_limit: 1, citation_limit: 1)).to include(cases: 1)
          expect(File.read(file)).to eq('{')
          %i[history_limit attempt_limit citation_limit window_seconds min_failures].each do |key|
            expect(preview(key => 0)).to be_nil
          end
          scope[:retain_checks] = false
          expect(preview).to be_nil
          scope.delete(:retain_checks)
          scope[:tenant_id] = 'other'
          expect(preview).to be_nil
          scope.delete(:tenant_id)
          scope[:repository] = 'another/owner'
          expect(preview).to be_nil
        end

        it 'does not credit a mixed correction that broke a previously satisfied requirement' do
          client.run_growth_cycle
          reader.compare_candidate(reference: reference)
          client.run_growth_cycle
          expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :failed, measurement_changes: movements)
          approve_new_caller
          expect(preview).to be_nil
        end

        it 'stops using an older recovery after the suggested approach fails without a revision budget' do
          measured_repair
          before = approve_new_caller
          changes = { practice: { min_failures: 1 }, canary_limits: { max_revisions: 0 } }
          Legion::Settings.with_overlay(extensions: { mind_growth: changes }) do
            allow(Legion::LLM).to receive(:structured).and_return(reply({ member: 'show' }))
            proposal = client.run_growth_cycle.fetch(:canary)
            expect(proposal.dig(:decision, :practice)).to include(experimental: true)
            candidate = before.transform_values { |text| text.sub(line, attempted) }
            control = before.transform_values { |text| text.sub(line, answer) }
            measurements.id = scope[:feedback_id]
            local_api = private_api.merge(scope[:location])
            grader = Legion::Extensions::MindGrowth::Client.new(fixture_measurements: measurements, public_interface: local_api)
            report = member_report(false).merge(before: measure(before, passed: false, public_interface: false),
                                                candidate: measure(candidate, passed: false, public_interface: false),
                                                reference: measure(control, passed: true), measurement_id: measurements.id)
            allow(evaluator).to receive(:compare_fixtures).and_return(report)
            expect(grader.compare_candidate(reference: control)).to include(assessment_status: :failed)
            expect(saved("assessment-#{proposal[:candidate_id]}")).not_to have_key(:feedback)
          end
          approve_new_caller(name: 'summary', revision: 'd', probe: '7')
          expect(preview).to be_nil
          expect(Legion::LLM).to have_received(:structured).exactly(3).times
        end

        it 'cannot reinforce its own recommendation and honors the default of two independent cases' do
          measured_repair
          approve_new_caller
          observer = Legion::Extensions::MindGrowth::Helpers::Canary.new
          practice = preview
          proposal = { decision: { strategy: 'member', practice: practice } }
          trial = { row: { at: Time.now.utc.to_i }, parent: nil, proposal: proposal, marker: {} }
          expect(observer.send(:member_result, **trial, grade: { assessment_status: 'passed' })).to be_nil
          failure = observer.send(:member_result, **trial, grade: { assessment_status: 'failed' })
          expect(failure).to include(preserved: false)
          expect(observer.send(:prepare)).to include(success: true)
          earlier = [{ at: failure[:at] - 1, preserved: true, revision_id: 'a', fingerprint: 'one' },
                     { at: failure[:at] - 2, preserved: true, revision_id: 'b', fingerprint: 'two' }]
          allow(observer).to receive(:measured_trials).and_return(earlier, [failure, *earlier])
          expect(observer.send(:prepare_decision)).to be_nil
          expect(observer.instance_variable_get(:@decision).dig(:practice, :cases)).to eq(2)
          expect(observer.send(:prepare_decision)).to be_nil
          expect(observer.instance_variable_get(:@decision)).not_to have_key(:practice)
        end

        context 'with an operator-pinned assessment' do
          it_behaves_like 'scheduled measured comparisons'
        end

        it 'retains the original grade and reports a regression inside a still failing check on restart' do
          direct = client.run_growth_cycle.fetch(:canary)
          expect(direct[:decision][:retain_checks]).to be(true)
          expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :failed)
          prior = saved("assessment-#{direct[:candidate_id]}")
          expect(prior[:measures]).to eq(preserved)
          correction = client.run_growth_cycle.fetch(:canary)
          expect(correction[:feedback_digest]).to eq(checksum(prior))
          summary = { assessment_status: :failed, effect: :unchanged, regressed_checks: [], resolved_checks: [],
                      measurement_changes: movements, measurement_effect: :mixed }
          expect(reader.compare_candidate(reference: reference)).to include(summary)
          expect(saved("assessment-#{correction[:candidate_id]}")[:measures]).to eq(changed)
          expect(saved("assessment-#{direct[:candidate_id]}")).to eq(prior)
          expect(Legion::Extensions::MindGrowth::Client.new.growth_status[:canary]).to include(summary)
          client.run_growth_cycle
          inputs = []
          expect(Legion::LLM).to have_received(:structured).twice do |schema:, messages:, **|
            inputs << Legion::JSON.load(messages.last[:content])
            expected = inputs.size == 2 ? options.keys - ['show'] : options.keys
            expect(schema.dig(:schema, :properties, :edits, :items, :properties, :member, :enum)).to eq(expected)
          end
          expect(inputs.first.keys).not_to include(:repair, :retain, :counterexample, :revision_requirement)
          expect(inputs.last[:revision_requirement]).to include('All passing requirements still apply')
          expect(inputs.last.except(:revision_requirement)).to eq(inputs.first.merge(failed_checks: ['public_interface'], counterexample: detail,
                                                                                     retain: preserved[:retain], repair: preserved[:repair]))
          expect(inputs.last.to_s).not_to include(evidence_id)
        end

        it 'does not accept a subset, wrong evidence, or another operation on a verified report' do
          client.run_growth_cycle
          [nil, preserved.except(:retain), preserved.merge(evidence_id: '0' * 64), changed].each do |untrusted|
            allow(evaluator).to receive(:compare_fixtures).and_return(initial_report.merge(measures: untrusted))
            expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :unassessed, reason: :invalid_measurement)
          end
          expect(Dir[File.join(@root, 'assessment-*.json')]).to be_empty
          expect(Legion::LLM).to have_received(:structured).once
        end

        it 'rejects a changed receipt or decision before a second inference' do
          direct = client.run_growth_cycle.fetch(:canary)
          reader.compare_candidate(reference: reference)
          scope.delete(:retain_checks)
          expect(client.growth_status[:canary][:reason]).to eq(:stale_decision)
          scope[:retain_checks] = true
          label = "assessment-#{direct[:candidate_id]}"
          store(label, saved(label).merge(measures: preserved.merge(retain: { copies: 99 })))
          expect(client.growth_status[:canary][:assessment_status]).to eq(:unassessed)
          client.run_growth_cycle
          expect(Legion::LLM).to have_received(:structured).once
        end

        it 'keeps the first verified receipt when a repeat comparison loses its independent check' do
          first = client.run_growth_cycle.fetch(:canary)
          expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :failed)
          before = saved("assessment-#{first[:candidate_id]}")
          allow(evaluator).to receive(:compare_fixtures).and_return(initial_report.merge(verified: false))
          expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :unassessed)
          expect(saved("assessment-#{first[:candidate_id]}")).to eq(before)
          expect(Dir[File.join(@root, 'unassessed-*.json')]).to be_empty
        end

        it 'preserves a direct success without issuing additional work' do
          allow(Legion::LLM).to receive(:structured).and_return(reply({ member: 'display' }))
          allow(evaluator).to receive(:compare_fixtures).and_return(member_report(true).merge(measures: complete))
          first = client.run_growth_cycle.fetch(:canary)
          expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :passed)
          record = saved("assessment-#{first[:candidate_id]}")
          expect(record[:measures]).to eq(complete)
          expect(record).not_to have_key(:feedback)
          client.run_growth_cycle
          expect(Legion::LLM).to have_received(:structured).once
        end
      end

      context 'with no other declared replacement' do
        let(:choices) { { owner: 'Printer', names: %w[show write] } }
        let(:options) { super().slice('show') }

        it 'keeps the failed grade and spends no correction when the only choice failed' do
          first = client.run_growth_cycle.fetch(:canary)
          expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :failed)
          failed = saved("assessment-#{first[:candidate_id]}")
          expected = { assessment_status: :failed, revision_status: :held, reason: :no_alternative }
          expect(reader.growth_status[:canary]).to include(expected)
          expect(client.run_growth_cycle).to include(status: 'task.skipped', canary: include(expected))
          expect(saved("assessment-#{first[:candidate_id]}")).to eq(failed)
          expect(Dir.glob('revision-attempt-*.json', base: @root)).to be_empty
          expect(Legion::LLM).to have_received(:structured).once
        end
      end

      it 'offers only declared alternatives, persists the exact edit and reuses its measured failure once' do
        first = client.run_growth_cycle.fetch(:canary)
        expect(first[:decision]).to include(strategy: 'member', location: location, choices_sha256: checksum(choices))
        expect(saved("candidate-#{first[:case_id]}")[:edits]).to eq([options['show']])
        expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :failed, failed_checks: [:public_interface])
        direct = saved("assessment-#{first[:candidate_id]}")
        correction = client.run_growth_cycle.fetch(:canary)
        expect(correction).to include(original_candidate_id: first[:candidate_id], feedback_digest: checksum(direct), decision: first[:decision])
        expect(saved("revision-#{first[:case_id]}")[:edits]).to eq([options['display']])
        expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :passed, effect: :resolved, regressed_checks: [])
        expect(saved("assessment-#{first[:candidate_id]}")).to eq(direct)
        expect(Legion::Extensions::MindGrowth::Client.new.growth_status[:canary]).to include(effect: :resolved, generated: false)
        client.run_growth_cycle
        inputs = []
        expect(Legion::LLM).to have_received(:structured).twice do |schema:, messages:, system:, **|
          entry = schema.dig(:schema, :properties, :edits, :items)
          offered = inputs.empty? ? %w[display show] : %w[display]
          expect(entry).to eq(type: 'object', required: ['member'], additionalProperties: false,
                              properties: { member: { type: 'string', enum: offered } })
          expect(system).not_to include('display', 'show', 'write', 'Printer')
          inputs << Legion::JSON.load(messages.last[:content])
        end
        expect(inputs.first).to include(statement: point, location: location, caller_context: { 'api.rb': declarations })
        expect(inputs.first.keys).not_to include(:counterexample, :failed_checks)
        expect(inputs.last).to eq(inputs.first.merge(failed_checks: ['public_interface'], counterexample: detail))
      end

      it 'rejects a shortened list, an unbound list and a missing list before inference' do
        scope[:member_choices] = choices.merge(names: %w[display write])
        expect(client.run_growth_cycle).to include(error: :invalid_feedback)
        scope.delete(:member_choices)
        expect(client.run_growth_cycle).to include(error: :invalid_feedback)
        scope[:member_choices] = choices
        scope.delete(:member_projection)
        expect(client.run_growth_cycle).to include(error: :invalid_feedback)
        expect(Legion::LLM).not_to have_received(:structured)
      end

      it 'withholds a grade on different measurements or a different saved operation' do
        first = client.run_growth_cycle.fetch(:canary)
        measurements.member_choices = choices.merge(names: %w[display write])
        expect(reader.compare_candidate(reference: reference)).to include(reason: :invalid_measurement)
        expect(evaluator).not_to have_received(:compare_fixtures)
        saved_name = "candidate-#{first[:case_id]}"
        store(saved_name, saved(saved_name).merge(edits: [literal.merge(after: 'printer.show(other)')]))
        expect(client.growth_status[:canary]).to include(reason: :outside_scope, activated: false)
      end

      it 'cannot submit a whole edit or reopen its admission after a rejected reply' do
        allow(Legion::LLM).to receive(:structured).and_return(reply(literal))
        expect(client.run_growth_cycle).to include(error: :invalid_member)
        expect(client.growth_status[:canary]).to include(reason: :already_attempted, attempt_reason: 'invalid_member')
        scope.delete(:member_choices)
        scope.delete(:member_projection)
        allow(editor).to receive(:statement_at).with(sources: files, **location).and_return(success: true, region: region, statement: point)
        expect(client.run_growth_cycle.fetch(:canary)).to include(reason: :already_attempted)
        expect(Legion::LLM).to have_received(:structured).once
      end

      it 'rejects an unchanged name, an unrecognized operation or any extra field' do
        %w[write unknown display].each_with_index do |name, index|
          scope[:base_revision] = (index + 1).to_s * 40
          proposal = { member: name }
          proposal[:code] = 'something_else' if index == 2
          allow(Legion::LLM).to receive(:structured).and_return(reply(proposal))
          expect(client.run_growth_cycle).to include(error: :invalid_member)
        end
      end

      it 'leaves an earlier ambiguous literal attempt closed when the same case opts in' do
        scope.delete(:member_choices)
        scope.delete(:member_projection)
        allow(editor).to receive(:statement_at).with(sources: files, **location).and_return(success: true, region: region, statement: point)
        allow(editor).to receive(:apply_proposal).and_return(success: false, reason: :ambiguous_edit)
        allow(Legion::LLM).to receive(:structured).and_return(reply(literal))
        expect(client.run_growth_cycle).to include(error: :ambiguous_edit)
        scope.merge!(member_choices: choices, member_projection: checksum(choices))
        expect(client.run_growth_cycle[:canary]).to include(reason: :already_attempted, attempt_reason: 'ambiguous_edit')
        expect(Legion::LLM).to have_received(:structured).once
        expect(Dir[File.join(@root, 'assessment-*.json')]).to be_empty
      end

      it 'does not invoke the model on inconsistent declarations or an ambiguous statement' do
        allow(measurements.class).to receive(:declared_choices?).and_return(false, true)
        expect(client.run_growth_cycle).to include(error: :invalid_member)
        allow(editor).to receive(:member_edits).and_return(success: false, reason: :ambiguous_edit)
        expect(client.run_growth_cycle).to include(error: :ambiguous_edit)
        expect(Legion::LLM).not_to have_received(:structured)
      end

      it 'refuses an editor that drops an approved alternative' do
        allow(editor).to receive(:member_edits).and_return(success: true, statement: point, choices: options.except('show'))
        expect(client.run_growth_cycle).to include(error: :invalid_member)
        expect(Legion::LLM).not_to have_received(:structured)
      end

      it 'verifies every source byte outside the selected operation before storing a proposal' do
        altered = files.merge(path => source.sub(line, attempted), 'api.rb' => "#{declarations}\n")
        allow(editor).to receive(:apply_proposal).and_return(success: true, sources: altered)
        expect(client.run_growth_cycle).to include(error: :outside_scope)
        expect(Dir[File.join(@root, 'candidate-*.json')]).to be_empty
      end

      it 'does not fall back to a literal edit when an optional client lacks member selection' do
        legacy = double('older editor', apply_proposal: nil)
        allow(Legion::Extensions::Codegen::Client).to receive(:new).and_return(legacy, editor)
        expect(client.run_growth_cycle).to include(error: :codegen_unavailable)
        stub_const('Legion::Extensions::Eval::Helpers::InterfaceEvidence', Struct.new(:id))
        expect(client.run_growth_cycle).to include(error: :eval_unavailable)
        expect(Legion::LLM).not_to have_received(:structured)
      end
    end

    it 'pins both measurements and restores the same one-use observation after restart' do
      first = client.run_growth_cycle.fetch(:canary)
      expect(local.compare_candidate(reference: reference)).to include(reason: :invalid_measurement)
      expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :failed, failed_checks: [:public_interface])
      direct = saved("assessment-#{first[:candidate_id]}")
      expect(direct.dig(:feedback, :observation)).to eq(detail)
      revised = client.run_growth_cycle.fetch(:canary)
      expect(revised).to include(original_candidate_id: first[:candidate_id], feedback_digest: checksum(direct), assessment_status: :pending)
      expect(revised[:decision]).to include(strategy: 'literal', feedback_id: evidence_id)
      expect(local.compare_candidate(reference: reference)).to include(reason: :invalid_measurement)
      expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :passed, effect: :resolved)
      expect(saved("assessment-#{first[:candidate_id]}")).to eq(direct)
      expect(saved("assessment-#{revised[:candidate_id]}")[:control_id]).to eq(direct[:control_id])
      expect(client.growth_status[:canary]).to include(candidate_id: revised[:candidate_id], effect: :resolved, generated: false)
      client.run_growth_cycle
      expect(Legion::LLM).to have_received(:structured).twice
    end

    it 'withholds credit when the evaluator omits the approval on an otherwise passing report' do
      allow(Legion::LLM).to receive(:structured).and_return(reply(literal))
      allow(evaluator).to receive(:compare_fixtures).and_return(compare)
      client.run_growth_cycle
      expect(reader.compare_candidate(reference: reference)).to include(success: false, assessment_status: :unassessed)
      expect(client.growth_status[:canary]).to include(assessment_status: :unassessed)
      client.run_growth_cycle
      expect(Legion::LLM).to have_received(:structured).once
    end

    it 'cannot change the saved direct verdict or substitute a different measurement' do
      first = client.run_growth_cycle.fetch(:canary)
      expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :failed)
      name = "assessment-#{first[:candidate_id]}"
      grade = saved(name)
      store(name, grade.merge(assessment_status: 'passed', failed_checks: []))
      expect(client.growth_status[:canary]).to include(assessment_status: :unassessed)
      store(name, grade.except(:measurement_binding))
      expect(client.growth_status[:canary]).to include(assessment_status: :unassessed)
      store(name, grade)
      scope[:feedback_id] = '4' * 64
      expect(client.growth_status[:canary]).to include(reason: :stale_decision)
      expect(Legion::LLM).to have_received(:structured).once
    end

    it 'allows no correction without an independently measured difference' do
      allow(evaluator).to receive(:compare_fixtures).and_return(failure.except(:counterexample))
      client.run_growth_cycle
      expect(reader.compare_candidate(reference: reference)).to include(assessment_status: :failed)
      expect(client.growth_status[:canary]).to include(revision_status: :held, reason: :missing_feedback)
      client.run_growth_cycle
      expect(Legion::LLM).to have_received(:structured).once
    end

    it 'rejects absent permission, the wrong evidence source and additional recovery before admission' do
      scope.delete(:feedback_id)
      expect(client.run_growth_cycle).to include(error: :invalid_feedback)
      scope.merge!(feedback_id: evidence_id, source: 'github')
      expect(client.run_growth_cycle).to include(error: :invalid_feedback)
      scope[:source] = 'operator'
      settings[:canary_limits][:max_recovery_attempts] = 1
      expect(client.run_growth_cycle).to include(error: :invalid_feedback)
      expect(Legion::LLM).not_to have_received(:structured)
    end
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

    it 'cannot count a proposal and its revision as independent evidence on another case' do
      candidate = measure({ path => source.sub(line, answer) }, passed: false, public_interface: false)
      allow(evaluator).to receive(:compare_fixtures).and_return(rejection.merge(candidate: candidate))
      expect(local.compare_candidate(reference: reference)).to include(assessment_status: :failed, effect: :unchanged)
      scope[:base_revision] = 'c' * 40
      reject_literal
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
    peers
    Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
      reject_literal
      expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
    end
  end

  it 'excludes the current verdict before applying a full evidence window' do
    peers
    policy = { practice: { history_limit: 2, attempt_limit: 2 } }
    Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
      reject_literal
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
      reject_literal
      expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
    end
  end

  it 'rejects mixed attempts, an altered prior source, and an edited receipt' do
    peers
    File.write(File.join(@root, 'source', 'item_2.rb'), "changed\n")
    reject_literal
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
  end

  it 'withdraws a saved decision when the referenced assessment disappears' do
    _, revision = peers
    reject_literal
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('statement')
    store("assessment-#{revision}", {})
    expect(client.growth_status[:canary]).to include(reason: :stale_decision)
    expect(client.run_growth_cycle).to include(error: :stale_decision)
    expect(Legion::LLM).to have_received(:structured).twice
  end

  it 'keeps a later held attempt as context without counting it as another outcome' do
    first, revision = peers
    reject_literal
    marker = 'e' * 64
    ids = { case_id: Digest::SHA256.hexdigest('problem-2'), original_candidate_id: first, revision_candidate_id: revision, decision_id: marker }
    store("attempt-#{marker}", ids.merge(started_at: Time.now.utc.to_i))
    store("attempt-#{marker}-failure", ids.merge(reason: 'invalid_edit'))
    expected = { attempts: 2, failures: 2, cases: 2, last_hold: include(candidate_id: revision, reason: 'invalid_edit') }
    expect(client.run_growth_cycle.dig(:canary, :decision, :practice)).to include(expected)
    expect(client.growth_status.dig(:canary, :decision, :practice)).to include(expected)
    expect(Legion::LLM).to have_received(:structured).twice do |messages:, **|
      input = Legion::JSON.load(messages.last[:content])
      next unless input[:previous_outcomes]

      expect(input).to include(last_ungraded_attempt: 'invalid_edit', previous_outcomes: include(cases: 2, attempts: 2))
    end
  end

  it 'identifies only a verified exact repetition and leaves it ungraded after restart' do
    peers
    reject_literal
    allow(editor).to receive(:edit_statement).with(hash_including(code: line)).and_return(success: false, reason: :invalid_edit)
    allow(Legion::LLM).to receive(:structured).and_return(reply(statement.merge(code: line)))
    expect(client.run_growth_cycle.fetch(:canary)).to include(reason: :invalid_edit, diagnosis: :unchanged_statement)
    expect(client.growth_status[:canary]).to include(attempt_reason: 'invalid_edit', diagnosis: :unchanged_statement)
    expect(client.run_growth_cycle).to include(status: 'task.skipped')
    expect(Legion::LLM).to have_received(:structured).twice
  end

  it 'does not infer equality from an error code or change the approved operation' do
    peers
    reject_literal
    allow(editor).to receive(:edit_statement).with(hash_including(code: answer)).and_return(success: false, reason: :invalid_edit)
    expect(client.run_growth_cycle.fetch(:canary)).not_to have_key(:diagnosis)
    expect(client.growth_status[:canary]).not_to have_key(:diagnosis)
  end

  it 'withholds insertion or a changed caller outside the declared location' do
    peers
    reject_literal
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
    ids = peers
    reject_literal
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
    expect(Legion::LLM).to have_received(:structured).twice
  end

  it 'uses a later independent pass as a recovery boundary despite rewritten older files' do
    peers
    peer(index: 3, offset: 1, failed: [])
    reject_literal
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
  end

  it 'does not admit a later pass from another repository as a recovery' do
    peers
    reject_literal
    previous(text: 'successful', identity: 'c' * 64, repo: 'other/repository', assessment_status: 'passed', failed_checks: [])
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('statement')
  end

  it 'revokes an earlier source that has been independently regraded' do
    peers
    reject_literal
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('statement')
    peers(failed: [])
    expect(client.growth_status[:canary]).to include(reason: :stale_decision)
    expect(Legion::LLM).to have_received(:structured).twice
  end

  it 'withholds an in-flight transfer when the source is revoked' do
    _, revision = peers
    reject_literal
    allow(Legion::LLM).to receive(:structured) do
      store("assessment-#{revision}", {})
      reply(statement)
    end
    expect(client.run_growth_cycle).to include(error: :stale_scope)
    expect(client.run_growth_cycle).to include(error: :already_attempted)
    expect(Legion::LLM).to have_received(:structured).twice
  end

  it 'withholds an in-flight experiment when its direct control disappears' do
    peers
    original = reject_literal
    allow(Legion::LLM).to receive(:structured) do
      store("assessment-#{original[:candidate_id]}", {})
      reply(statement)
    end
    expect(client.run_growth_cycle).to include(error: :stale_scope)
    expect(client.growth_status[:canary]).to include(assessment_status: :unassessed)
    expect(Dir.glob('revision-*.json', base: @root).grep_v(/attempt/)).to be_empty
    expect(Legion::LLM).to have_received(:structured).twice
  end

  it 'retires a consumed episode without calling a held or failed experiment successful' do
    peers
    # Both peer failures arrived between the first control and the later experiment.
    trial = peer(index: 3, offset: 120)
    grade = File.read(File.join(@root, "assessment-#{trial}.json"))
    identity = Legion::JSON.load(grade).fetch(:case_id)
    decision = { strategy: 'statement', practice: { experimental: true } }
    inputs = { direct_grade: Digest::SHA256.hexdigest(grade) }
    store("revision-attempt-#{identity}", case_id: identity, original_candidate_id: trial, decision: decision, practice_inputs: inputs,
                                          started_at: Time.now.utc.to_i - 10)
    reject_literal
    expect(client.run_growth_cycle.dig(:canary, :decision, :strategy)).to eq('literal')
    expect(client.growth_status[:canary]).to include(assessment_status: :pending, effect: :unassessed)
  end

  it 'allows a new experiment only after independent failures following the recovery' do
    peer(index: 3, offset: 120, failed: [])
    peers
    reject_literal
    expect(client.run_growth_cycle.dig(:canary, :decision, :practice)).to include(experimental: true, cases: 2)
  end
end
