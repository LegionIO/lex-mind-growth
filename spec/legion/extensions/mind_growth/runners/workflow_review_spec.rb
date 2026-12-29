# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Monitor, '.review_workflow' do
  subject(:monitor) { described_class }

  let(:now) { Time.now.to_i }
  let(:dream) { Legion::Extensions::MindGrowth::Runners::DreamIdeation }
  let(:reader) { double('optional Synapse report reader') }
  let(:route) do
    { review_task_id: 109, synapse_id: 22, relationship_id: 9, runner_class: 'Example::Runners::Projects',
      function: 'submit', failures: 2, task_ids: [17, 23], latest_at: now - 12, proposal_id: 8, challenge_id: 14, jobs: 2 }
  end

  def supply(checks: [], recoveries: [])
    stub_const('Legion::Extensions::Synapse::Client', Class.new)
    allow(Legion::Extensions::Synapse::Client).to receive(:new).and_return(reader)
    allow(reader).to receive(:workflow_reviews).and_return(success: true, checks: checks, recoveries: recoveries)
  end

  it 'keeps optional, disconnected, empty and malformed reports unmeasured' do
    expect(monitor.review_workflow).to include(success: false, measured: false, reason: :synapse_unavailable)
    stub_const('Legion::Extensions::Synapse::Client', Class.new)
    expect(monitor.review_workflow).to include(reason: :synapse_unavailable)
    supply
    expect(monitor.review_workflow).to include(reason: :insufficient_evidence, checks: [], recoveries: [])
    allow(reader).to receive(:workflow_reviews).and_return(success: false, reason: :unavailable)
    expect(monitor.review_workflow).to include(measured: false, reason: :unavailable)
    allow(reader).to receive(:workflow_reviews).and_return(success: true, checks: nil, recoveries: [])
    expect(monitor.review_workflow).to include(measured: false, reason: :invalid_report)
    allow(reader).to receive(:workflow_reviews).and_raise(NoMethodError, 'broken reader')
    expect { monitor.review_workflow }.to raise_error(NoMethodError, /broken reader/)
  end

  it 'reads only the configured tenant and ignores injected reports and task parameters' do
    supply(checks: [route])
    result = Legion::Extensions::MindGrowth::Client.new.review_workflow(now: now, tenant_id: 'other', checks: [route.merge(task_ids: [991, 992])])
    expect(result).to include(success: true, measured: true, checks: [route])
    expect(reader).to have_received(:workflow_reviews).with(tenant_id: nil, limit: 5, since: Time.at(now - 604_800).utc)
    policy = { workflow_review: { tenant_id: 'example' }, technical_review: { max_checks: 2, window_seconds: 30 } }
    Legion::Settings.with_overlay(data: { tenant_id: 'example' }, extensions: { mind_growth: policy }) do
      expect(monitor.review_workflow(now: now)).to include(success: true)
    end
    expect(reader).to have_received(:workflow_reviews).with(tenant_id: 'example', limit: 2, since: Time.at(now - 30).utc)
  end

  it 'inherits only the host tenant when the optional constraint is absent' do
    supply(checks: [route])
    Legion::Settings.with_overlay(data: { tenant_id: 'local' }) do
      expect(monitor.review_workflow(tenant_id: 'other')).to include(measured: true)
    end
    expect(reader).to have_received(:workflow_reviews).once.with(hash_including(tenant_id: 'local'))
  end

  it 'does not cross tenant boundaries or fall back to shared data on a mismatch' do
    supply(checks: [route])
    expect(reader).not_to receive(:workflow_reviews)
    [nil, 'elsewhere'].each do |tenant|
      Legion::Settings.with_overlay(data: { tenant_id: tenant }, extensions: { mind_growth: { workflow_review: { tenant_id: 'local' } } }) do
        expect(monitor.review_workflow(tenant_id: 'local')).to include(measured: false, reason: :tenant_mismatch)
      end
    end
  end

  it 'never fetches shared records for real-time personal questions or a supplied inventory' do
    supply(checks: [route])
    expect(reader).not_to receive(:workflow_reviews)
    dream.dream_agenda_items(technical_only: true)
    dream.dream_agenda_items(existing_extensions: [:attention])
    [{ enabled: false }, { workflow_review: { enabled: false } }].each do |policy|
      Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
        expect(monitor.review_workflow).to include(reason: :disabled, measured: false)
        expect(dream.dream_agenda_items[:items]).to be_empty
      end
    end
  end

  it 'rejects multi-tenant selectors and invalid limits before reading shared evidence' do
    supply(checks: [route])
    expect(reader).not_to receive(:workflow_reviews)
    [{ workflow_review: { tenant_id: %w[alpha beta] } }, { technical_review: { max_checks: 0 } }].each do |policy|
      Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
        expect { monitor.review_workflow }.to raise_error(ArgumentError, /review\./)
      end
    end
  end

  it 'rejects stale, self-referential, uncorroborated and overlapping receipts' do
    [route.merge(task_ids: [17, 17]), route.merge(task_ids: [17, 109]), route.merge(task_ids: []), route.merge(task_ids: [17]),
     route.merge(task_ids: [17, '23']), route.merge(synapse_id: nil), route.merge(review_task_id: 0),
     route.merge(function: 'not an operation'), route.merge(latest_at: now + 1),
     route.merge(latest_at: now - 604_801), route.merge(failures: 1, task_ids: [17]),
     route.merge(function: 'review_workflow', runner_class: 'Legion::Extensions::Synapse::Runners::GaiaReport'),
     route.merge(function: 'review_workflow', runner_class: monitor.name)].each do |row|
      supply(checks: [row])
      expect(monitor.review_workflow(now: now)).to include(measured: false, checks: [], recoveries: [])
    end
    supply(recoveries: [route, route.merge(recovery_id: 17), route.merge(recovery_id: 109)])
    expect(monitor.review_workflow).to include(measured: false, recoveries: [])
  end

  it 'keeps the latest episode per route and only the configured number of citations' do
    second = route.merge(synapse_id: 44, relationship_id: 55, task_ids: [34, 51])
    closed = route.merge(review_task_id: 125, recovery_id: 77, latest_at: now)
    supply(checks: [route, second], recoveries: [closed])
    Legion::Settings.with_overlay(extensions: { mind_growth: { technical_review: { citation_limit: 1 } } }) do
      report = monitor.review_workflow(now: now)
      expect(report[:checks]).to contain_exactly(include(relationship_id: 55, task_ids: [51]))
      expect(report[:recoveries]).to contain_exactly(include(relationship_id: 9, task_ids: [23], recovery_id: 77))
    end
    supply(checks: [route], recoveries: [route.merge(recovery_id: 59)])
    expect(monitor.review_workflow).to include(measured: false, checks: [], recoveries: [])
  end

  it 'puts actionable evidence into the full dream and preserves its identity across repeated report jobs' do
    supply(checks: [route.merge(payload: 'unrelated task content', user: 'unrelated operator')])
    expect(Legion::Extensions::MindGrowth::Runners::Proposer).not_to receive(:propose_concept)
    expect(Legion::Extensions::MindGrowth::Runners::Builder).not_to receive(:build_extension)
    expect(Legion::Extensions::MindGrowth::Runners::Analyzer).not_to receive(:recommend_practice)
    result = dream.dream_agenda_items
    expect(result).to include(success: true, count: 1)
    item = result.fetch(:items).first
    expect(item).to include(type: :architectural_gap, weight: 1.0)
    expect(item[:content]).to include(model: :workflow_execution, gap_name: 'Example::Runners::Projects#submit',
                                      description: a_string_including('2 failed'), question: a_string_including('proposal'))
    expect(item.dig(:content, :evidence)).to eq(route.except(:review_task_id, :latest_at))
    expect(Legion::JSON.dump(item)).not_to include('unrelated')
    supply(checks: [route.merge(review_task_id: 112)])
    expect(dream.dream_agenda_items).to eq(result)
  end

  it 'cites the first recovery once without creating another problem' do
    closed = route.merge(recovery_id: 99, latest_at: now).except(:proposal_id, :challenge_id)
    supply(recoveries: [closed])
    result = dream.dream_agenda_items
    expect(result).to include(success: true, count: 0, items: [], reason: :verified_recovery)
    record = result[:recoveries].first
    expect(record).to include(recovery_task_id: 99, recovery_id: a_string_matching(/\A[0-9a-f]{64}\z/),
                              task_ids: [17, 23], description: a_string_including('Projects#submit', 'completed'))
    supply(recoveries: [closed.merge(review_task_id: 118)])
    expect(dream.dream_agenda_items[:recoveries]).to eq(result[:recoveries])
  end

  it 'avoids repeating the local question about the same failed operation' do
    supply(checks: [route.except(:proposal_id, :challenge_id)])
    local = route.slice(:runner_class, :function, :failures).merge(coverage: 0.0, attempts: 2, evidence_ids: %w[local1 local2])
    allow(monitor).to receive(:review_outcomes).and_return(success: true, measured: true, checks: [local], recoveries: [])
    expect(dream.dream_agenda_items[:items].map { |item| item.dig(:content, :model) }).to eq([:workflow_execution])
    expect(dream.dream_agenda_items(technical_only: true)[:items].map { |item| item.dig(:content, :model) }).to eq([:technical_execution])
  end

  it 'uses only an explicit linked grade and keeps recovery identity stable as the review is graded' do
    closed = route.merge(recovery_id: 99, latest_at: now)
    supply(recoveries: [closed])
    initial = dream.dream_agenda_items[:recoveries].first
    expect(initial[:description]).not_to include('prediction')
    supply(recoveries: [closed.merge(challenge_outcome: 'incorrect')])
    graded = dream.dream_agenda_items[:recoveries].first
    expect(graded).to include(recovery_id: initial[:recovery_id], challenge_outcome: 'incorrect', description: a_string_including('disproved'))
    supply(recoveries: [closed.merge(challenge_outcome: 'correct')])
    expect(dream.dream_agenda_items[:recoveries].first[:description]).to include('confirmed the prediction')
    [closed.merge(challenge_outcome: 'not a grade'), closed.except(:challenge_id).merge(challenge_outcome: 'incorrect')].each do |invalid|
      supply(recoveries: [invalid])
      expect(monitor.review_workflow[:recoveries].first).not_to have_key(:challenge_outcome)
    end
  end

  it 'keeps prediction, independent observation and grade separate from the later recovery' do
    closed = route.merge(recovery_id: 99)
    supply(recoveries: [closed])
    identity = dream.dream_agenda_items.fetch(:recoveries).first.fetch(:recovery_id)
    %w[failed success].product(%w[failed success]).each do |predicted, observed|
      detail = { predicted_outcome: predicted, observed_outcome: observed,
                 challenge_outcome: predicted == observed ? 'correct' : 'incorrect' }
      supply(checks: [route.merge(detail)])
      expect(monitor.review_workflow[:checks]).to contain_exactly(include(detail))
      expect(dream.dream_agenda_items.dig(:items, 0, :content, :evidence)).to include(detail)
      supply(recoveries: [closed.merge(detail, owner: 'private', message: 'private')])
      record = dream.dream_agenda_items[:recoveries].first
      expect(record).to include(detail.merge(recovery_id: identity, recovery_task_id: 99))
      expect(record).not_to have_key(:owner)
      expect(record).not_to have_key(:message)
    end
  end

  it 'does not manufacture an observed delivery from a pending prediction, old grade or recovery' do
    [{ predicted_outcome: 'failed' }, { predicted_outcome: 'success', challenge_outcome: 'incorrect' }, { challenge_outcome: 'correct' }].each do |detail|
      supply(recoveries: [route.merge(detail, recovery_id: 117)])
      record = dream.dream_agenda_items[:recoveries].first
      expect(record).to include(detail)
      expect(record).not_to have_key(:observed_outcome)
      expect(record[:description]).not_to include('predicted failure')
    end
  end

  it 'withholds contradictory or unlinked labels without inventing a different technical episode' do
    complete = { challenge_outcome: 'correct', predicted_outcome: 'failed', observed_outcome: 'failed' }
    [complete.merge(observed_outcome: 'success'), complete.merge(predicted_outcome: 'other'), complete.merge(challenge_outcome: 'incorrect'),
     complete.merge(observed_outcome: false), complete.merge(proposal_id: nil), complete.merge(challenge_id: nil),
     complete.except(:challenge_outcome), complete.except(:predicted_outcome)].each do |detail|
      supply(checks: [route.merge(detail)])
      row = monitor.review_workflow.fetch(:checks).first
      expect(row.slice(*complete.keys)).to be_empty
      expect(row).to include(route.slice(:task_ids, :relationship_id, :synapse_id, :failures))
    end
  end

  it 'does not let a successful standalone task close an open relationship to the same function' do
    supply(checks: [route])
    local = route.slice(:runner_class, :function, :failures).merge(recovery_id: 'a' * 64, description: 'A standalone task completed')
    other = local.merge(function: 'another', recovery_id: 'b' * 64)
    allow(monitor).to receive(:review_outcomes).and_return(success: true, measured: true, checks: [], recoveries: [local, other])
    agenda = dream.dream_agenda_items
    expect(agenda[:recoveries]).to eq([other])
    expect(agenda[:items].map { |item| item.dig(:content, :model) }).to eq([:workflow_execution])
    expect(dream.dream_agenda_items(technical_only: true)[:recoveries]).to eq([local, other])
  end

  it 'keeps a GitHub workflow factual until every contributing delivery was screened' do
    repository = route.merge(repository: 'example/project', runner_class: 'Legion::Extensions::Eval::Canary::Runners::Technical',
                             function: 'evaluate_change')
    [repository, repository.merge(origin_status: 'unverified'), repository.merge(origin_status: true)].each do |row|
      supply(checks: [row])
      expect(monitor.review_workflow[:checks]).to eq([row])
      expect(dream.dream_agenda_items[:items]).to be_empty
      supply(recoveries: [row.merge(recovery_id: 85)])
      expect(monitor.review_workflow[:recoveries].size).to eq(1)
      expect(dream.dream_agenda_items[:recoveries]).to be_empty
    end
    supply(checks: [repository.merge(origin_status: 'screened'), route.merge(relationship_id: 25)])
    expect(dream.dream_agenda_items[:items].size).to eq(2)
  end

  it 'distinguishes two relationships to the same destination' do
    closed = route.merge(relationship_id: 55, synapse_id: 66, task_ids: [70, 72], recovery_id: 88)
    supply(checks: [route], recoveries: [closed])
    agenda = dream.dream_agenda_items
    expect(agenda[:recoveries]).to contain_exactly(include(description: a_string_including('separate route')))
    expect(agenda[:items].first.dig(:content, :evidence, :relationship_id)).to eq(9)
  end

  it 'includes authenticated complete episode job count independently of citation truncation' do
    wide = route.merge(task_ids: [10, 20, 30, 40, 50], failures: 5)
    supply(checks: [wide])
    Legion::Settings.with_overlay(extensions: { mind_growth: { technical_review: { citation_limit: 2 } } }) do
      report = monitor.review_workflow(now: now)
      check = report[:checks].first
      expect(check[:task_ids]).to eq([40, 50])
      expect(check[:jobs]).to eq(5)
    end
  end
end
