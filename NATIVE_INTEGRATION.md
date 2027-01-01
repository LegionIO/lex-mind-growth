# Opt-in native host contract

Use an existing LegionIO development bundle that resolves this Growth checkout
and compatible Codegen/Eval companions. No dependency or Gemfile is added by this
check. The supplied host may be a local working tree; execution records its real
loaded source hashes and does not claim its Git HEAD describes uncommitted code.

From that host checkout:

```sh
LEGION_NATIVE_HOST="$PWD" bundle exec ruby /path/to/lex-mind-growth/spec/support/native_growth/run.rb
```

This launches the stock `legionio start` executable in the full process role,
with a private temporary HOME, settings, SQLite, cache, logs and loopback port.
Only transport uses the supported Lite mode. It leaves the user's daemon, data,
credentials and settings alone. Only the test-owned process is signalled at exit.

The intentionally incomplete public mechanics fixture is actually executed by
the scheduled Growth actor, normal Runner, native behavioral evaluator and its
trusted RSpec child. Three checks produce one genuine failure and two passing
requirements. A second scheduled tick must reuse the immutable evaluation without
rerunning the child. Missing native dependencies, unavailable actor/evaluator,
pending/zero checks, wrong source, a model call, or a changed replay fails the
command; there are no skip or fabricated-approval paths.

This is an engine/custody regression check, not a repair-performance, approval,
adoption, C comparison, or autonomous-growth demonstration. The standard Growth
RSpec suite only checks the pure evidence guards; it does not require a local
daemon, model, private checkpoint, workstation path or credentials. A successful
host check prints actual IDs, digests, counts and PIDs and removes its disposable
workspace. On failure, its error identifies the private workspace for inspection.

For the frozen context baseline instead, pass `LEGION_GROWTH_ENROLLMENT_FILE`
to the same command. The driver uses the enrolled Growth scopes in a fresh
workspace, disables repair and adoption, and keeps model routing off. The
check requires the eight mapped guards to pass and exactly the four mapped
omissions to fail, with one native child execution and a scheduled replay.
Neither host check authorizes a scored run.

## Successor comparison

The first two feedback proposals are private, separate attempts against the
same selected source. Growth compares the actual request bytes with their
invocation records, retaining the original obligations and checking for new
approved binding context. Incidental changes are inconclusive. Identical
edits are a terminal tie, not a scorecard. Both distinct edits must pass the
independent verifier and pinned reviewer before any transfer request.

`comparison-private/qualification-<arm>.json` binds each review to the
proposal pair. Eval sees opaque arms, not the assignments or proposal inputs.
Only a clean Eval win can authorize use of the already recorded winning
review. Missing evidence stops progression, not another dispatch. Selection
does not prove use: require cold invocation, restart, and reversal on rollback.

## Bounded native correction

Automatic correction is separately opt-in; the host smoke check above remains
no-model. An ordinary local worker uses the existing `GrowthCycle` actor and
`run_growth_cycle` Runner path. There is no additional queue or remote entry.
Freeze the complete startup policy before admitting the job.

The closed baseline request has these exact fields:

- `mode: 'baseline'`, `trial_id`, and `run_id`.
- `scope_path` and `scope_sha256`, plus `source_root` and the approved relative
  Ruby `path`.
- `spec_path`/`spec_sha256`, `prelude_path`/`prelude_sha256`, and
  `suite_path`/`suite_sha256`. The suite file supplies the frozen execution map.

Paths to control files and the source root are canonical absolute paths; each
digest identifies the exact bytes. A baseline has no `proposal_path` or
`proposal_sha256`. Its operator scope has an objective and pinned file manifest.
Use truthful repository/base-revision identity for a repository scope. A fixture
instead uses an `asset` with `kind` (`qualification_fixture` or
`behavioral_fixture`), `id`, and the target source digest; it supplies no invented
Git identity. Reviewed trusted specs execute real Ruby in a private child process.

Set `local_verification.repair.scope` to the permitted statement boundaries:

```ruby
repair_scope = {
  path: 'lib/worker.rb', source_sha256: approved_source_digest,
  task: approved_objective,
  statements: [{ method: 'transform', line: approved_line, sha256: approved_statement_digest }]
}
```

`task` must equal the pinned operator objective. The statement digest is produced
from the original statement text, not a proposed answer. Native Codegen must
resolve each statement inside its declared existing method. Only those complete
statements may change; surrounding bytes and signatures stay intact.

The relevant startup settings are:

```ruby
{
  extensions: {
    mind_growth: {
      enabled: true, autonomous_build: true, base_path: private_worker_root,
      canary_limits: { max_revisions: 1, output_tokens: 2048 },
      local_verification: {
        enabled: true, request: approved_baseline_request,
        repair: {
          enabled: true, scope: repair_scope,
          provider: nil, instance: nil, model: nil,
          seed: nil, temperature: nil, top_p: nil
        }
      }
    }
  }
}
```

The private worker root must already exist outside the daemon working tree.
Nil route and sampling options are omitted from the request so the ordinary host
router supplies its defaults. The proposal still explicitly requests the
configured `canary_limits.output_tokens`; a private route output of `nil` does
not remove that cap. Choose the preauthorized limit before the baseline. Routing
attempts are limited to one; transport retries remain part of the host's frozen
trial configuration and budget.

The first tick publishes `baseline_recorded` with `replayed: false` and never
generates. A later verified replay of a genuinely failed baseline may call
`CandidateRepair.advance` only while the startup repair opt-in and one-revision
ceiling remain valid. Passed, unassessed and review-held outcomes do not qualify.
The model chooses literal edits from the approved source; it receives actual
failed/passing check identities, not a reference solution or expected values.

A valid response becomes an inert `revision_generated` proposal. A following
tick restores it by ID and independently grades the same frozen suite. Fixture
grades return `revision_evaluated` and always `approved: false`, even when the
repair qualifies. True self-changes retain the ordinary independent review and
separate scoped adoption policy. No skipped task or refused review promotes code.

Custody joins the published `evaluation-record-<id>.json` to
`repair-attempt-<parent-id>.json` and `repair-<parent-id>.json`. The proposal binds
the actual parent record hash, admission hash, native request/response metadata,
raw response hash, edits and candidate digests. Regrade writes
`repair-verification-<generation-id>.json` and publishes
`verification-record-<verification-id>.json`. These files are immutable history;
replaying the same job reuses the saved proposal/grade rather than renewing a
model or test budget. Preserve failures and refusals as outcomes.

## Retained-parent episodes

An authenticated `local_adoption.retained_parent` descriptor binds the retained
decision, active source set and original lineage store. A new episode has its
own verification workspace; it does not copy approval records or renumber the
parent. Archived approvals are read in their producing contexts. Rollback and
reselection append to the original lineage.

The ordinary cold episode worker measures the new baseline and produces its
repair through the primary's bounded router. The primary consumes the saved
proposal for independent review without loading the retained proposer. Recovery
authenticates the original admission and reply; it never regenerates an input
to replace the original producer PID or grants disk-only retained-use credit.

Contract preparation and next-job admission must supply the authenticated parent
and new scope. A saved retention decision alone does not start another episode.
