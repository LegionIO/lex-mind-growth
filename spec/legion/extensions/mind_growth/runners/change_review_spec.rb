# frozen_string_literal: true

RSpec.describe Legion::Extensions::MindGrowth::Runners::Monitor, '.review_changes' do
  subject(:growth) { Legion::Extensions::MindGrowth::Client.new }

  let(:reader) { double('Eval technical findings') }
  let(:issue) do
    { repository: 'example/project', number: 8, kind: 'open_issue', title: 'Pending task is retried', evidence_id: 'issue8:rev1',
      source_id: 'issue8', revision: 'rev1', verified: false, score: nil, checks: nil, task_id: 6, relationship_id: 4,
      occurred_at: '2025-03-01T01:01:01Z', origin_status: 'screened' }
  end
  let(:red) do
    issue.merge(kind: 'merged_pull_request', number: 12, evidence_id: 'change12:abcd', source_id: 'change12', revision: 'abcd',
                verified: true, score: 0.0, checks: { failed: 1, passed: 2, skipped: 0, pending: 0 }, head_sha: 'c' * 40,
                task_id: 7, occurred_at: '2025-03-02T02:02:02Z')
  end

  before do
    stub_const('Legion::Extensions::Eval::Client', Class.new)
    allow(Legion::Extensions::Eval::Client).to receive(:new).and_return(reader)
    allow(reader).to receive(:technical_findings).and_return(success: true, findings: [issue])
  end

  it 'uses the host tenant and reads an issue as a question without a failure or recovery' do
    Legion::Settings.with_overlay(data: { tenant_id: 'tenant' }) do
      expect(growth.review_changes(tenant_id: 'other', findings: [red])).to include(success: true, measured: false, checks: [issue], recoveries: [])
    end
    expect(reader).to have_received(:technical_findings).with(tenant_id: 'tenant', since: kind_of(Time), limit: 256)
    item = growth.dream_agenda_items[:items].first
    expect(item[:content]).to include(model: :repository_change, question: a_string_including('example/project#8'))
    expect(item.dig(:content, :description)).to include('No failing check')
  end

  it 'keeps measured failed changes distinct from replayed tasks, missing checks and successful merges' do
    incomplete = red.merge(verified: false, score: nil, source_id: 'change14', evidence_id: 'unmeasured')
    green = red.merge(score: 1.0, checks: { passed: 2, failed: 0 }, source_id: 'change15', evidence_id: 'green')
    allow(reader).to receive(:technical_findings).and_return(success: true, findings: [red, red.merge(task_id: 9), incomplete, green])
    expect(growth.review_changes).to include(measured: true, checks: [red], recoveries: [])
    items = growth.dream_agenda_items.fetch(:items)
    expect(items.size).to eq(1)
    item = items.first
    expect(item.dig(:content, :evidence)).to include(evidence_id: red[:evidence_id], checks: red[:checks])
    expect(item.dig(:content, :evidence)).not_to have_key(:task_id)
  end

  it 'ranks measured failures first and supplies the bounded pool before a dream removes reviewed questions' do
    questions = Array.new(8) do |i|
      issue.merge(source_id: "issue-#{i}", evidence_id: "issue-#{i}:revision", task_id: i + 20, number: i + 20)
    end
    allow(reader).to receive(:technical_findings).and_return(success: true, findings: [*questions.first(6), red, *questions.drop(6)])
    expect(growth.review_changes[:checks]).to eq([red, *questions.first(4)])
    expect(growth.dream_agenda_items[:items].size).to eq(9)
    expect { growth.review_changes(limit: 0) }.to raise_error(ArgumentError, /change review limit/)
    Legion::Settings.with_overlay(extensions: { mind_growth: { technical_review: { history_limit: 7 } } }) do
      expect(growth.review_changes(limit: 50)[:checks].size).to eq(7)
      expect(growth.dream_agenda_items[:items].size).to eq(7)
    end
  end

  it 'keeps an issue open when a bare closure claim lacks independent verification' do
    merged = red.merge(closes: [8], score: 1.0, checks: { passed: 2, failed: 0 })
    allow(reader).to receive(:technical_findings).and_return(
      { success: true, findings: [merged.merge(repository: 'other/project'), issue] },
      { success: true, findings: [merged, issue] },
      { success: true, findings: [issue.merge(occurred_at: '2025-03-04T01:01:01Z'), merged] }
    )
    expect(growth.review_changes[:checks]).to eq([issue])
    expect(growth.review_changes).to include(checks: [issue], recoveries: [], references: [])
    expect(growth.review_changes[:checks].size).to eq(1)
  end

  it 'keeps verified changes separate by repository and cites the failed job once' do
    route = { review_task_id: 80, relationship_id: 4, synapse_id: 2, runner_class: 'Legion::Extensions::Eval::Canary::Runners::Technical',
              function: 'evaluate_change', task_ids: [3, 7], failures: 2, latest_at: Time.now.to_i, repository: issue[:repository],
              origin_status: 'screened' }
    repaired = route.merge(task_ids: [14, 17], recovery_id: 23, repository: 'other/project')
    stub_const('Legion::Extensions::Synapse::Client', Class.new)
    synapse = double('Synapse reader')
    allow(Legion::Extensions::Synapse::Client).to receive(:new).and_return(synapse)
    allow(synapse).to receive(:workflow_reviews).and_return(success: true, checks: [route, route.except(:repository)], recoveries: [repaired])
    allow(reader).to receive(:technical_findings).and_return(success: true, findings: [red])
    expect(growth.review_workflow).to include(checks: [route.merge(jobs: 2)], recoveries: [repaired.merge(jobs: 2)])
    agenda = growth.dream_agenda_items
    expect(agenda[:items].size).to eq(1)
    expect(agenda.dig(:items, 0, :content, :evidence, :changes)).to contain_exactly(include(evidence_id: red[:evidence_id]))
    expect(agenda.dig(:items, 0, :content, :description)).to include('example/project')
    expect(agenda.dig(:recoveries, 0, :description)).to include('other/project')
  end

  it 'leaves unverified origins visible for human review without using them to choose independent work' do
    raw = [issue.except(:origin_status), red.merge(origin_status: 'unverified')]
    allow(reader).to receive(:technical_findings).and_return(success: true, findings: raw)
    expect(growth.review_changes[:checks]).to match_array(raw)
    expect(growth.review_changes(independent_only: true)[:checks]).to be_empty
    expect(growth.dream_agenda_items[:items]).to be_empty
    expect(reader).to have_received(:technical_findings).with(tenant_id: nil, since: kind_of(Time), limit: 256).exactly(3).times
    allow(reader).to receive(:technical_findings).and_return(success: true, findings: [red, issue])
    expect(growth.dream_agenda_items[:items].size).to eq(2)
  end

  it 'never revives an older screened issue when a newer unscreened revision supersedes it' do
    newest = issue.merge(origin_status: 'unverified', revision: 'rev2', evidence_id: 'issue8:rev2')
    allow(reader).to receive(:technical_findings).and_return(success: true, findings: [newest, issue])
    expect(growth.review_changes[:checks]).to eq([newest])
    expect(growth.dream_agenda_items[:items]).to be_empty
  end

  it 'does no shared reads on synchronous questions, explicit inventories, tenant mismatches or opt-outs' do
    growth.dream_agenda_items(technical_only: true)
    growth.dream_agenda_items(existing_extensions: [:attention])
    [{ enabled: false }, { tenant_id: 'other' }].each do |workflow|
      Legion::Settings.with_overlay(extensions: { mind_growth: { workflow_review: workflow } }) do
        expect(growth.review_changes).to include(measured: false, checks: [])
      end
    end
    expect(reader).not_to have_received(:technical_findings)
  end
end
