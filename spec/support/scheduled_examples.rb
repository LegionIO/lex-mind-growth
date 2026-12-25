# frozen_string_literal: true

RSpec.shared_examples 'scheduled measured comparisons' do
  let(:document) { { case_id: checksum(scope.values_at(:repository, :base_revision, :objective, :files) + [{ source: 'operator' }]) } }
  let(:control_path) { File.join(@root, "control-#{checksum(document)}.json") }
  let(:runtime_control) do
    owner = stub_const('Printer', Class.new do
      def display(text) = text
      def show(text) = text
      def notify(text) = text
    end)
    api = location.merge(receiver: :printer, method: owner.public_instance_method(:display))
    Struct.new(:reference, :public_interface, :fixture_measurements).new(reference, api, measurements)
  end

  before do
    scope[:assessment_sha256] = checksum(document)
    File.write(control_path, Legion::JSON.dump(document))
    observation = detail
    measurements.define_singleton_method(:discrepancy) { |attempted:, **| observation if attempted.name == :show }
    allow(evaluator).to receive(:measurement_control).with(document: document, case_id: document[:case_id], sources: files,
                                                           location: location, choices: choices, measurement_id: evidence_id).and_return(runtime_control)
  end

  def overlap(entered:, release:)
    config = settings
    worker = Thread.new do
      Legion::Settings.with_overlay(extensions: { mind_growth: config }) { client.run_growth_cycle }
    end
    begin
      Timeout.timeout(5) { entered.pop }
      expect(client.run_growth_cycle).to include(status: 'task.skipped', error: :assessment_busy)
      expect(client.growth_status[:canary]).to include(reason: :assessment_busy)
    ensure
      release << true
      worker.join
    end
    worker.value[:canary]
  end

  it 'never grades during a status read or accepts an alternative local reviewer' do
    expect(client.growth_status[:canary]).to include(reason: :not_started)
    first = client.run_growth_cycle.fetch(:canary)
    expect(first).to include(assessment_status: :pending, generated: true)
    expect(client.growth_status[:canary]).to include(assessment_status: :pending, generated: false)
    expect(reader.compare_candidate(reference: reference)).to include(reason: :scheduled_assessment, assessment_status: :unassessed)
    expect(evaluator).not_to have_received(:compare_fixtures)
    expect(Dir.glob('assessment-*.json', base: @root)).to be_empty
  end

  it 'closes a direct pass, retains its admission and never spends a second attempt' do
    allow(Legion::LLM).to receive(:structured).and_return(reply({ member: 'display' }))
    allow(evaluator).to receive(:compare_fixtures).and_return(member_report(true).merge(measures: complete))
    direct = client.run_growth_cycle.fetch(:canary)
    marker = saved("attempt-#{direct[:case_id]}")
    proposal = saved("candidate-#{direct[:case_id]}")
    expect(proposal[:admission_sha256]).to eq(checksum(marker))
    graded = client.run_growth_cycle
    expect(graded).not_to have_key(:gaia_private)
    expect(graded).to include(success: true, canary: include(assessment_recorded: true, assessment_status: :passed))
    expect(graded[:canary]).not_to have_key(:measurement_effect)
    receipt = saved("assessment-#{direct[:candidate_id]}")
    expect(receipt[:admission_id]).to eq(checksum([checksum(marker), checksum(proposal)]))
    expect(client.run_growth_cycle).to include(status: 'task.skipped', canary: include(assessment_status: :passed))
    expect(evaluator).to have_received(:compare_fixtures).once
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'keeps a correction that repairs one measurement and breaks another failed after restart' do
    original = client.run_growth_cycle.fetch(:canary)
    expect(client.run_growth_cycle[:canary]).to include(assessment_status: :failed, revision_status: :ready)
    receipt = saved("assessment-#{original[:candidate_id]}")
    correction = client.run_growth_cycle.fetch(:canary)
    expect(correction).to include(assessment_status: :pending, feedback_digest: checksum(receipt))
    expect(correction).not_to have_key(:measurement_effect)
    after = client.run_growth_cycle.fetch(:canary)
    expect(after).to include(assessment_recorded: true, assessment_status: :failed, effect: :unchanged, measurement_changes: movements)
    expect(after[:measurement_effect]).to eq(:mixed)
    expect(after).not_to have_key(:technical_question)
    restored = client.growth_status[:canary]
    expect(restored.dig(:technical_question, :candidate_id)).to eq(correction[:candidate_id])
    question = 'Which independent test would catch copies (1 to 0, expected 1) while keeping records at 2 (previously 1)?'
    expect(restored.dig(:technical_question, :question)).to eq(question)
    expect(client.review_changes[:canary_question]).to eq(restored[:technical_question])
    expect(Legion::Extensions::MindGrowth::Runners::Monitor.review_changes).not_to have_key(:canary_question)
    expect(restored.except(:technical_question)).to eq(after.except(:assessment_recorded))
    expect(client.run_growth_cycle).to include(status: 'task.skipped')
    expect(saved("assessment-#{original[:candidate_id]}")).to eq(receipt)
    expect(evaluator).to have_received(:compare_fixtures).twice
    expect(Legion::LLM).to have_received(:structured).twice
  end

  it 'reports a regression without changing the failed rubric, receipt or number of grade events' do
    changed.merge!(retain: {}, repair: preserved[:repair].merge(changed[:repair]))
    movements.merge!(resolved: [], unresolved: ['records'])
    3.times { client.run_growth_cycle }
    grader = Legion::Extensions::MindGrowth::Helpers::Canary.new
    allow(grader.log).to receive(:info)
    result = grader.run
    summary = { assessment_status: :failed, effect: :unchanged, measurement_effect: :regressed, measurement_changes: movements }
    expect(result).to include(summary)
    question = 'Which independent test would catch copies (1 to 0, expected 1), records (still 1, expected 2)?'
    expect(result.dig(:technical_question, :question)).to eq(question)
    expect(saved("assessment-#{result[:candidate_id]}")).not_to have_key(:measurement_effect)
    expect(client.growth_status[:canary]).to include(summary)
    expect(grader.run).to include(summary)
    expect(grader.log).to have_received(:info).once.with("operation=compare_candidate candidate_id=#{result[:candidate_id]} " \
                                                         'status=failed failed_checks=public_interface effect=unchanged measurement_effect=regressed')
  end

  it 'reports a partial improvement even though the same rubric still fails' do
    remaining = { pending: { expected: 1, observed: 0 } }
    preserved[:repair].merge!(remaining)
    changed.merge!(retain: complete[:retain], repair: remaining)
    movements.merge!(retained: ['copies'], regressed: [], unresolved: ['pending'])
    3.times { client.run_growth_cycle }
    summary = { assessment_status: :failed, effect: :unchanged, measurement_effect: :improved, measurement_changes: movements }
    expect(client.run_growth_cycle[:canary]).to include(summary)
    expect(client.growth_status[:canary]).to include(summary)
    question = client.review_changes.dig(:canary_question, :question)
    expect(question).to include('pending (still 0, expected 1)', 'copies at 1', 'records at 2 (previously 1)')
  end

  it 'keeps an unchanged measurement set distinct from new regressions' do
    changed.merge!(retain: preserved[:retain], repair: { records: { expected: 2, observed: 0 } })
    movements.merge!(retained: ['copies'], resolved: [], regressed: [], unresolved: ['records'])
    3.times { client.run_growth_cycle }
    summary = { assessment_status: :failed, effect: :unchanged, measurement_effect: :unchanged }
    expect(client.run_growth_cycle[:canary]).to include(summary)
    expect(client.growth_status[:canary]).to include(summary)
    expect(client.review_changes.dig(:canary_question, :question)).to include('records (1 to 0, expected 2)', 'copies at 1')
  end

  it 'omits the measurement effect when the independent comparison loses verification' do
    3.times { client.run_growth_cycle }
    allow(evaluator).to receive(:compare_fixtures).and_return(followup_report.merge(verified: false))
    grader = Legion::Extensions::MindGrowth::Helpers::Canary.new
    allow(grader.log).to receive(:info)
    result = grader.run
    expect(result).to include(assessment_status: :unassessed, effect: :unassessed)
    expect(result).not_to have_key(:measurement_effect)
    expect(client.review_changes).not_to have_key(:canary_question)
    expect(client.growth_status[:canary]).not_to have_key(:measurement_effect)
    expect(grader.log).not_to have_received(:info).with(a_string_including('measurement_effect='))
  end

  it 'removes only the measured failure from the correction and enforces the original attempt limit' do
    allow(Legion::LLM).to receive(:structured).and_return(reply({ member: 'show' }))
    original = client.run_growth_cycle.fetch(:canary)
    expect(client.run_growth_cycle[:canary]).to include(assessment_status: :failed, revision_status: :ready)
    expect(Legion::Extensions::MindGrowth::Client.new.run_growth_cycle).to include(error: :unchanged_candidate)
    expect(client.run_growth_cycle).to include(status: 'task.skipped')
    offered = []
    expect(Legion::LLM).to have_received(:structured).twice do |schema:, **|
      offered << schema.dig(:schema, :properties, :edits, :items, :properties, :member, :enum)
    end
    expect(offered).to eq([options.keys, options.keys - ['show']])
    expect(saved("candidate-#{original[:case_id]}").fetch(:edits)).to eq([options.fetch('show')])
    expect(evaluator).to have_received(:compare_fixtures).once
  end

  it 'excludes concurrent admissions and comparisons across clients' do
    entered = Queue.new
    release = Queue.new
    allow(Legion::LLM).to receive(:structured) do
      entered << true
      Timeout.timeout(5) { release.pop }
      reply({ member: 'show' })
    end
    expect(overlap(entered: entered, release: release)).to include(assessment_status: :pending)
    allow(evaluator).to receive(:compare_fixtures) do
      entered << true
      Timeout.timeout(5) { release.pop }
      initial_report
    end
    expect(overlap(entered: entered, release: release)).to include(assessment_recorded: true, assessment_status: :failed)
    expect(evaluator).to have_received(:compare_fixtures).once
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'holds a missing approval, links, changed bytes, a noncanonical document and an unavailable control' do
    backup = File.join(@root, 'backup.json')
    File.rename(control_path, backup)
    expect(client.run_growth_cycle).to include(error: :invalid_assessment)
    File.symlink(backup, control_path)
    expect(client.run_growth_cycle).to include(error: :invalid_assessment)
    File.unlink(control_path)
    File.link(backup, control_path)
    expect(client.run_growth_cycle).to include(error: :invalid_assessment)
    File.unlink(control_path)
    File.write(control_path, '{}')
    expect(client.run_growth_cycle).to include(error: :invalid_assessment)
    alternate = "#{Legion::JSON.dump(document)}\n"
    scope[:assessment_sha256] = Digest::SHA256.hexdigest(alternate)
    File.write(File.join(@root, "control-#{scope[:assessment_sha256]}.json"), alternate)
    expect(client.run_growth_cycle).to include(error: :invalid_assessment)
    expect(evaluator).not_to have_received(:measurement_control)
    File.write(control_path, Legion::JSON.dump(document))
    scope[:assessment_sha256] = checksum(document)
    allow(evaluator).to receive(:measurement_control).and_return(nil)
    expect(client.run_growth_cycle).to include(error: :invalid_assessment)
    expect(Legion::LLM).not_to have_received(:structured)
    expect(Dir.glob('attempt-*.json', base: @root)).to be_empty
  end

  it 'requires the original budget and admission even if another case produced the same operation' do
    first = client.run_growth_cycle.fetch(:canary)
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { max_revisions: 0 } } }) do
      expect(client.run_growth_cycle).to include(error: :stale_decision)
    end
    key = "attempt-#{first[:case_id]}"
    store(key, saved(key).merge(call_id: '0' * 24))
    expect(client.run_growth_cycle).to include(error: :stale_decision)
    expect(evaluator).not_to have_received(:compare_fixtures)
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'withdraws an in-flight evaluation if the control changes' do
    client.run_growth_cycle
    allow(evaluator).to receive(:compare_fixtures) do
      File.write(control_path, '{}')
      initial_report
    end
    expect(client.run_growth_cycle).to include(error: :stale_scope)
    expect(Dir.glob('assessment-*.json', base: @root)).to be_empty
    expect(client.run_growth_cycle).to include(error: :invalid_assessment)
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'preserves a prior manual case and refuses to enable automatic grading retroactively' do
    digest = scope.delete(:assessment_sha256)
    first = client.run_growth_cycle.fetch(:canary)
    scope[:assessment_sha256] = digest
    expect(client.run_growth_cycle).to include(error: :stale_decision)
    scope.delete(:assessment_sha256)
    expect(client.growth_status[:canary]).to include(candidate_id: first[:candidate_id], assessment_status: :pending)
    expect(evaluator).not_to have_received(:compare_fixtures)
  end

  it 'keeps the job visible and the zero-revision grade terminal even when a runner argument asks for a correction' do
    Legion::Settings.with_overlay(extensions: { mind_growth: { canary_limits: { max_revisions: 0 } } }) do
      direct = client.run_growth_cycle(max_revisions: 1)
      expect(direct).not_to have_key(:gaia_private)
      graded = client.run_growth_cycle(force: true, max_revisions: 1, reference: reference)
      expect(graded).not_to have_key(:gaia_private)
      expect(graded).to include(success: true, canary: include(assessment_recorded: true, assessment_status: :failed))
      expect(graded[:canary]).not_to have_key(:revision_status)
      expect(saved("assessment-#{graded[:canary][:candidate_id]}")).not_to have_key(:feedback)
      terminal = client.run_growth_cycle
      expect(terminal).not_to have_key(:gaia_private)
      expect(terminal).to include(status: 'task.skipped')
      expect(Legion::LLM).to have_received(:structured).once
    end
  end

  it 'rejects a copied score when another workspace produced the identical proposal' do
    direct = client.run_growth_cycle[:canary]
    client.run_growth_cycle
    key = "assessment-#{direct[:candidate_id]}"
    Dir.mktmpdir('isolated', Etc.systmpdir) do |dir|
      other = File.realpath(dir)
      Dir.mkdir(File.join(other, 'source'))
      files.each { |name, text| File.write(File.join(other, 'source', name), text) }
      File.write(File.join(other, File.basename(control_path)), File.read(control_path))
      Legion::Settings.with_overlay(extensions: { mind_growth: { base_path: other } }) do
        allow(Legion::LLM).to receive(:structured).and_return(reply({ member: 'show' }))
        duplicate = client.run_growth_cycle[:canary]
        expect(duplicate[:candidate_id]).to eq(direct[:candidate_id])
        File.write(File.join(other, "#{key}.json"), Legion::JSON.dump(saved(key)))
        expect(client.run_growth_cycle).to include(status: 'task.skipped', canary: include(assessment_status: :unassessed))
        expect(Legion::LLM).to have_received(:structured).twice
      end
    end
  end

  it 'withdraws a scheduled recovery from future practice when its independent control disappears' do
    movements.merge!(retained: ['copies'], regressed: [])
    allow(Legion::LLM).to receive(:structured).and_return(reply({ member: 'show' }), reply({ member: 'display' }))
    allow(evaluator).to receive(:compare_fixtures).and_return(initial_report, member_report(true).merge(measures: complete))
    first = client.run_growth_cycle[:canary]
    expect(client.run_growth_cycle[:canary]).to include(assessment_status: :failed, revision_status: :ready)
    revision = client.run_growth_cycle[:canary]
    expect(client.run_growth_cycle[:canary]).to include(assessment_status: :passed)
    receipts = [first, revision].map { |row| saved("assessment-#{row[:candidate_id]}") }
    scope.delete(:assessment_sha256)
    approve_new_caller
    expect(preview).to include(cases: 1, reason: 'prior_verified_recovery')
    File.rename(control_path, File.join(@root, 'withdrawn.json'))
    expect(preview).to be_nil
    expect([first, revision].map { |row| saved("assessment-#{row[:candidate_id]}") }).to eq(receipts)
  end

  [true, false].each do |retain|
    it "refuses a rebound observation with different counts when retention is #{retain}" do
      scope[:retain_checks] = retain
      first = client.run_growth_cycle.fetch(:canary)
      expect(client.run_growth_cycle[:canary]).to include(assessment_status: :failed, revision_status: :ready)
      key = "assessment-#{first[:candidate_id]}"
      grade = saved(key)
      changed_observation = grade.fetch(:feedback).fetch(:observation).merge(observed_count: 0)
      grade[:feedback] = { observation: changed_observation, binding: checksum([evidence_id, grade.except(:feedback), changed_observation]) }
      store(key, grade)
      expect(client.run_growth_cycle).to include(status: 'task.skipped', canary: include(assessment_status: :unassessed))
      expect(Legion::LLM).to have_received(:structured).once
    end
  end
end
