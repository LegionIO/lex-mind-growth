# frozen_string_literal: true

require 'legion/extensions/mind_growth/helpers/repository_review'
require 'legion/extensions/mind_growth/helpers/change_operation'

RSpec.describe Legion::Extensions::MindGrowth::Helpers::ChangeOperation do
  let(:resolver) { described_class }
  let(:policy) { { history_limit: 256, max_checks: 10, min_failures: 2, citation_limit: 5 } }
  let(:repository) { 'LegionIO/lex-mind-growth' }
  let(:revision) { 'a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2' }
  let(:head_sha) { 'f6e5d4c3b2a1f6e5d4c3b2a1f6e5d4c3b2a1f6e5' }
  let(:context_path) { 'lib/legion/extensions/mind_growth/helpers/canary_practice.rb' }
  let(:governance_path) { 'lib/legion/extensions/mind_growth/runners/governance.rb' }
  let(:unrelated_path) { 'lib/legion/extensions/mind_growth/helpers/other.rb' }
  # Upstream grammar: sorted, unique, bounded repo-relative strings.
  let(:changed_paths) { [context_path, unrelated_path].sort }

  let(:finding) do
    { repository: repository, number: 42, kind: 'merged_pull_request',
      revision: revision, head_sha: head_sha,
      source_id: "github:#{repository}:pull:42",
      evidence_id: "github:#{repository}:pull:42:#{revision}",
      task_id: 10, parent_id: 9, relationship_id: 4,
      verified: true, success: false, status: 'task.failed', score: 0.0,
      origin_status: 'screened',
      checks: { failed: 1, passed: 3, pending: 0, skipped: 0 },
      changed_paths: changed_paths,
      occurred_at: '2025-03-01T14:00:00Z' }
  end

  # Targets carry the observed merge revision as their revision pin.
  let(:target_context) do
    { repository: repository,
      owner:      'Legion::Extensions::MindGrowth::Helpers::CanaryPractice',
      method:     'location_input',
      path:       context_path,
      revision:   revision }
  end

  let(:target_governance) do
    { repository: repository,
      owner:      'Legion::Extensions::MindGrowth::Runners::Governance',
      method:     'governance_stats',
      path:       governance_path,
      revision:   revision }
  end

  # Push findings through RepositoryReview.summarize to exercise the full
  # ingestion pipeline before resolution.  Synapse is intentionally absent:
  # the pipeline returns :synapse_unavailable and empty references, but
  # checks flow through with all original fields including changed_paths.
  def review(findings)
    reader = Legion::Extensions::MindGrowth::Helpers::RepositoryReview.new(policy: policy)
    reader.summarize(findings: findings, tenant_id: 'team', since: Time.now.utc - 86_400)
  end

  # --- provenance: a unique target resolves through the pipeline ---

  it 'resolves a confirmed failure to a unique target and preserves full evidence' do
    result = review([finding])
    checks = result[:checks]
    expect(checks.size).to eq(1)

    row = checks.first
    expect(row[:changed_paths]).to eq(changed_paths)

    resolved = resolver.resolve(row: row, targets: [target_context, target_governance])
    expect(resolved).to include(
      runner_class:  target_context[:owner],
      function:      target_context[:method],
      repository:    repository,
      path:          context_path,
      origin_status: 'screened',
      revision:      revision,
      head_sha:      head_sha,
      evidence_id:   finding[:evidence_id],
      number:        42,
      source_id:     finding[:source_id],
      changed_paths: changed_paths,
      checks:        finding[:checks]
    )
  end

  it 'takes owner and method only from the target, never from the row' do
    row = review([finding])[:checks].first
    resolved = resolver.resolve(row: row, targets: [target_context])
    expect(resolved[:runner_class]).to eq(target_context[:owner])
    expect(resolved[:function]).to eq(target_context[:method])
    expect(row).not_to have_key(:runner_class)
    expect(row).not_to have_key(:function)
  end

  # --- ambiguous operations: multiple targets share changed paths ---

  it 'rejects ambiguous resolution when two targets match changed paths' do
    both_changed = [context_path, governance_path, unrelated_path].sort
    ambiguous = finding.merge(changed_paths: both_changed)
    row = review([ambiguous])[:checks].first
    expect(row[:changed_paths]).to eq(both_changed)

    resolved = resolver.resolve(row: row, targets: [target_context, target_governance])
    expect(resolved).to be_nil
  end

  it 'rejects when the same target appears twice creating a duplicate binding' do
    row = review([finding])[:checks].first
    expect(resolver.resolve(row: row, targets: [target_context, target_context])).to be_nil
  end

  it 'rejects when no target path matches any changed path' do
    row = review([finding.merge(changed_paths: [unrelated_path])])[:checks].first
    resolved = resolver.resolve(row: row, targets: [target_context, target_governance])
    expect(resolved).to be_nil
  end

  # --- wrong repository ---

  it 'rejects when the finding repository does not match any target' do
    other_repo = finding.merge(repository:  'Other/project',
                               source_id:   'github:Other/project:pull:42',
                               evidence_id: "github:Other/project:pull:42:#{revision}")
    row = review([other_repo])[:checks].first
    resolved = resolver.resolve(row: row, targets: [target_context, target_governance])
    expect(resolved).to be_nil
  end

  # --- wrong SHA / invalid revision ---

  it 'rejects a finding with an invalid merge revision SHA' do
    bad_rev = finding.merge(revision: 'not-a-sha')
    row = review([bad_rev])[:checks].first
    expect(resolver.resolve(row: row, targets: [target_context])).to be_nil
  end

  it 'rejects a finding with an invalid head SHA' do
    bad_head = finding.merge(head_sha: 'ZZZZ' * 10)
    row = review([bad_head])[:checks].first
    expect(resolver.resolve(row: row, targets: [target_context])).to be_nil
  end

  it 'rejects when the target revision does not match the observed merge revision' do
    stale_target = target_context.merge(revision: 'b' * 40)
    row = review([finding])[:checks].first
    expect(resolver.resolve(row: row, targets: [stale_target])).to be_nil
  end

  # --- unverified / unscreened ---

  it 'rejects an unverified finding even when paths match' do
    unverified = finding.merge(verified: false, score: nil, status: 'task.skipped', success: false,
                               checks: { failed: 0, passed: 0, pending: 0, skipped: 0 })
    result = review([unverified])
    # Unverified merged PRs with no failed checks are not actionable
    expect(result[:checks]).to be_empty
  end

  it 'rejects a screened finding whose origin later expired to unverified' do
    expired = finding.merge(origin_status: 'unverified')
    row = review([expired])[:checks].first
    expect(resolver.resolve(row: row, targets: [target_context])).to be_nil
  end

  # --- wrong status or success ---

  it 'rejects a finding with success true despite failed checks' do
    contradicted = finding.merge(success: true)
    row = review([contradicted])[:checks].first
    expect(resolver.resolve(row: row, targets: [target_context])).to be_nil
  end

  it 'rejects a finding with a non-failed task status' do
    wrong_status = finding.merge(status: 'task.completed')
    row = review([wrong_status])[:checks].first
    expect(resolver.resolve(row: row, targets: [target_context])).to be_nil
  end

  # --- recovery: historical checks must not be promoted ---

  it 'rejects a historical recovery that passed on a later commit' do
    episode = { workflow_id: 'qa', check_name: 'unit',
                failures: [{ sha: 'e' * 40, completed_at: '2025-02-20T10:00:00Z', conclusion: 'FAILURE' },
                           { sha: 'f' * 40, completed_at: '2025-02-21T10:00:00Z', conclusion: 'FAILURE' }],
                recovery: { sha: head_sha, completed_at: '2025-03-01T12:00:00Z' } }
    history = { total: 1, examined: 1, incomplete: false, truncated: false, episodes: [episode] }
    green = finding.merge(verified: true, success: true, status: 'task.completed', score: 1.0,
                          checks: { failed: 0, passed: 4, pending: 0, skipped: 0 },
                          check_history: history)
    result = review([green])
    # Green merges go to historical_checks, not checks
    expect(result[:checks]).to be_empty
    expect(result[:historical_checks].size).to eq(1)

    # Even if the recovery row is passed directly, the resolver rejects it
    recovery = result[:historical_checks].first
    expect(resolver.resolve(row: recovery, targets: [target_context])).to be_nil
  end

  # --- missing or malformed changed_paths ---

  it 'rejects when changed_paths is absent' do
    row = review([finding.except(:changed_paths)])[:checks].first
    expect(row).not_to have_key(:changed_paths)
    expect(resolver.resolve(row: row, targets: [target_context])).to be_nil
  end

  it 'rejects when changed_paths is empty' do
    row = review([finding.merge(changed_paths: [])])[:checks].first
    expect(resolver.resolve(row: row, targets: [target_context])).to be_nil
  end

  it 'rejects changed_paths violating the collector ASCII grammar' do
    # Absolute, traversal, control chars, spaces, tildes, unicode
    [['/etc/passwd'], ['../secret.rb'], ["lib/ok.rb\x00bad"],
     ['lib/has space.rb'], ['lib/~user/file.rb'], ["lib/caf\xC3\xA9.rb"]].each do |bad_paths|
      row = review([finding.merge(changed_paths: bad_paths)])[:checks].first
      expect(resolver.resolve(row: row, targets: [target_context])).to be_nil
    end
  end

  it 'rejects unsorted or duplicate changed_paths' do
    unsorted = [unrelated_path, context_path]
    expect(unsorted).not_to eq(unsorted.sort)
    row = review([finding.merge(changed_paths: unsorted)])[:checks].first
    expect(resolver.resolve(row: row, targets: [target_context])).to be_nil

    duped = [context_path, context_path].sort
    row = review([finding.merge(changed_paths: duped)])[:checks].first
    expect(resolver.resolve(row: row, targets: [target_context])).to be_nil
  end

  # --- pending or false-success checks ---

  it 'rejects when required checks are still pending' do
    pending_checks = finding.merge(checks: { failed: 1, passed: 2, pending: 1, skipped: 0 })
    # RepositoryReview actionable? still admits it (failed > 0, verified, score 0.0)
    row = review([pending_checks])[:checks].first
    expect(resolver.resolve(row: row, targets: [target_context])).to be_nil
  end

  it 'rejects a false-success passthrough with score 1.0' do
    # A merged PR that passed all checks is not a failure
    green = finding.merge(score: 1.0, checks: { failed: 0, passed: 4, pending: 0, skipped: 0 })
    result = review([green])
    expect(result[:checks]).to be_empty
  end

  # --- empty or nil targets ---

  it 'returns nil for empty targets array' do
    row = review([finding])[:checks].first
    expect(resolver.resolve(row: row, targets: [])).to be_nil
  end

  it 'returns nil for nil row' do
    expect(resolver.resolve(row: nil, targets: [target_context])).to be_nil
  end

  # --- target with blank, missing or unsafe fields ---

  it 'skips targets whose path is nil or empty' do
    blank = target_context.merge(path: '')
    row = review([finding])[:checks].first
    expect(resolver.resolve(row: row, targets: [blank])).to be_nil

    nilpath = target_context.merge(path: nil)
    expect(resolver.resolve(row: row, targets: [nilpath])).to be_nil
  end

  it 'skips targets whose owner or method is nil or empty' do
    row = review([finding])[:checks].first
    [{ owner: '' }, { owner: nil }, { method: '' }, { method: nil }].each do |bad|
      broken = target_context.merge(bad)
      expect(resolver.resolve(row: row, targets: [broken])).to be_nil
    end
  end

  # --- original evidence preserved through RepositoryReview ---

  it 'preserves all original finding fields through RepositoryReview without stripping' do
    extra = finding.merge(custom_audit_field: 'retained', changed_paths: changed_paths)
    row = review([extra])[:checks].first
    expect(row[:custom_audit_field]).to eq('retained')
    expect(row[:changed_paths]).to eq(changed_paths)
    expect(row[:evidence_id]).to eq(finding[:evidence_id])
    expect(row[:origin_status]).to eq('screened')
    expect(row[:revision]).to eq(revision)
    expect(row[:head_sha]).to eq(head_sha)
  end
end
