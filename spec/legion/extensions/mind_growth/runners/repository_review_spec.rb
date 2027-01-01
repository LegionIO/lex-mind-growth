# frozen_string_literal: true

RSpec.describe 'Independent repository references' do
  subject(:growth) { Legion::Extensions::MindGrowth::Client.new }

  let(:evaluation) { double('Eval findings') }
  let(:synapse) { double('Synapse issue challenges') }
  let(:repository) { 'example/sample' }
  let(:opened) { '2025-03-01T14:00:00Z' }
  let(:closed) { '2025-03-04T14:00:00Z' }
  let(:issue) do
    { repository: repository, number: 2, kind: 'open_issue', revision: opened, occurred_at: opened, title: 'Unexpected retry',
      source_id: 'issue2', evidence_id: 'issue2-v1', task_id: 4, parent_id: 3, relationship_id: 3, verified: false, score: nil, origin_status: 'screened' }
  end
  let(:closer) { { repository: repository, number: 6, sha: 'a' * 40, at: closed } }
  let(:link) { { number: 2, state: 'CLOSED', state_reason: 'COMPLETED', closed_at: closed, reopened_at: nil, closer: closer } }
  let(:checks) { { failed: 0, passed: 4, pending: 0, skipped: 0 } }
  let(:merge) do
    { repository: repository, number: 6, kind: 'merged_pull_request', revision: closer[:sha], occurred_at: closed,
      title: 'Limit retries', head_sha: 'b' * 40, source_id: 'pr6', evidence_id: 'pr6-v1', task_id: 8,
      relationship_id: 3, verified: true, score: 1.0, checks: checks, parent_id: 7, origin_status: 'screened',
      closes: [issue[:number]], issue_links: { truncated: false, issues: [link] } }
  end
  let(:review) do
    { repository: repository, issue_number: issue[:number], issue_revision: issue[:revision], issue_evidence_id: issue[:evidence_id],
      change_number: merge[:number], revision: merge[:revision], head_sha: merge[:head_sha], checks: checks,
      change_evidence_id: merge[:evidence_id], task_id: 8, relationship_id: 3, synapse_id: 5, proposal_id: 15, challenge_id: 21,
      origin_status: 'screened', source_origin_status: 'screened', target_origin_status: 'screened',
      source_task_id: 4, source_parent_id: 3, parent_id: 7,
      status: 'verified_closure', basis: 'observed_issue', eligible_reference: true }
  end

  before do
    stub_const('Legion::Extensions::Eval::Client', Class.new)
    stub_const('Legion::Extensions::Synapse::Client', Class.new)
    allow(Legion::Extensions::Eval::Client).to receive(:new).and_return(evaluation)
    allow(Legion::Extensions::Synapse::Client).to receive(:new).and_return(synapse)
    allow(evaluation).to receive(:technical_findings).and_return(success: true, findings: [merge, issue])
    allow(synapse).to receive(:issue_reviews).and_return(success: true, reviews: [review])
  end

  it 'provides scoped verified references without granting a personal or behavioral grade' do
    Legion::Settings.with_overlay(data: { tenant_id: 'team' }) do
      report = growth.review_changes
      expect(report[:references]).to contain_exactly(include(repository: repository, issue_number: 2, change_number: 6, revision: closer[:sha]))
      expect(report).to include(checks: [], recoveries: [])
    end
    expect(synapse).to have_received(:issue_reviews).once.with(tenant_id: 'team', since: kind_of(Time), limit: kind_of(Integer))
    expect(evaluation).to have_received(:technical_findings).once.with(tenant_id: 'team', since: kind_of(Time), limit: kind_of(Integer))
  end

  it 'rejects unrelated or incomplete challenge evidence, including a newer withdrawal' do
    [{ repository: 'other/project' }, { status: 'pending' }, { eligible_reference: false }, { task_id: 90 }, { relationship_id: 2 },
     { head_sha: 'f' * 40 }, { checks: checks.merge(pending: 1) }, { issue_evidence_id: 'later' },
     { change_evidence_id: 'earlier' }, { revision: 'c' * 40 }].each do |mismatch|
      allow(synapse).to receive(:issue_reviews).and_return(success: true, reviews: [review.merge(mismatch)])
      expect(growth.review_changes).to include(references: [], checks: [issue])
    end
    allow(synapse).to receive(:issue_reviews).and_return(success: true, reviews: [review.merge(status: 'reopened', eligible_reference: false), review])
    expect(growth.review_changes).to include(references: [], checks: [issue])
  end

  it 'requires a closed issue, the actual merge, complete check evidence and no later reopen' do
    [{ state: 'OPEN' }, { state_reason: 'NOT_PLANNED' }, { reopened_at: '2025-04-20T00:00:00Z' },
     { closer: closer.merge(number: 7) }, { closer: closer.merge(sha: 'b' * 40) },
     { closer: closer.merge(repository: 'other/repo') }].each do |change|
      changed = merge.merge(issue_links: { truncated: false, issues: [link.merge(change)] })
      allow(evaluation).to receive(:technical_findings).and_return(success: true, findings: [changed, issue])
      expect(growth.review_changes).to include(references: [], checks: [issue])
    end

    [{ verified: false }, { checks: checks.merge(failed: 1) }, { checks: checks.merge(pending: 1) },
     { score: nil }, { issue_links: { truncated: true, issues: [link] } }].each do |change|
      allow(evaluation).to receive(:technical_findings).and_return(success: true, findings: [merge.merge(change), issue])
      expect(growth.review_changes).to include(references: [], checks: [issue])
    end
  end

  it 'preserves a confirmed historical closure without reopening the issue or granting new eligibility' do
    historical = review.merge(origin_status: 'unverified', source_origin_status: 'unverified', eligible_reference: false,
                              challenge_outcome: 'correct')
    allow(synapse).to receive(:issue_reviews).and_return(success: true, reviews: [historical])
    allow(evaluation).to receive(:technical_findings).and_return(success: true, findings: [merge, issue.except(:origin_status)])
    report = growth.review_changes
    expect(report).to include(references: [], checks: [])
    expect(report[:eligibility]).to contain_exactly(include(status: 'verified_closure', challenge_id: 21, eligible_reference: false))
    expect(growth.dream_agenda_items[:items]).to be_empty
  end

  it 'keeps a closed issue out of new work after the merge origin expires and still recognizes a real reopening' do
    expired = review.merge(origin_status: 'unverified', target_origin_status: 'unverified', eligible_reference: false,
                           challenge_outcome: 'correct')
    target = merge.merge(origin_status: 'unverified')
    allow(synapse).to receive(:issue_reviews).and_return(success: true, reviews: [expired])
    allow(evaluation).to receive(:technical_findings).and_return(success: true, findings: [target, issue])
    expect(growth.review_changes(independent_only: true)).to include(references: [], checks: [], historical_checks: [])
    expect(growth.dream_agenda_items[:items]).to be_empty
    expect(evaluation).to have_received(:technical_findings).twice

    reopened = issue.merge(revision: '2025-03-05T14:00:00Z', occurred_at: '2025-03-05T14:00:00Z', evidence_id: 'issue2-v2')
    allow(evaluation).to receive(:technical_findings).and_return(success: true, findings: [reopened, target, issue])
    expect(growth.review_changes(independent_only: true)).to include(references: [], checks: [reopened])
    allow(evaluation).to receive(:technical_findings).and_return(success: true, findings: [reopened.merge(origin_status: 'unverified'), target, issue])
    expect(growth.dream_agenda_items[:items]).to be_empty
  end

  it 'retains an open check when the companion is absent or cannot verify the review' do
    hide_const('Legion::Extensions::Synapse::Client')
    expect(growth.review_changes).to include(references: [], checks: [issue], reference_status: :synapse_unavailable)
  end

  it 'uses repeated failures within one PR for one historical question without a current failure or recovery' do
    sample = { workflow_id: 'suite', check_name: 'unit', failures: [{ sha: 'e' * 40 }, { sha: 'f' * 40 }], recovery: { sha: 'b' * 40 } }
    history = { total: 3, examined: 3, incomplete: false, truncated: false, episodes: [sample, sample.merge(check_name: 'lint')] }
    row = merge.merge(check_history: history)
    allow(evaluation).to receive(:technical_findings).and_return(success: true, findings: [row, issue])
    result = growth.review_changes
    expect(result).to include(checks: [], recoveries: [])
    expect(result[:historical_checks]).to contain_exactly(include(repository: repository, number: 6))
    expect(result.dig(:historical_checks, 0, :episodes).map { |record| record[:check_name] }).to eq(%w[unit lint])
    agenda = growth.dream_agenda_items
    expect(agenda[:items]).to contain_exactly(include(content: include(model: :repository_history)))
    expect(agenda[:recoveries]).to be_empty

    [history.merge(incomplete: true), history.merge(truncated: true), history.merge(episodes: [sample.merge(recovery: nil)]),
     history.merge(episodes: [sample.merge(failures: [{ sha: 'e' * 40 }] * 2)])].each do |invalid|
      allow(evaluation).to receive(:technical_findings).and_return(success: true, findings: [row.merge(check_history: invalid)])
      expect(growth.review_changes[:historical_checks]).to be_empty
    end
  end

  it 'admits a verified next measurement without inventing a previous issue observation' do
    source = merge.merge(number: 5, source_id: 'pr5', evidence_id: 'pr5-v1', task_id: 4, parent_id: 3)
    allow(evaluation).to receive(:technical_findings).and_return(success: true, findings: [merge, source])
    next_measurement = review.except(:issue_revision, :issue_evidence_id).merge(basis: 'next_measurement')
    allow(synapse).to receive(:issue_reviews).and_return(success: true, reviews: [next_measurement])
    expect(growth.review_changes[:references]).to contain_exactly(include(issue_number: 2, basis: 'next_measurement'))
  end
end
