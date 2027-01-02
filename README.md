# lex-mind-growth

**Version** 0.3.118

A LegionIO cognitive architecture extension for autonomous cognitive expansion. Analyzes the current extension ecosystem against five reference cognitive models (Global Workspace, Free Energy Principle, Dual Process, Somatic Marker, Working Memory), identifies capability gaps, proposes new extensions to address them, evaluates proposals through a multi-dimensional scoring pipeline, and manages a staged build lifecycle for approved proposals.

Install with `bundle add lex-mind-growth` on Ruby 3.4 or later. Model operations
use the public `Legion::LLM` API in `legion-llm` 0.16.41 or later. The Analyzer runs
standalone. A LegionIO host discovers the extension and supplies its timer and runner
infrastructure. GAIA remains an optional integration.
Read-only Analyzer, Monitor and DreamIdeation queries can load without Eval or
Exec. Isolated transfer execution loads those optional helpers only when used.
For live read-only comparison checks, set `LEGION_MIND_GROWTH_WORKSPACE` to an absolute workspace path. The check reads comparison artifacts and `recursion-evidence.json` from that workspace; when configured, missing evidence fails the check rather than silently passing.

## What It Does

Provides an autonomous growth loop for the cognitive architecture across multiple dimensions:

1. **Analyze** — compare the consolidated `lex-agentic-self` metacognition subsystem catalog against reference model requirements to find gaps. An empty or unavailable inventory stops growth before proposal creation.
2. **Propose** — generate concept proposals for missing capabilities, scored on novelty, fit, cognitive value, implementability, and composability. Optional LLM enrichment and redundancy checking.
3. **Build** — scaffold, implement, test, validate and register. A missing stage or an empty test run stops the proposal before registration. Only a completed pipeline reaches `:passing`. Version 0.3.41 also carries the successor-on-base reactor through cold-load handoff, blinded Eval comparison, and outcome-driven adoption or rollback.
4. **Validate** — confirm proposal structure and fitness of live extensions
5. **Govern** — vote-based governance with quorum and risk tiers
6. **Monitor** — health scoring, usage stats, decay detection, and auto-pruning
7. **Evolve** — identify weak extensions and retain diagnostic comparisons. Reported metrics can record a winner but cannot replace an implementation; independent qualification and the existing selection owner control deployment.
8. **Swarm** — retain collaboration charters, proposals, attributed ballots and status. A role-only parallel build is held until original managed request custody exists.
9. **Introspect** — retrospective session reports, trend analysis, and learning extraction
10. **CLI** — Inspect local proposals and status with `legionio ai mind-growth` in a host that loads this extension.

## Local demand assessment

An existing local project owner can supply paired `project_ref:` and
`request_ref:` to `client.run_growth_cycle`. Growth first reconciles an already
admitted request through the original owner's status and terminal receipts. This
does not reopen intake or create another project, request or origin. The actual
bound Growth root retains its normal native handoff.

An unadmitted request still reads its uniquely declared `technical_need` material
through Developer custody. Missing, changed or ambiguous original material stays
held. Deterministic assessment creates no project, request, trial or selection;
an eligible repair/create response uses the existing native admission and
relationship for the original request.

`ContractPreparation#assess_request(request:, inventory:, **)` calculates advice
from a bounded version-1 technical need, the current Catalog snapshot and original
immutable scoped proof receipts. It considers unannotated operations, installed
workflows and independently evidenced compositions. Results describe reuse,
composition, measured repair, scoped creation, an explicit requester commission,
or waiting; they do not choose or execute an implementation. Unknown meaning
remains unknown. The calculation has a zero-model budget and preserves the
original request, inventory revision, evidence and reconsideration conditions.

`client.suggest_compositions(extensions: [], inventory:, evidence:)` adds a pure
typed branch to the existing Composer. It derives distinct operation pairs and a
literal object mapping only from current registrations and independent scoped
contracts, including an incompatible alternative. Suggestions contain inactive
native Manifest data. They do not install a workflow or mutate CompositionMap.
Omitting both typed inputs preserves the existing idea heuristic.

`growth_status[:assessments]` exposes retained assessments and references with
missing result/use explicit. Historical canary status restores its original
grades, attempt refusals, feedback and diagnostics through shared receipt checks.
Status does not run Canary, call a model, grade, build or write a new admission.
Original schema1 agent-fixture records retain their static, non-executing
comparison in Growth's versioned compatibility reader. Those reports cannot
qualify managed work. Explicit static/measured public-interface comparisons keep
their supported Eval contract; managed qualification consumes original native
schema2 assessment receipts.
Managed publication requires the existing explicit verification pin, independent
qualification, exact original parent bytes and current native owner checks.
Unknown selection/qualification versions remain untouched. Qualification and the
human release decision stay separate.

`CandidateVerification#import_assessment(project_ref:, request_ref:,
assessment_ref:, assessment_digest:)` reads the original terminal result through
Developer's pure `Helpers::RequestStatus.read` interface. It requires the exact
request revision, scope, result effect and independently committed Eval schema-2
assessment. The imported immutable record keeps qualification separate from human
release approval; it contains no synthesized approval. A completed construction
without an independent grade cannot qualify. Negative measurements remain recorded,
and changed, withdrawn or unavailable original custody withholds a saved
qualification. Importing and reading do not execute a candidate or rerun Eval.

`growth_status[:managed_requests]` uses that same pure owner reader, preserving
the original terminal result, assessment and effect references without dispatch.
Older Developer installations without this interface return an unavailable
observation. A quorum, role label or diagnostic competition cannot select code.

The existing hourly local wake observes retained original references even when
autonomous construction is disabled or Codegen/Exec is absent. A filename only
permits the wake; the runner rechecks enablement, shutdown, bounded evidence and
the authentic current owner. Unavailable evidence stays held. Observation creates
no proposal or request and performs no model call, qualification or selection.
Explicit independent inventory, canary, enrollment, operator and rollback calls
retain their existing paths.

Managed `LocalAdoption#load_selected` rebuilds an inert execution descriptor;
it never requires the selected Ruby in the daemon. Without an actual verified
owner context it withholds the offer until an ordinary owner invocation can
recheck it. Rollback authenticates original immutable invocation/source receipts,
then separately checks the parent's current eligibility. Historical evidence
cannot authorize new use, and a late observation cannot automatically reselect a
rolled-back generation.

The existing rollback command can authenticate an original managed source archive
without a legacy Canary scope. It still requires the exact selected generation
and LocalAdoption's original owner, parent and release checks.

A restored baseline offers an inert execution descriptor only when the original
control explicitly links its pre-admission implementation material and untouched
source vector. Missing historical descriptors remain unavailable. Restoration
never derives an executable parent by replacing bytes in the candidate descriptor.

An enrollment's explicit generation route does not select an unspecified
independent reviewer. Reviewers omitted by the caller remain dynamically routed
by SSoT; existing explicit review determinations are preserved.

`SelectedGrowthRequest#construction_input(project_ref:, request_ref:)` returns
neutral source/input material updates for the original owner's explicit request
creation or revision. The owner retains the other declared materials and uses
its existing compare-and-swap API; this read never writes another stage's slot
or submits work. It preserves the exact original UTF-8 public-input bytes and
separate selection, source-set and execution commitments.

`RetainedRepairUse#project_use(project_ref:, request_ref:, operation_id:,
receipt_ref:, receipt_digest:)` reads the original observation operation and its
committed receipt. It checks the actual cold Exec invocation and returned String,
then the declared construction successor and context lineage. Matching an offered
buffer, cached answer or native callable return cannot establish positive remote
submission. Such evidence remains execution or
matched-input evidence with consumption unknown; it grants no benefit or gain.

The gem packages its CLI policy for the existing dormant host registry. The
legacy host binding remains the active command owner until the host explicitly
retires it; registration reuses that class.

## Optional GAIA integration

Mind Growth runs independently of GAIA. A co-located GAIA host can register a
phase probe at startup and withdraw it at shutdown. Standalone installs and hosts
without the probe return `reason: :gaia_not_available` on verification or timing.
Set `extensions.mind_growth.enabled` to `false` to disable the probe.

`Legion::Extensions::MindGrowth::Runners::DreamIdeation.dream_agenda_items` supplies Imagination with `:architectural_gap`
items containing a weight and a content hash with `gap_name`, `model`, `coverage`,
`description`, `question` and supporting `evidence`. GAIA owns schedules,
episode history and any action taken in response to those items.

The default inventory uses Self's catalog. When the host exposes built components,
the analyzer checks registered Global Workspace and Predictive Coding functions.
An unavailable operation stays `unverified`. A full catalog describes known
interfaces only. Runtime outcomes are measured separately. Supplying
`existing_extensions:` uses only the supplied inventory, including named rows
or `lex-*` names, and excludes local receipts from that assessment.

The host currently supports `lex-agentic-attention` and its `filter_signals` function
in `:sensory_processing`. The host must already have observed that phase doing
meaningful work on ordinary ambient input. Verification uses a fresh runner and a
synthetic signal. It never runs a heartbeat, drains queued messages, or loads
generated code. `Wirer.wire_extension` and related status, enable and disable
operations refer to local verification records. They cannot change GAIA's schedule.

`IntegrationTester.test_extension_in_tick` requires the exact registered extension,
runner, function and phase. A nonempty `test_args:` returns
`reason: :unsupported_test_args`. `IntegrationTester.benchmark_tick` reports
`scope: :isolated_phase`. An explicit `with_extension:` must match the registered
package. Replacing or withdrawing the host invalidates previous registrations.

## Technical recovery checks

With `lex-agentic-learning` 0.1.17 or later and its local Apollo receipt store
available, the host can ask which operations need a recovery check.

```ruby
report = Legion::Extensions::MindGrowth::Runners::Monitor.review_outcomes
if report[:measured]
  report[:checks].each do |check|
    puts [check[:runner_class], check[:function], check[:failures], check[:evidence_ids]].inspect
  end
end
```

The reader groups distinct, tracked task receipts by runner and function. The
latest success closes earlier failures of that pair, including receipts recorded
in the same second. By default, two new failures open a check. The next dream
can ask what changed and what result would establish recovery. The review
creates no tasks or builds, retains no second journal and never treats failure
as a preference.

An empty, disabled or unavailable history returns `success: false`,
`measured: false`, a reason and an empty `checks` array. A measured window can
have zero open checks. `failure_count` counts all observed failures in that
window, including resolved ones. `checks` lists only unresolved episodes.
The separate `recoveries` array cites the prior failures and the first
successful receipt that closed each operation's latest episode. More
successes keep the same recovery ID. A new failure retracts the resolved
entry even before it reaches the threshold for a new check.
The source is local to this installation. The check includes identifiers and
counts and omits the original inputs and outputs.

Use `dream_agenda_items(technical_only: true)` to recheck the same open questions
before acting, without inspecting the capability catalog. Match the runner,
function and evidence IDs. A stale proposal cannot establish recovery.

## Workflow reviews

An operator can inspect the existing route with `legionio workflow gaia-review --status`.
The route needs Tasker 0.4.2 or later, Synapse 0.4.43 or later and a tracked
Executive `Goals#advance` receipt. An enrolled route starts one technical review
when an Executive goal reaches `ready`.
Mind Growth does not create relationships, start a timer for this read or
require a new schedule.

With Synapse 0.4.43 or later, the local client can inspect the latest confirmed
workflow review.

```ruby
client = Legion::Extensions::MindGrowth::Client.new
review = client.review_workflow
review[:checks].each do |finding|
  p finding.slice(:relationship_id, :task_ids, :review_task_id, :proposal_id, :challenge_id)
end
review[:recoveries].each do |finding|
  p finding.slice(:relationship_id, :recovery_id, :predicted_outcome, :observed_outcome, :challenge_outcome)
end
```

Each full dream can use the verified report to ask a concrete question about
the failing operation. A standalone task succeeding does not close a broken
route. Its first independent successful delivery supplies the recovery evidence.
If Synapse has graded its prediction, the next review can distinguish a
prediction that came true from one that was disproved. New report IDs alone
do not create new evidence. `technical_only: true` stays local and performs
no shared workflow reads on the synchronous conversation path.

When Synapse supplies them, `predicted_outcome` and `observed_outcome` use
`failed` or `success` for the delivery that tested the prediction.
`challenge_outcome` is the separate `correct` or `incorrect` grade. The
delivery that recovered a route may be later. An ungraded prediction or
an older grade can lack the observed result. Contradictory fields are
withheld. None of these labels changes the recovery identifier.

The report describes delivery behavior. It cannot set a personal preference,
grant permission for a build, or change the route. When the source is
unavailable, disabled or empty, the result contains `measured: false`.
Each finding's `jobs` retains Synapse's complete confirmed failure count;
`task_ids` is a bounded citation list and can be shorter.

`growth_status` reads recorded reactor history from the configured workspace even
when a current enrollment is held. Its separate `enrollment` field describes
control compatibility. Reading status preserves the original history and admits
no work.

### Independent repository findings

On a host with the GitHub-to-Eval relationship configured, `client.review_changes`
reads confirmed results from the optional Eval 0.3.16 client. A full dream
can ask what would reproduce an open issue, or which independent test to run
after a measured failure on a pull request head. A merge alone awards no credit.
The reader observes the configured tenant, time window and check limit.
It reads stored receipts without contacting GitHub. Supplying an explicit inventory or requesting
`technical_only: true` keeps this shared read off the conversation path.

With Synapse 0.4.44, a route shared across repositories keeps each repository’s
measurements separate. A tracked failure already cited by a workflow check is
attached to that question once. A passing change in a different repository
cannot close it. A later passing change in the same one describes route health,
without establishing that a previous defect was corrected.

For a reference decision, use Eval 0.3.18's source-ordered history with
Synapse 0.4.45 or later. `client.review_changes` exposes the following views.

* `eligibility` lists independent challenges, including pending or
  unconfirmed results. `backfill: true` marks historical intake. It provides
  no evidence of predicting a future merge.
* `references` contains a change only when the exact stored Eval task,
  relationship, repository, issue, closing commit, pull request head and
  completed required checks agree with the independent Synapse decision.
  An author's claim, an unrelated pass or an earlier closure followed by
  a reopening cannot qualify.
* `historical_checks` summarizes a complete history of repeated failures
  across distinct commits followed by a successful run of the same required
  check. Each change contributes one historical question even when several
  checks failed. It never becomes a current failure or a partner grade.
* `research` appears when the newest independently confirmed history has a
  recurring check that also failed repeatedly and later passed on an earlier
  independent change. The reader chooses the most frequently failing check
  among the cited episodes before looking for a match. The repository,
  relationship, workflow and check must match. The source tasks, review tasks
  and commits must be distinct. This comparison requires at least two
  citations. It enriches one existing question in the full dream and adds
  no job or approval.

Inspect `research[:sample]` and `research[:comparison]` to compare the last
failed and first passing revisions. A change to the checking policy can make
the same code pass. `research[:repair]` stays `:unassessed`. A separate
evaluation must establish what changed. A withdrawn reference removes the
comparison from the next review.

For a confirmed comparison or recurring failure, the question includes a
short reference derived from the workflow ID and check name. Known Ruby lint,
test and version checks have fixed descriptions. Other jobs use “required
check” with their reference. The original labels stay in the local evidence.
The display reference does not affect eligibility or journal identity.

The local summary defaults to `technical_review.max_checks` per view.
`client.review_changes(limit: 20)` requests more records within
`technical_review.history_limit`. Full dreams examine the bounded pool
before removing questions with signatures already present in the journal.
Imagination still limits how many items enter a single dream.
The separate source limits in Eval and Synapse also apply.

For screened independent work, pair GitHub 0.3.12, Eval 0.3.20 and Synapse
0.4.48 or later. These companions remain optional for standalone analysis.
The default report preserves technical observations and the original challenge
outcomes. Use `client.review_changes(independent_only: true)` to inspect the
findings available to a full dream or a scoped GitHub proposal. This read
requires the exact `origin_status` value `screened` from Eval. A missing,
unverified or superseded origin cannot supply a new independent task.
One bounded read retains closed-issue facts even when the merge is no longer
eligible. The original question stays closed unless a new observation shows
that the issue reopened. The source reader can confirm an earlier receipt under the current policy
without modifying the historical observation. Mind Growth performs no
network request to do this.

Eligible references require Synapse to confirm the origin of the challenge
source, the observed answer and the pair. Both Eval rows must still match
their parent and child task IDs, repository and relationship within the
bounded history. This check runs before the report's display limit.
The earlier change supporting a research question must also be screened.
For `client.review_workflow(independent_only: true)`, the Synapse report
must confirm the entire GitHub episode. Other workflows keep their existing
review rules. A screening result establishes eligibility under policy and
does not establish who authored the change.

## Personal practice goals

GAIA can ask which method merits a focused practice session. Load just the analyzer to
avoid registering the extension's governance listener. This read-only call never submits
a proposal, starts a build, calls an LLM or writes to a store.

```ruby
require 'legion/extensions/mind_growth/runners/analyzer'

outcomes = [
  { id: 'trial-1', task: 'review', focus: 'rollback', method: 'replay', success: false, at: 100 },
  { id: 'trial-2', task: 'review', focus: 'rollback', method: 'replay', success: false, at: 110 }
]
result = Legion::Extensions::MindGrowth::Runners::Analyzer.recommend_practice(
  task: 'review', outcomes: outcomes, now: 120
)
result[:candidate].slice(:target, :action, :focus, :evidence_ids)
# => { target: 'replay', action: 'practice_method', focus: 'rollback', evidence_ids: ['trial-1', 'trial-2'] }
```

Supply independent, verified task outcomes for **one agent, person and relationship generation**.
Use a stable trial ID, a boolean `success` and UTC epoch seconds or `Time` for `at` and `now`.
The caller owns authentication, evaluation and persistence. Omit retries, ungraded work,
infrastructure outages and human sentiment. If present, `source` must be `verified`. Mixed
`agent_id`, `identity` or `generation` tags return an error. Passing a shared journal without
scope tags cannot establish ownership.

By default the analyzer uses the last 256 rows of a chronological history and the latest 12 independent
trials per method and focus over 30 days. A missing focus defaults to the method. A verified
success or an ID in `consumed_ids` closes that episode. Two new failures are required to
reopen it. The highest ratio of unresolved failures to attempts plus one wins, with ties
broken by recency and stable labels. The result cites up to four recent failure IDs.
Pass IDs already used in a goal back as `consumed_ids` (up to 256), and retain the original
event IDs when handing evidence to the goal owner. With insufficient evidence, the result
has `candidate: nil`. The recommendation carries no execution permission.

## Revising an approach after human feedback

`Legion::Extensions::MindGrowth::Runners::Analyzer.recommend_revision(need:, decision:)`
compares the exact need selected by Self with the in-process decision that
scored it. A technically successful checklist can keep winning even when
the person rated every checklist on earlier topics unhelpful. If every
successful check has a distinct negative report, Mind Growth can suggest a
fresh approach such as a draft. The alternative must be eligible for that
need and have a strictly higher benefit estimate from Synapse.

The default minimum is two reports. A direct preference, feedback on the
current topic, a missing grade, any helpful report for the selected approach
or equal estimates leaves the selection intact. The caller must use Self’s
fresh decision and original need from the same private context. Scores omit
attempts that never reached a check. Before applying a candidate, GAIA replays
the scoped receipts to confirm that the proposed approach was never tried and
that each earlier attempt at the selected approach has both grades. The local
analyzer writes no profile, submits no proposal and runs no task. Technical
practice goals use separate evidence.

## Calibrating anticipated questions

`Legion::Extensions::MindGrowth::Runners::Analyzer.calibrate_forecast(focus:, grades:)` takes the chronological grades returned by
`Legion::Extensions::Agentic::Inference.evaluate_forecasts` for one task in one private
relationship. It never sees the conversation text. By default two consecutive incorrect predictions
for the same focus move it to `:shadow`. In that mode GAIA can predict privately but
withholds the associated suggestion. Two consecutive correct withheld predictions restore
eligibility. A miss during revalidation resets that streak.

The decision includes the focus, current mode, reason, and number of additional correct
predictions needed. Repeated IDs, unscored turns and predictions with no original anchor
do not change the decision. The caller owns the bounded episode history and is responsible
for excluding other tasks, people and projects. Retrying the same history is deterministic.

## Analysis and proposal settings

Each call reads the current rules under `extensions.mind_growth`. You can override
individual settings. The example shows the defaults.

```json
{
  "extensions": {
    "mind_growth": {
      "enabled": true,
      "autonomous_build": true,
      "base_path": null,
      "growth_cycle_seconds": 3600,
      "tick_budget_ms": 5000,
      "benchmark_iterations": 5,
      "build": {
        "max_fix_attempts": 3,
        "timeout_ms": 600000
      },
      "governance": {
        "quorum": 3,
        "min_dimension_score": 0.6,
        "auto_approve_threshold": 0.9
      },
      "consensus": {
        "threshold": 0.67,
        "escalation_threshold": 0.5
      },
      "competition": {
        "trial_iterations": 10,
        "history_limit": 20
      },
      "dream_ideation": {
        "max_proposals": 2,
        "novelty_bonus": 0.15,
        "min_agenda_weight": 0.1,
        "max_agenda_weight": 1.0
      },
      "practice": {
        "history_limit": 256,
        "window_seconds": 2592000,
        "attempt_limit": 12,
        "citation_limit": 4,
        "min_failures": 2
      },
      "technical_review": {
        "history_limit": 256,
        "window_seconds": 604800,
        "min_failures": 2,
        "max_checks": 5,
        "citation_limit": 4
      },
      "workflow_review": {
        "enabled": true,
        "tenant_id": null
      },
      "approach_revision": {
        "min_unhelpful": 2,
        "max_options": 16,
        "max_scores": 512,
        "max_receipts": 128
      },
      "forecast_calibration": {
        "miss_limit": 2,
        "recovery_hits": 2,
        "max_grades": 256
      },
      "proposal_persistence": {
        "ttl_seconds": 604800,
        "rehydrate_proposals": true
      },
      "proposals": {
        "recommendation_limit": 10,
        "max_proposals": 3,
        "list_limit": 20,
        "capacity": 500,
        "redundancy_candidate_limit": 20,
        "redundancy_threshold": 0.8,
        "enrich": true,
        "fallback_score": 0.7,
        "target_distribution": {
          "cognition": 0.3,
          "perception": 0.15,
          "introspection": 0.12,
          "safety": 0.12,
          "communication": 0.1,
          "memory": 0.1,
          "motivation": 0.06,
          "coordination": 0.05
        }
      },
      "evolution": {
        "candidate_count": 3,
        "summary_count": 5,
        "prune_threshold": 0.2,
        "improvement_threshold": 0.4,
        "speciation_drift_threshold": 0.5,
        "min_invocations": 5,
        "high_error_rate": 0.2,
        "high_latency_ms": 1000,
        "low_impact": 0.3,
        "invocation_scale": 1000,
        "latency_scale_ms": 5000,
        "default_impact_score": 0.5,
        "default_health_score": 1.0,
        "unranked_percentile": 50.0,
        "fitness_weights": {
          "invocation_rate": 0.25,
          "impact_score": 0.3,
          "health": 0.25,
          "error_penalty": -0.15,
          "latency_penalty": -0.05
        },
        "health_levels": {
          "excellent": 0.8,
          "good": 0.6,
          "fair": 0.4,
          "degraded": 0.2
        }
      },
      "retrospective": {
        "session_limit": 10,
        "analysis_limit": 100,
        "min_samples": 3,
        "low_success_rate": 0.3,
        "high_success_rate": 0.8,
        "recurring_failures": 3
      }
    }
  }
}
```

Use positive integers for counts and durations except where zero is explicitly supported. Practice requires `min_failures <= attempt_limit <= history_limit`.
Both forecast thresholds must fit within `max_grades`. An invalid policy raises
`ArgumentError` before the analyzer processes evidence. Practice keeps only the most
recent `history_limit` outcomes and rejects longer lists of consumed IDs. Forecast
calibration rejects oversized histories with `reason: :invalid_input` and `mode: :shadow`.
Each call reconstructs the decision from its supplied history. No counters carry over
to the next person, task, or call.

All `technical_review` limits are positive integers. The failure threshold
cannot exceed `history_limit`. Mind Growth excludes its own reviews and
Synapse workflow reviews before selecting the latest eligible receipts.
Learning 0.1.17 applies the same exclusions before its own `history_limit`
when asked by Mind Growth. Its `outcome_listener.history_scan_limit`
bounds that search to the latest 4,096 source records by default.
An ordinary Learning history request still includes the review jobs.
The review ranks checks by unresolved count and recency before applying
`max_checks`. `citation_limit` limits the evidence IDs returned for each check.

The workflow reader applies the same window, threshold and limits to Synapse's
own bounded evidence. It reads exactly the host's `data.tenant_id`. A host
without a tenant sees only rows with no tenant. The optional
`workflow_review.tenant_id` constraint must match the host when configured.
A mismatch stops the read and returns `tenant_mismatch`. Set
`workflow_review.enabled` to `false` to omit this read while keeping local
task history available.

`proposal_persistence.ttl_seconds` controls the lifetime of new proposal, index
and vote cache writes. Each proposal and its index use the same value, even
if settings change during a write. Existing keys keep their expiry until rewritten.
Set `proposal_persistence.rehydrate_proposals` to `false` to start new proposal
stores empty. Existing stores and saved governance votes stay intact.

Within each process, readers see the updated catalog before a cache write
finishes. Overlapping updates use the active caller to write the newest
records in order. The cache remains best effort. `ProposalStore#store`
returns true only after confirmation. A pending write can complete after
that call returns false. The store starts no worker threads.

`clear` affects only the current in-memory catalog. `clear_persisted!` also
removes the proposal IDs known locally or listed in the cache index. Votes
and unrelated namespaces are untouched. Missing or malformed indexes,
unconfirmed deletions and queued resets return false. If neither the local
catalog nor the index remembers an older ID, its value can survive until expiry.

Stores sharing the default namespace in one process order their cache writes
and resets together. A later write is immediately visible to its own store
and reaches the cache after the reset. Independent processes and other stores’
existing in-memory copies are outside this guarantee.

`proposals.recommendation_limit` applies to both gap analysis and priority
recommendations. `max_proposals` limits a growth cycle and `list_limit` controls
proposal listings. `capacity` bounds the in-memory proposal store, keeping the
newest proposals. The semantic check compares the latest
`redundancy_candidate_limit` entries. The prompt and decision use one
`redundancy_threshold` snapshot. Exact name matches always block a proposal.
`enrich` controls whether a proposal requests model-generated details by default.
An explicit `enrich:` takes precedence. Scoring and redundancy checks are independent.
If no scores are supplied and model scoring is unavailable, each dimension uses
`fallback_score`. Set it from zero up to, but excluding, 0.9. This keeps fallback
scores below the automatic approval floor.

`proposals.target_distribution` supplies relative weights for suggested categories
and capability inventory gaps. Use values from zero to one with at least one positive
weight. Each operation divides by the sum of the weights, so a partial change
keeps the remaining categories in proportion. Zero excludes a category from
automatic suggestions and inventory gap items. Categories without any measured
model requirements cannot produce a gap. Technical recovery checks use the
observed task success fraction instead of a category target.

`dream_ideation.max_proposals` limits dream proposals. Set it to zero to suppress
generation unless the caller supplies a count. `novelty_bonus` can range from zero
to one. Agenda weights scale with the uncovered share of the category target,
subject to `0 <= min_agenda_weight <= max_agenda_weight <= 1`. Items keep the
`:architectural_gap` type and their original coverage metadata.

`evolution.candidate_count` controls direct improvement selection and
`summary_count` controls the summary. Explicit `count:`, `limit:` and
`max_proposals:` arguments take precedence over the corresponding defaults.
The Analyzer, fitness evaluator and retrospective report use the same
`improvement_threshold`. Drift at or above `speciation_drift_threshold`
identifies a speciation candidate. Diagnostics flag too few invocations,
excessive errors or latency, and low impact.

### Fitness and health

Each report uses one snapshot of the current policy. Use
`0 <= prune_threshold < improvement_threshold <= 1`. Scores below the first
threshold mark pruning candidates. Scores from the first threshold up to the
second mark improvement candidates. Setting the pruning threshold to zero
disables pruning recommendations. These diagnostics leave proposal approval,
risk, governance and build permissions unchanged.

The invocation term uses a logarithmic scale. At `invocation_count + 1` equal
to `invocation_scale`, it reaches full weight. The scale must exceed one.
Latency reaches its full penalty at `latency_scale_ms`. Missing impact and
health use the configured default scores in the range zero to one.
`unranked_percentile` supplies a rank from zero to 100 only when there is no
comparison population.

Use `Legion::Extensions::MindGrowth::Helpers::FitnessEvaluator.fitness(extension: row)`
for one observation. The `rank`, `prune_candidates` and `improvement_candidates`
methods accept `extensions: rows`. All four continue to accept a positional input.

Fitness weights are signed. Set rewards between zero and one, with at least
one positive reward, and penalties between minus one and zero. The final
score stays between zero and one. Health levels have separate ordered
lower bounds, `1 >= excellent > good > fair > degraded > 0`. Scores below
`degraded` are critical. The monitor flags both degraded and critical health.

`retrospective.session_limit` and `analysis_limit` control the number of recent
proposals in each report. `client.learning_extraction[:learnings]` distinguishes
`total_analyzed` from `builds_attempted`. Only distinct proposals in `passing`,
`wired`, `active` or `build_failed` contribute to build rates. A missing
build component retains the public `build_failed` status and stores the
stage and reason under `unavailable_stage`. The dashboard and retrospective
count those outcomes separately in `unavailable_builds` and exclude them
from build rates and category guidance. Older failures without stage
metadata retain their prior classification. A zero rate with zero attempts
means no measured builds. `session_report` lists unavailable stages,
rejections and pruning separately from failed builds. Category recommendations
require `min_samples` completed attempts and a rate below `low_success_rate`
or above `high_success_rate`.
Use `0 <= low_success_rate < high_success_rate <= 1`. A category with at least
`recurring_failures` build failures also gets an investigation recommendation.
All other rate and score thresholds must be finite fractions above zero and
at most one.

## Usage

```ruby
require 'legion/extensions/mind_growth'

client = Legion::Extensions::MindGrowth::Client.new

# Analyze gaps against reference cognitive models
client.analyze_gaps(existing_extensions: [:emotion, :memory, :prediction, :identity])
# => { success: true,
#      models: [
#        { model: :global_workspace, coverage: 0.0, missing: [:attention, :global_workspace, :broadcasting, ...] },
#        { model: :free_energy, coverage: 0.17, missing: [:free_energy, :predictive_coding, ...] },
#        ...
#      ],
#      recommendations: [:attention, :working_memory, :executive_function, ...] }

# Full cognitive profile
client.cognitive_profile(existing_extensions: [:emotion, :memory])
# => { success: true, total_extensions: 2,
#      model_coverage: [...], overall_coverage: 0.04 }

# Propose a new extension concept
result = client.propose_concept(
  category:    :cognition,
  name:        'lex-attention',
  description: 'Selective attention filtering for sensory input prioritization'
)
# => { success: true, proposal: { id: "uuid...", name: "lex-attention",
#      category: :cognition, status: :proposed, ... } }

proposal_id = result[:proposal][:id]

# Validate the proposal structure
client.validate_proposal(proposal_id: proposal_id)
# => { success: true, valid: true, issues: [], proposal_id: "uuid..." }

# Evaluate with dimension scores (all must be >= 0.6 to approve)
client.evaluate_proposal(
  proposal_id: proposal_id,
  scores: {
    novelty:          0.8,
    fit:              0.9,
    cognitive_value:  0.85,
    implementability: 0.7,
    composability:    0.75
  }
)
# => { success: true, proposal: { status: :approved, ... }, approved: true }

# Build the approved extension
# Stages delegate to lex-codegen (scaffold/validate), legion-llm (implement), lex-exec (test),
# and lex-agentic-self's metacognition registry (register). The registry must be available.
client.build_extension(proposal_id: proposal_id)
# => { success: true, pipeline: { stage: :complete, errors: [] }, proposal: { status: :passing } }

# List proposals by status
client.list_proposals(status: :approved)
# => { success: true, proposals: [], count: 0 }

# Evaluate fitness of live extensions
client.validate_fitness(extensions: [
  { invocation_count: 500, impact_score: 0.8, health_score: 1.0, error_rate: 0.02, avg_latency_ms: 120 },
  { invocation_count: 5,   impact_score: 0.3, health_score: 0.6, error_rate: 0.3,  avg_latency_ms: 4000 }
])
# => { success: true, ranked: [...], prune_candidates: 0, improvement_candidates: 1 }
```

With `enrich: false`, `propose_concept` accepts explicit `helpers` and
`runner_methods` declarations for ordinary Codegen scaffolding. A helper has
`name` and optional `methods`; each method has `name` and optional `params` containing
bare parameter names. For example, `runner_methods: [{ name: 'observe', params:
['value'] }]` declares a target without supplying source or granting approval.
Omitting both fields keeps the existing proposal behavior.

## Autonomous Build Policy

Since 0.3.42, autonomous builds, approved builds, local verification, repair and
local adoption default to enabled. Explicit `false` overrides remain respected.
The timer can enter the analysis/proposal cycle when its providers are available;
an unattended build still requires a valid workspace
and the existing risk, governance and review checks. The orchestrator checks
`enabled` and `autonomous_build` before creating proposals and again before building.

### Operating defaults and migration

All paths in this table are below `extensions.mind_growth`.

| Setting | Current default | Effect of an explicit override |
| --- | --- | --- |
| `enabled` | `true` | Set `false` before startup to omit Growth from normal host discovery. |
| `autonomous_build` | `true` | Set `false` to stop unattended construction while keeping standalone analysis and retained native request observation available. |
| `approved_build.enabled` | `true` | Set `false` to refuse the reviewed operator command. Its default `request` is `nil`. |
| `local_verification.enabled` | `true` | Set `false` to refuse local verification. Its default `request` is `nil`. |
| `local_verification.repair.enabled` | `true` | Set `false` to withhold native repair generation. Its default `scope` is `nil`. |
| `local_adoption.enabled` | `true` | Set `false` to withhold local selection; worker, source and verification checks still apply when enabled. |
| `local_adoption.rollback.enabled` | `false` | Keep `false` unless requesting the existing scoped rollback operation. |
| `canary_limits.max_revisions` | `1` | An explicit `0` disables the optional canary correction. |
| `canary_limits.max_recovery_attempts` | `1` | An explicit `0` disables recovery of a canary revision with no saved candidate. |

`base_path`, `canary` and `contract_preparation.route` default to `nil`, as do the
operator/verification requests and local adoption's worker and verification pins.
Enabled switches and one-use budgets do not supply those inputs, independent
approval or a selected implementation.

Before upgrading a configuration that relied on the former disabled defaults,
set explicit overrides under `extensions.mind_growth`. For example, keep analysis
available while withholding unattended and native workflow actions:

```json
{
  "extensions": {
    "mind_growth": {
      "enabled": true,
      "autonomous_build": false,
      "approved_build": { "enabled": false },
      "local_verification": { "enabled": false, "repair": { "enabled": false } },
      "local_adoption": { "enabled": false, "rollback": { "enabled": false } }
    }
  }
}
```

Use `enabled: false` instead when Growth should not load through normal discovery.
Omitting any of the five build/verification/adoption switch overrides inherits
its `true` default. Set these choices before new work is admitted; preserve
existing requests, frozen policies, spent attempts and
history. Changing a flag does not cancel an in-flight effect or erase its receipt.
Explicit manual `client.build_extension` calls retain their separate supported
contract and do not require `autonomous_build`.

### Configure an unattended workspace

Keep both settings below under `extensions.mind_growth`; the former top-level
`mind_growth` location does not control this gate. Set `autonomous_build` to `true`
to resume it after an explicit opt-out, and configure the existing workspace:

```json
{
  "extensions": {
    "mind_growth": {
      "autonomous_build": true,
      "base_path": "/srv/legion-generated"
    }
  }
}
```

Create the build directory before allowing unattended builds. It must be outside the daemon's
Git working tree (or its working directory when not in Git). Symlinks are resolved;
per-request `base_path` overrides must stay within the configured directory.

The timer defaults to one hour. When retained native references exist it observes
them without creating a request. Governance quorum and swarm roles remain diagnostic;
they do not authorize construction. `growth_cycle_seconds` sets the interval at startup.
`tick_budget_ms` is the reporting threshold for an isolated probe or benchmark.
Both require positive integers. `benchmark_iterations` sets the default number
of samples. An explicit positive integer `iterations:` takes precedence.

Each build reads `build.max_fix_attempts` and `build.timeout_ms` once at the start.
The failure budget covers all stages together. Set it to one to stop on the first
failure. It cannot exceed three. The elapsed time budget cannot exceed 600,000 ms.
The pipeline checks the time before and after each stage attempt. A running stage
can finish after the deadline, but the pipeline will fail and start no further work.

To tighten governance, raise `governance.quorum` above three votes or increase the
score thresholds. `min_dimension_score` must be at least 0.6. The automatic threshold
`auto_approve_threshold` must be at least 0.9 and at least the minimum dimension score.
Neither can exceed one. All five dimensions must meet the applicable threshold.
`RiskAssessor` evaluates every unattended candidate before a build.

Each evaluation records `score_source` as `supplied`, `model` or `fallback`.
The proposal keeps its own origin, such as `dream`, separately. A fallback
can leave a proposal approved for review. It never counts as a passing evaluation
or qualifies for automatic approval, including after cache restore.
Only a new evaluation can replace that source. Older scores without a source
remain `legacy_unknown`. They retain their approval status and the original
automatic threshold, which every historical fallback fell below.

`client.approve_proposal` and `client.reject_proposal` record a separate
`manual_decision`. Their replies include `score_source`, `passing_evaluation`
and `cache_saved`. A true cache result confirms the write to the expiring
cache. A false result means only the in-process decision is confirmed.
The rejection reason is returned to the caller and stays out of the cache.
Rescoring and a delayed vote cannot release a manual rejection. Explicit
approval can reverse it. The build queue keeps approved proposals without a
passing evaluation after those with measured scores.

| Risk | Unattended behavior |
|------|---------------------|
| Low | Eligible at the auto-approval score threshold |
| Medium | Held until governance quorum approves |
| High | Held for explicit human action; quorum cannot substitute |
| Critical | Blocked |

`force: true` bypasses only the score threshold, never enablement, path, risk, or governance
checks. A quorum callback can release a lower-scoring approved proposal but still
applies the same safety checks. Build traces include each held proposal's reason.

Successful unattended builds stop at `:passing`. After reviewing the code for a
registered phase, run the explicit verification step.

```ruby
Legion::Extensions::MindGrowth::Runners::Orchestrator.post_build_pipeline(proposal_id: proposal_id)
```

Pass `expected_phase: 'sensory_processing'` to require that exact registered
phase. A different phase returns `:phase_not_registered` before wiring.
This check runs in the calling process. A separate CLI process cannot
change the active host's phase mappings or schedule.

The proposal must name the registered package and module and declare just the
verified function. An unsupported or unavailable target stays at `:passing`.
A failed or malformed runner reply moves the proposal to `:degraded`. A successful
measurement marks the proposal `:active` with `activated: true` and `scope: :process`.
Only one activation per proposal can run at a time in this process. A second
concurrent attempt reports `:activation_in_progress`.

The proposal cache is best effort. Without it, a new process starts with an
empty proposal store. A restored proposal records a previous verification.
Each host still has to demonstrate the phase again after restart.

Explicit `client.build_extension` calls remain manual operations. The autonomous
setting is not required for those calls.

For an owner-initiated build that requires local verification, use
`client.build_approved_extension(proposal_id: proposal_id)`. It requires
`:approved` status and either an explicit manual approval or a passing
supplied or model evaluation. A fallback score alone returns
`:owner_approval_required`. This operation uses only the configured workspace
and a loaded local-only Exec verifier. It never falls back to the current
directory, the legacy installation path or a caller-supplied base path.
Codegen supplies scaffolding and structural validation.

The strict build path requires optional Eval 0.3.35 project review and Exec 0.1.15
project preparation. It collects the complete candidate batch, reviews it in a
private project snapshot with the approved project checks, and verifies exact
source, test, and project digests before publishing implementation bytes. Native
Exec checks then precede structural validation and registration.

An operator-supplied implementation needs an explicit `implementation` grant
containing `mode: 'operator_supplied'`, the actual `proposal_id`, the complete
`files_sha256` inventory, and its `project_sha256`. The grant refers to the
configured project and requires owner approval. Existing source stays intact
through independent review; the builder rechecks the grant and project inputs.

An approved build cannot target the running checkout, even when its parent
is the configured root. The builder rechecks the workspace between stages
and before writing an implementation. A preflight refusal leaves the proposal
unchanged. A later change to permission or location can stop a stage with
`:stale_workspace`. Validation-only checks of a separately approved existing
project continue to use `validate_proposal`.

An existing scaffold with eligible runner or helper files can supply the
implementation targets. A fresh build needs Codegen to create them.
Testing requires `lex-exec`, at least one executed RSpec example, zero
failures and a clean RuboCop result. Codegen validates the structure and
gemspec before Self can register the proposal.

When a required component is missing, `success` is false. Inspect
`pipeline[:errors]` for the failed stage and reason, such as
`:exec_unavailable`. A missing dependency consumes one attempt. Transient
failures still use the configured retry budget. A failed preflight leaves the
proposal untouched. A failure after the build starts sets `:build_failed`.

### Run a reviewed operator scaffold and build

`extensions.mind_growth.approved_build` defaults to `{ enabled: true, request:
nil }`; the cycle selects this command only when a request is configured. Its two
intents use the existing Growth cycle and native Runner. They accept declarations
and pinned input identities, not source text, caller-selected
project paths, supplied test results or an approval receipt. The implementation
for this workflow is supplied by the operator; Codegen creates its scaffold.

Use an initialized local LegionIO host with Codegen, Eval project review, local
Exec verification and the Self registry available as described above. Create an
owner-controlled workspace outside the host checkout and working directory.
Run the host from its normal directory, not from the generated project. Keep
`canary: nil` and `local_verification.enabled: false` for this workflow.
Configure the normal independent Eval review route as well. Owner approval does
not replace that review or its configured model calls.

First review the complete declaration. Set the local Ruby variable
`owner_decision` to the actual decision, the string `"approved"` or `"rejected"`;
the example deliberately supplies no decision. These snippets prepare input
identities and do not perform a review or prove that a build ran. Hash keys are
sorted recursively by their string form; array order and explicit `nil` values
are retained. The review scope covers exactly `intent`, `declaration`,
`implementation` and `scaffold_ref`.

```ruby
require 'digest/sha2'
require 'legion/json'
require 'legion/extensions/mind_growth/helpers/verified_build'

canonical = lambda do |value|
  case value
  when Hash
    value.sort_by { |key, _| key.to_s }.to_h.transform_values { |item| canonical.call(item) }
  when Array then value.map { |item| canonical.call(item) }
  else value
  end
end
digest = ->(value) { Digest::SHA256.hexdigest(Legion::JSON.dump(canonical.call(value))) }
review_scope = ->(request) { request.slice(:intent, :declaration, :implementation, :scaffold_ref) }

declaration = {
  name: 'lex-label-tools', category: 'communication',
  description: 'Utilities for user-supplied labels.', helpers: [],
  runner_methods: [{ name: 'normalize', params: ['value'] }]
}
scaffold_request = {
  request_id: 'labels-scaffold-1', intent: 'scaffold_operator_project',
  declaration: declaration, implementation: nil, scaffold_ref: nil
}
scaffold_request[:review] = {
  decision: owner_decision, scope_sha256: digest.call(review_scope.call(scaffold_request))
}
```

Merge the following subtree into the host's normal startup settings, retaining
its other configuration. Both build-enable flags must be true. Exec's remote and MCP
execution controls must be false. The request has exactly six keys, including
the two explicit `nil` inputs above.

```ruby
workspace_root = File.realpath('/srv/legion-generated')
configuration = {
  extensions: {
    mind_growth: {
      enabled: true, autonomous_build: true, base_path: workspace_root,
      canary: nil, local_verification: { enabled: false },
      approved_build: { enabled: true, request: scaffold_request }
    }
  }
}
puts Legion::JSON.dump(configuration)
```

Start or restart the host through its existing startup interface. Confirm its
effective `Legion::Settings[:extensions][:mind_growth]` contains the intended
workspace, enablement flags and request ID. The normal Growth timer consumes that request;
an authorized local operator can also dispatch its existing runner in the
initialized host:

```ruby
reply = Legion::Runner.run(
  runner_class: Legion::Extensions::MindGrowth::Runners::Orchestrator,
  function: :run_approved_build, args: {}
)
scaffold_result = reply.fetch(:result)
```

Retain the real successful scaffold result: `request_id`, `record_sha256`,
`proposal_id`, `project_path`, and inventories. Its project directory must have
been empty. A scaffold completion is not a tested build. Choose the accurate
category and all required helper/runner declarations before scaffolding; the
second intent must retain that exact declaration and actual proposal UUID.

Implement only the scaffold's eligible `lib/.../runners/*.rb` and
`lib/.../helpers/*.rb` files, excluding `client.rb` and `version.rb`. Additional
Ruby specs under `spec/` are allowed. Preserve every other scaffold file and
existing spec; keep the declared signatures and runner return contract. Add
behavioral tests rather than replacing the generated interface checks. Do not
remove files, change dependencies or add other files.
Review that complete implementation and its tests, then set `owner_decision`
from this separate review and prepare a new request ID:

```ruby
project = File.realpath(scaffold_result.fetch(:project_path))
files = Legion::Extensions::MindGrowth::Helpers::VerifiedBuild.inventory(path: project)
build_request = {
  request_id: 'labels-build-1', intent: 'build_operator_supplied',
  declaration: declaration,
  scaffold_ref: scaffold_result.slice(:request_id, :record_sha256),
  implementation: {
    mode: 'operator_supplied', files_sha256: files, project_sha256: digest.call(files)
  }
}
build_request[:review] = {
  decision: owner_decision, scope_sha256: digest.call(review_scope.call(build_request))
}
configuration[:extensions][:mind_growth][:approved_build][:request] = build_request
puts Legion::JSON.dump(configuration)
```

Load this second request through the same startup settings and consume it through
the same timer or Runner. `implementation` here has exactly three keys: the host
restores the scaffold's UUID and adds it for the strict Builder. Use the returned
scaffold record digest unchanged; hashing the displayed reply is not equivalent.

Dependencies must already be installed in the Ruby/Gem environment used by the
host. Development path entries in another bundle do not install those gems.
When the scaffold has no `Gemfile.lock`, leave it absent during input enrollment:
BUILD invokes Exec's offline `bundle lock --local`, then frozen `bundle check`.
Do not create a new project lock in an earlier manual test or preparation step.
Preparation fetches no packages. Only that inventoried lockfile addition is
permitted during preparation; an existing recorded lock must remain unchanged.
Missing gems, source/configuration drift or unexpected inventoried files stop
the operation. Build completion requires independent Eval review, nonempty
RSpec, clean lint, structural validation, then registry registration.

Owner review does not bypass risk or governance. Blocked or human-required risk
fails this command; governance-required risk returns `task.delayed` until real
ballots satisfy quorum. Replaying the unchanged request retains its actual UUID.
No votes or independent approval are inferred from `review.decision`.

| Runtime status | Meaning |
| --- | --- |
| `task.completed` | The requested intent completed. For a build, inspect the pipeline and `:passing` proposal; scaffold-only completion does not establish this. |
| `task.delayed` | The current intent awaits real governance; no new scaffold/build stage starts. |
| `task.failed` | Inspect `error` and any pipeline stage/error data. A failed build does not qualify for registration or activation. |
| `task.skipped` | A consumed request replayed its saved result; `original_status` retains the original outcome. |

A consumed request ID cannot be reused with changed inputs
(`operator_request_drift`). Replays do not start another build or model call;
an incomplete claimed operation remains held rather than silently restarting.
While `approved_build.enabled` is true, this command owns the Growth cycle and
does not fall through to ordinary autonomous work. Completion does not authorize
deployment or phase activation.

### Verify an existing approved project

Set `extensions.mind_growth.base_path` to the workspace containing the approved
project outside the daemon working tree. Local verification uses the current
operation's approved proposal, project scope, and execution policy. Ordinary
remote/MCP availability settings remain unchanged; restricted verification
methods retain their method-specific exposure rules. Review the project's
contents, configuration, and installed dependencies before authorizing the check.

```ruby
result = client.validate_proposal(proposal_id: proposal_id, verify_project: true)
p result[:project]
```

The local client derives the project directory from the approved name. It
accepts no caller-selected project path or supplied test evidence. It checks
the existing frozen bundle without installing dependencies or generating
source. Only a measured suite with passing examples, zero failures, zero
errors outside examples and a clean lint report qualifies. Missing or partial
reports do not count. The check never advances the proposal to `:passing`
or registers it. The public validation runner still checks metadata only.

An owner-approved build uses the same scoped verifier after implementation.
Strict builds also require the project-review and preparation APIs above.
Manual `build_extension` calls retain their existing workflow.

### Scope an unattended correction

The optional `extensions.mind_growth.canary` restricts unattended work to
one approved case. The default is `nil`, which preserves the ordinary growth
cycle. A configured but invalid scope holds work. Governance and swarm
callbacks cannot start unrelated automatic builds while a scope is present.

Use a directory outside the daemon's Git working tree. Place the reviewed
Ruby files under its `source/` subtree, at their original relative paths.
Confirm the exact bytes against the approved base revision before authorizing
their digests. Keep any reference solution entirely outside the snapshot.

The following example prepares a settings object for a reviewed fixture.

```ruby
require 'digest/sha2'

base = '/srv/legion-review'
paths = ['spec/report_spec.rb']
files = paths.map do |path|
  { path: path, sha256: Digest::SHA256.file(File.join(base, 'source', path)).hexdigest }
end
scope = {
  source: 'operator',
  repository: 'example/reports',
  base_revision: reviewed_revision,
  objective: 'Correct the fixture that starts a real timer. Keep all assertions.',
  files: files
}
growth = { autonomous_build: true, base_path: base, canary: scope }
```

Use a full 40-character commit ID for `reviewed_revision`. Set
`extensions.mind_growth` to the resulting `growth` object at startup.
The existing `mind_growth` service needs permission to call the model.
Codegen 0.2.15 supplies the local edit validator.

| Source | Additional scope fields | Evidence checked before saving |
| --- | --- | --- |
| `operator` | None | Reviewed objective, paths and file digests |
| `github` | `evidence_id` from `client.review_changes[:checks]` | Matching repository and Eval finding. For a measured failure, the approved revision must match the pull request head. |
| `synapse` | `relationship_id` and ordered `task_ids` from `client.review_workflow[:checks]` | The selected episode must still be open. A repository-specific report must match the approved repository. |

For historical practice, a GitHub scope may select a `historical_checks`
receipt with a matching independent entry in `references`. Choose the exact
failed commit in `episodes[].failed_revisions` as the approved base. The
model receives the failing revision and check names. The successful commit,
later measurements and closing change are withheld.

The timer enters Legion’s normal runner without starting another task chain.
For immediate local use, `client.run_growth_cycle` returns the same
`result[:canary]`. Passing a different path, objective or claimed measurement
to the runner cannot expand the approval. The generation request contains the
objective, matching technical context and approved source. Canary generation
requires Legion LLM 0.16.90 or later for terminal metadata. It sends a
structured edit schema through normal routing with thinking and tools disabled.
Each attempt logs `gaia_llm_call` and `gaia_llm_result` with one call ID, the
route, elapsed time, stop reason and token counts. Truncated replies cannot
save edits, even if a partial reply parses as JSON.

`canary_limits` defaults to six files, sixteen edits, 131,072 input bytes,
65,536 output bytes and 65,536 output tokens. Before inference a local
`attempt-<case>.json` records admission. The same case gets one initial attempt
across restarts. If the attempt fails, inspect the error before authorizing
another case. A valid proposal is stored in `candidate-<case>.json` as
literal replacement edits. The source files stay unchanged.

```ruby
client = Legion::Extensions::MindGrowth::Client.new
proposal = client.growth_status[:canary]
p proposal.slice(:status, :reason, :candidate_id, :artifact, :files)
```

`status: :proposed` means the scoped edits applied in memory and passed syntax
validation. The host never installs, loads, tests, registers or activates this
generated text. After generation, a separate local caller can use
`client.compare_candidate(reference: reviewed_files)`. Eval 0.3.17 or later accepts
a map of relative paths to reviewed source text for its timer and YAML
fixture comparison. Its `assessment[:verified]` checks whether the original
and known fix separate. Inspect `assessment[:candidate][:checks]` and
`assessment[:candidate][:passed]` for the candidate’s static result.
No static result grants a behavioral pass or closes a workflow failure.

### Compare an approved call and learn from earlier edits

Use `canary.comparison` to select a contract provided by Eval 0.3.19 or later.
`static_public_interface` checks a public method call. Without an
explicit comparison the original fixture contract still applies.
A location narrows the approved scope to one complete Ruby statement. Use a
Codegen client with `statement_at` support, available in 0.2.16.

```ruby
paths = ['lib/report.rb', 'context/printer.rb']
scope[:files] = paths.map do |path|
  { path: path, sha256: Digest::SHA256.file(File.join(base, 'source', path)).hexdigest }
end
scope[:objective] = 'Correct the unsupported call without changing its arguments.'
scope[:comparison] = 'static_public_interface'
scope[:location] = { path: 'lib/report.rb', line: 24 }
```

Include only approved material. Every additional file in the manifest goes
to the model as read-only `caller_context`. Here `context/printer.rb` contains
the public declarations from the approved revision. Keep those bytes identical
in the independent reference map and leave the trusted solution out of the
manifest. Omit the extra file if no such context is available.

A scoped static call request can include `caller_parameters` with the names
declared by the enclosing method and visible blocks. The list comes from
the approved caller and omits default values and neighboring statements.
The original request and any comparison feedback take priority when the
input budget is tight. This context grants no additional edit permissions.

For a direct call missing one required keyword, Eval 0.3.28 can compare
the proposed value to the caller parameter used by a separately supplied
reference. For example, a shift report might need the time a reading was
collected even when it also has scheduled and printed times. Eval checks
that the previous inputs are preserved and the right parameter was used.
A passing static check does not execute the change or authorize activation.

Codegen locates the statement in the approved source. A literal edit or a
statement replacement must leave exactly one Ruby statement on that line
and preserve the surrounding control flow. The selected Eval contract
supplies the additional requirements. A public call must keep its receiver
and arguments. Fixture work must preserve examples, assertions, inputs and
unrelated settings reads. The prompt contains the current statement,
location, public criteria and objective. The reviewed solution, trusted
method and previous source text are excluded.

Each new problem starts with a literal edit. An operator can allow one
revision by setting `canary_limits.max_revisions` to `1`. With an explicit
comparison, the revision can try one complete statement replacement if
the original source and direct edit both failed the same single criterion.
For example, correcting an API call but changing its arguments cannot
justify the experiment. Scope and syntax errors also stay ineligible.

The experiment needs at least two independently assessed prior cases from
the same repository and workspace. Increasing `practice.min_failures` raises
that minimum. Mind Growth checks the comparison method, original failing
criterion, admissions, source bytes and candidate digests. Repeated edits on
one case, identical source files and repeated revisions add no support.
A recovery, changed failure or earlier experiment ends that episode.
Held replies can provide context but never count as grades.

`decision[:practice][:experimental]` identifies a trial. Only a subsequent
independent comparison can establish its static result. The trial grants no
additional calls or authority. Earlier admissions and their original grades
remain readable. Receipts without the original failing criteria are
insufficient to start a new experiment.

```ruby
review = client.growth_status[:canary]
p review[:decision]&.slice(:strategy, :location, :practice)
```

After generation, supply the trusted Ruby method through a separate
operator-owned client. Use an already loaded class and the reviewed
reference map that belongs to the same source snapshot.

```ruby
api = scope[:location].merge(receiver: :printer, method: Printer.public_instance_method(:publish))
operator = Legion::Extensions::MindGrowth::Client.new(public_interface: api)
result = operator.compare_candidate(reference: reviewed_files)
p result.slice(:assessment_status, :failed_checks, :reason)
```

Eval verifies that the original call is unsupported, the known control
passes, and the proposed call preserves the receiver, arguments and
surrounding code. Neither the method nor any proposed code runs. The first
valid comparison for an explicit contract binds its reference and method
through any revision. A changed reference or method yields
`conflicting_comparison`. Missing or inconsistent controls cannot establish
recovery on restart or contribute to future practice. Recording the result
does not raise the revision budget. A legacy proposal exported with just
its assessment remains readable without creating a new admission.

For GitHub input, matching outstanding failures on distinct change heads
can supply `recurring_checks` from the same repository and relationship.
The advisory keeps check names in data and never grants permission to edit.
Its original citations survive later polls without renewing an admission.

### Give a failed public call one measured observation

For a new operator case using Eval 0.3.22, a reviewer may pin an
`InterfaceEvidence` object before the first scheduled attempt. Its digest
must come from the independent local probe. Never include the reviewed
answer or the probe implementation in the generation manifest.

```ruby
scope[:feedback_id] = evidence.id
# Only after the direct proposal is pending, use the local reviewer.
reviewer = Legion::Extensions::MindGrowth::Client.new(public_interface: api, fixture_measurements: evidence)
result = reviewer.compare_candidate(reference: reviewed_files)
```

The original case ID, method and reference stay fixed. A verified direct
failure can retain one discrepancy in its local assessment. A permitted
revision may use it if the complete request fits. Otherwise it keeps the
ordinary failed labels. Changing the approved evidence invalidates the
earlier decision. The evidence grants no attempt, execution or activation.
Earlier cases without this opt-in continue to use the original format.

### Compare the behavior of a supported call

With optional Eval 0.3.23 or later, a local operator can select a separate
comparison for an existing, supported method that produces the wrong
result. Before the first attempt, approve the exact caller and declaration
file, a single statement location, the behavior to preserve and the ID of
the independent measurements.

```ruby
scope[:comparison] = 'measured_public_interface'
scope[:feedback_id] = evidence.id
scope[:source] = 'operator'
limits[:max_revisions] = 1
limits[:max_recovery_attempts] = 0
```

Use the same local reviewer, approved observations and independent
reference for both grades. Eval requires a distinguishable target and
current public declarations. Operator review establishes whether the
observations cover the intended behavior. An unmeasured call or an
ambiguous target earns no pass. Only a bound numerical discrepancy
on the original proposal can support the one literal revision.
An oversized observation stops that revision before admission.
This comparison never opens a recovery attempt, runs a candidate
or grants activation. A separate member-choice case can use eligible
prior practice as described below.

### Fix the location and arguments before choosing a method

An operator can restrict the measured comparison above to a single
declared public method name with Eval 0.3.24 and Codegen 0.2.17
or later. Before scheduling the case,
verify the complete list against the independently measured API and pin
its digest alongside the approved caller and read-only declarations.

```ruby
choices = evidence.member_choices
scope[:member_choices] = choices
scope[:member_projection] = Digest::SHA256.hexdigest(Legion::JSON.dump(choices))
```

Retain the original digest when reloading the approval. The measured
table must include the starting operation. Codegen offers the other
approved names in a closed response schema. It supplies the full
statement locally and preserves the receiver, arguments and surrounding
program. A repeated statement, undeclared member, changed list or extra
field stops the edit. The independent reviewer checks the entire approved
list against the measurements before grading either proposal.

The operator still owns the approval and the provenance of the observations.
The digest detects drift within that approval. This option never changes
the provider, attempt count or permissions. Existing cases without the
option retain their original edit format.

### Let the timer assess an approved method change

With Eval 0.3.26 and Codegen 0.2.17 or later, a new operator case can
authorize local assessment before the first attempt. Leave
`assessment_sha256` absent for the existing manual comparison. No default
permission, retry limit or model selection changes.

Use the measured member scope above and prepare the
[Eval control document](https://github.com/LegionIO/lex-eval/blob/7366493b71f1b6524ae48c3198a1bfc168afde6e/README.md#restore-independent-measurements-for-a-local-review)
from independent measurements. The original call must fail. Both the
primary and held-out tables must include the whole public list and identify
the same unique replacement. The operator is responsible for the provenance
of each measurement. A checksum only detects changes to an approval.

Before enabling the timer, write the canonical document once into the
private workspace, outside `source/`. It must fit within `input_bytes`.
Here `primary` and `held_out` are independently prepared observation
profiles and `reviewed_caller` is the complete independently reviewed file.

```ruby
identity = scope.values_at(:repository, :base_revision, :objective, :files) + [{ source: 'operator' }]
document = {
  case_id: Digest::SHA256.hexdigest(Legion::JSON.dump(identity)),
  receiver: receiver_name,
  implementation_sha256: Digest::SHA256.file(implementation_path).hexdigest,
  reference_sha256: Digest::SHA256.hexdigest(reviewed_caller),
  primary: primary,
  held_out: held_out
}
bytes = Legion::JSON.dump(document)
stamp = Digest::SHA256.hexdigest(bytes)
File.open(File.join(base, "control-#{stamp}.json"), 'wx', 0o400) { |file| file.write(bytes) }
scope[:assessment_sha256] = stamp
growth = {
  min_version: '0.3.22', enabled: true, autonomous_build: true, base_path: base, canary: scope,
  canary_limits: { max_revisions: 1, max_recovery_attempts: 0 }
}
```

The existing timer enters the normal job runner. Each admitted cycle
performs at most one action. Status reads never start work.

| Stage | What changes |
| --- | --- |
| First attempt | Codegen validates one public member edit and stores an inert proposal. |
| Independent assessment | Eval checks the saved proposal against the pinned controls. A pass closes the case. A verified failure can make the permitted correction ready. |
| Correction | A later cycle restores the original failure and uses only the authorized discrepancy and optional retained requirements. |
| Final assessment | Eval records the second verdict under the same control. Later jobs skip the completed case. |

The default `canary_limits.max_revisions` is `1`; an explicit `0` disables this
optional correction. A held response, missing evidence or
unassessed edit grants no retry. A busy control returns `assessment_busy`.
Missing, changed, linked or noncanonical controls stop work. Keep the
original approval, caller, admissions, receipts and limits intact across
restarts. The local `compare_candidate` entry point cannot replace a
scheduled assessment. Removing the control also withdraws its eligibility
for a future practice decision.

Scheduled assessments keep the normal job visibility. The default timer
runs without a task ID. Tracked calls can produce a technical execution
receipt. Growth excludes its own cycle from improvement evidence.
A completed assessment job can record a failed proposal. Inspect
`canary.assessment_status` for the verdict and `canary.revision_status`
for the permitted next action. Only the job that wrote a grade reports
`assessment_recorded: true`. No assessment executes generated text, opens
a build or authorizes deployment.

A method correction can choose only a remaining approved operation. When
the sole replacement already failed, status reports `revision_status: held`
and `reason: no_alternative`. No model call or revision admission follows.
The original assessment and approved list remain available for review.

### Verify and adopt an exact local candidate

`local_verification.enabled` and `local_adoption.enabled` both default to `true`.
Their required requests, worker and verification pins are not supplied by those
flags. They are for an isolated local trial after a canary has been independently
assessed; they are not a general deployment switch. Verification accepts only one exact
operator-approved request and rechecks pinned source, proposal, fixture and
review bytes. It records baseline and candidate qualification separately from
independent approval, and does not execute or load the candidate.

Adoption remains a separately checked step despite its enabled default. It requires
a specific worker and the exact verification record in the private workspace. On cold startup,
the worker reauthenticates the selected generation before using it. Selection
is idempotent and rollback restores the baseline. An unchanged, failed or
unapproved verification cannot be selected. Existing canary receipts remain
inert; neither option enables remote invocation, merges code, deploys code or
changes a running controller.

An operator may also supply `prior_evaluation_ids` to an exact local
verification request. Each referenced record is independently authenticated
against its own source, prelude, suite and runner bindings before opaque
per-example measurements and the changed span can reach the local reviewer.
Missing, changed or mismatched IDs hold the review; they never fall back to a
filesystem or history search and do not grant approval, generation or adoption.

### Keep passing measurements during a correction

For a new `measured_public_interface` case with Eval 0.3.25 or later,
an operator can set `scope[:retain_checks] = true` before the first
admission. The first request and eligible method names stay unchanged.
On the one authorized correction, the original discrepancy is accompanied
by `retain`, the counts that already met the requirement, and `repair`,
the remaining expected and observed counts. All passing requirements
still apply. No alternative operation's readings enter the request.

The independent reviewer binds the full measured row into each local
receipt. On a comparable revision, `measurement_changes` lists retained,
resolved, regressed and unresolved metrics separately from the original
check-level `effect`. An operation that fixes one metric while breaking
another still fails. Related metrics do not vote on the result.
Missing or stale evidence and oversized requests cannot authorize a
partial correction. Existing scopes keep their previous feedback format
and cannot be upgraded in place after admission.

For a verified revision with comparable measurements, status and the
grade log also report `measurement_effect`. If the same rubric check
fails twice, `effect` stays `unchanged` even when a previously passing
count now fails. In that case `measurement_effect` is `regressed` if
nothing improved, or `mixed` if another discrepancy was fixed. With no
regressions, fixing some discrepancies gives `improved` and fixing all
gives `resolved`. No change in which counts pass gives `unchanged`.
Direct, pending and unassessed proposals omit this field. The summary
is derived on read and leaves receipts, permissions and budgets intact.

### Carry an approach to a different measured repair

Growth can suggest preserving working requirements when an operator
approves a new measured member choice. The eligible evidence is a linked
failure and passing correction in the same private operator workspace
and repository. The correction must preserve at least one passing count.
If the first attempt matched none, a passing correction leaves the
evidence for this approach unchanged.

The measured public declarations must match. The new caller, location,
source fingerprint, revision and evidence must differ. Keep unrelated
owners and tenants in separate workspaces.

The existing practice limits apply. The default `min_failures` is two,
so one prior recovery does not select the tactic under defaults. Each
eligible case contributes one prior failed attempt. Duplicates, expired
evidence and held edits provide no credit. A subsequent eligible failure
stops reuse of an older tactic. Same-revision results are excluded for
both outcomes. A choice that received the suggestion cannot
teach it back to itself. Explicit `retain_checks: false` disables this
practice. No case gains an additional attempt or permission to execute.

When selected, the first request gains one generic `approach` instruction.
The prior code, results and evidence identifiers stay private. A name
on the current public list carries no label about earlier use.
The source scope, routing, public member list, schema
and grade are unchanged. Inspect `canary.decision.practice` in local
status JSON for the experimental reason, case count and history digest.
This records why a tactic was selected. Independent scoring is still
needed to tell whether it helped.

### Request one measured revision

The current default `extensions.mind_growth.canary_limits.max_revisions: 1`
permits one correction within the admitted scope. An explicit `0` leaves
the proposal untouched. Keep the original case, objective and files fixed.
The comparison binds all three exact source maps to independent controls.
An invalid control, unsupported comparison or incomplete report remains
unassessed. The host stores a separate result for each candidate.

After a measured failure the next cycle can use the earlier edits and the
names of failed checks to request one revised proposal against the same
snapshot. It receives no reference text or reference digest. Original
and revised candidate IDs remain distinct and both files remain inert.
Repeat the independent comparison to see `resolved_checks`,
`unresolved_checks`, `regressed_checks` and `effect`. A failed attempt or
an unchanged proposal cannot trigger a third generation.

An unresolved revised proposal produces one stable local question at
`client.review_changes[:canary_question]`. A passing assessment removes the
question. It stays out of the personal journal, ordinary goals and delivery
grades. No result automatically enables or installs code.

For a measured operator revision with `retain_checks: true`, the local
question shows how each failed count changed and which passing counts
to preserve. A count can move even when the same check still fails.
The question uses only the linked primary measurements. If the complete
question exceeds `canary_limits.output_bytes`, the original rubric question
remains. Shared dream inputs, model requests and receipts stay unchanged.

### Recover a revision with no candidate

If a revision failed with `empty_response` or `truncated`, leave the case,
source snapshot, comparison and both earlier attempt records intact.
Set `extensions.mind_growth.canary_limits.max_recovery_attempts` to `1`
alongside `max_revisions: 1`. Both budgets default to `1`; explicitly set
`max_recovery_attempts: 0` to withhold this recovery. The next cycle
checks that the stored admission and failure match the same original
candidate, case and failed criteria. A recovery requires an absent revision
file. It has its own exclusive admission and permits at most one successful
revision for the case. A failed recovery remains visible after restart.

Run the independent comparison again for a newly saved revision. A successful
generation alone provides no evidence that a failed check improved.

### Investigate a measured discrepancy

The optional `canary.diagnostic` scope is for a specific, already rejected
revision. It needs both an independently failed criterion and a measured
counterexample. A failed label alone cannot start another inference. The
operator keeps the original approval and budgets, then adds a scope like this
to the canary settings.

```ruby
scope[:diagnostic] = {
  candidate_id: reviewed_revision_id,
  editable: ['spec/report_spec.rb'],
  context: [{ path: 'lib/reader.rb', sha256: approved_excerpt_digest }]
}
```

Place the reviewed caller excerpt at `<base_path>/context/lib/reader.rb`.
Use the SHA-256 of those exact bytes. Editable paths must be drawn from the
original approval. Context paths must be disjoint from that approval.
The input size bound includes the excerpt and the measured observation.

Measure the trusted, unmodified host separately, in two disposable homes with
and without a populated default directory. Keep all proposed source away
from that probe. Eval 0.3.18 accepts the paired readings on its local client.
Mind Growth forwards them only from the operator's client constructor.

```ruby
operator = Legion::Extensions::MindGrowth::Client.new(fixture_measurements: readings)
review = operator.compare_candidate(reference: reviewed_files)
p review.slice(:diagnostic_status, :counterexample_id)
```

Once `diagnostic_status` is `:ready`, the next growth cycle may request one
edit set against the selected revision. The model receives only the selected
files, the approved caller context, the objective and the measured discrepancy.
The edit schema excludes all context paths. Replaying a measurement with a new
timestamp, host version or wording does not renew its budget.

The intervention has a separate ID and files. The original and revised
proposals remain intact. Repeat the independent comparison without the
measurement pair to inspect the static effect. No intervention is installed,
executed, or automatically retried.

### Resolve one ambiguous edit

If the measured intervention fails with `ambiguous_edit`, keep its original
admission, failure and observation files. To allow one follow-up, save just
the rejected JSON edit envelope at
`<base_path>/failures/<counterexample_id>.json`. Supply a reviewed declaration
excerpt for each caller under `<base_path>/declarations/` using the same
relative path as its context. Add this alongside the existing diagnostic
scope, preserving the same inputs and limits.

```ruby
scope[:correction] = {
  counterexample_id: measured_id,
  failed_edit_sha256: rejected_json_digest,
  declarations: [{ path: 'lib/reader.rb', sha256: declaration_digest }]
}
```

The two SHA-256 values cover the exact bytes on disk. Codegen 0.2.16 must
reproduce the ambiguity on the reviewed revision and find a unique enclosing
block for each occurrence. A partial, overlapping or ambiguous set of blocks
cannot be offered. The number of choices is bounded by
`canary_limits.max_edits`.

Check `client.growth_status[:canary][:correction_status]` for `:ready`.
The next growth cycle offers the model every matching block and line number,
together with the declaration, caller excerpt and measured observation.
The model returns a single path, region ID and replacement. Mind Growth
obtains the exact original block from Codegen and submits that literal edit.
The rejected replacement and withheld reference stay outside the prompt.

The admission in `correction-attempt-<counterexample_id>.json` survives
restart even when the follow-up fails. A successful edit produces an inert
`correction-<counterexample_id>.json` containing the failed edit digest,
match count, line numbers, selected region and prior candidate IDs. Repeat
the independent comparison to measure the selected change.

### Keep a selected block intact

A region reply can finish normally but contain only the block's opening
line. If Codegen returns `invalid_syntax`, keep both earlier admissions and
their failure records. To permit one smaller decision, place that rejected
region reply at `<base_path>/failures/<sha256>.json`, named for the SHA-256
of its exact bytes. In a new copy of the approval, retain every field and add
`scope[:correction][:rejected_sha256]` with that digest.

Mind Growth checks the captured region ID and opening line against the
reviewed sources and reproduces the syntax failure with Codegen. Without
that evidence, or without the optional statement editor, no request starts.
The model sees the measured criterion and the actual caller, then chooses
one existing statement to replace or insert after. Codegen requires a single
complete Ruby statement, preserves the surrounding block and validates the
expanded literal edit as source text.

Read `growth_status[:canary][:decision_id]` to locate the separate
`attempt-<decision_id>.json` and, if accepted, `candidate-<decision_id>.json`.
The decision ID depends on the measured case. Reformatting a rejected reply
cannot renew the budget. A rejected statement stays held after restart.
A saved statement still needs the independent comparison above. The local
operator can see the earlier measured question until a valid comparison
confirms resolution or supplies a newer finding. Technical review for
other consumers stays independent of the local experiment.

## Bounded native corrections

An explicitly configured local verification request can start with a real, no-model
baseline evaluation. The first scheduled cycle records its result. A later
cycle may use a verified failure to generate one inert correction when the
startup repair policy and `canary_limits.max_revisions: 1` already permit it.
The model chooses the edit within pinned statement bounds; caller arguments
cannot grant permission or replace the failed evidence.

`local_verification.input_action` defaults to `dispatch`. An explicitly configured
`preview` authenticates an already cached baseline and matching immutable archive,
then prepares the same eligible pending input without starting Eval, contacting a
provider, creating locks or admissions, publishing records, or renewing a spent
attempt. It returns `input_prepared` identity/digest metadata. Missing, stale or
ineligible parents hold; task arguments cannot change this startup action.

A fresh canonical baseline may pin one prior rejection with
`rejected_history: { kind: 'verification', id:, record_sha256: }`. The native
reader authenticates the original attempt against the same source and controls,
then includes its exact scoped edit and opaque outcome deltas as information.
The fresh baseline remains the sole repair parent. Historical input cannot grant
another attempt, substitute a failed child source, or expose private test and
dependency bodies. Omit the field to retain the existing input.

An optional canonical-baseline `task_context` enrollment identifies the approved
target source, an existing editable statement, its complete enclosing-method
span, and the excerpt digest. The native builder verifies those identities and
includes that original method as read-only task context before preparing input.
It accepts no supplied source text or additional file path. The edit grant stays
limited to the original statements; preview, generation, and later consumption
must retain the same context identity. Without the option, input is unchanged.
The closed shape is `{ path:, source_sha256:, selector: { method:, line:, sha256: },
span: { first_line:, last_line: }, excerpt_sha256: }`. The path and selector must
already belong to the repair scope; the span must identify the full method.
Only literal `nil` keyword defaults on the target method are permitted. Positional
defaults, block defaults, other expressions and nested definitions are excluded.

For registered trials, the control probes establish eligibility. Their receipt
pins the package's editor controls, or the shared probes for legacy governance.
The canonical Eval child measures the repair parent separately. A dispatch marker consumes
the generation slot, not the verdict: the next cycle can restore the saved
proposal for verification without dispatching the generator again. A refused
baseline replay remains unassessed. The scheduler retains its reference and
original reservation in `growth-scheduler.json` and considers other registered
work on subsequent ticks.

The next cycle restores that exact proposal and independently grades it using
the same frozen inputs. Replays reuse the records without another model call
or test run. `baseline_recorded`, `revision_generated`, and
`revision_evaluated` describe different work: a successfully recorded operation
can still report a failed assessment. Behavioral fixture results always retain
`approved: false`; qualification alone never grants adoption. A refused
independent review remains `review_held` and is not a repairable test failure.

This uses the existing Growth timer and Runner, with no new queue, remote API,
or automatic deployment. See [native setup and custody](NATIVE_INTEGRATION.md#bounded-native-correction)
for the closed request, statement scope, limits and artifact contract.

For a self-change enrollment, retain the complete approved operator scope in
`mind_growth.canary`, parsed from the same pinned scope file as the baseline
request. Keep its exact scope digest in the adoption policy across fresh starts
and guarded rollback. Fixture-only baselines remain non-adopting.

Canonical enrollment records the raw target identity separately from pinned
read-only sources and setup. The snapshot helper does not serialize these facts
into model input or grant approval; a compatible native producer must supply
matching execution custody. Standalone snapshots are not a live single-load or
adoption proof.

An approved canonical baseline request uses `source_layout: 'canonical'` plus
`verification_dependencies_path` and its SHA256. The private document is
`{ schema_version: 1, readonly_sources: [{ path:, source:, sha256: }] }`.
Keep `scope.files`, the source root, and proposer sources target-only. Dependency
bodies stay private to verification and are never included in baseline records
or proposer input. The pinned prelude runs as separate setup, never a raw-target
prefix. Native Eval receives the canonical snapshot and exact raw target bytes;
full execution, setup, loader, spec, and helper identities must match custody.
An absent selector preserves flat behavior. Canonical baseline enrollment does
not approve a repair or permit a flat child grade to masquerade as canonical.

## Autonomous native sibling contracts

The ordinary `GrowthCycle` actor runs the entire loop. A host can start without
a prior trial by setting `extensions.mind_growth.contract_preparation.route` to
an explicit `provider`, `instance` and `model`, and `base_path` to an absolute
controller directory outside the checkout. Its parent must already exist,
be owned by the daemon user and have no group or other access. Growth can
create the private leaf for either first enrollment or intake. A new trial runs
in a clean baseline worker if the host already loaded a different generation.
The scheduler records a preparation origin, not an invented rejection.
Existing enrollments and explicit requests take precedence.
With no preparation route or enrollment, the ordinary proposal workflow remains
in effect.

Keep autonomous builds, local verification, repair and adoption enabled.
Codegen must enable specs and independent review. With no explicit reviewer,
the job binds a single review to the frozen route and output budget. An
incompatible explicit reviewer defers enrollment; it is never overwritten.
Approval always requires an independent result. Native B proposals require
distinct requests, equal requested and effective limits and matching observed
provider, instance, model and revision. Unknown deployment identity is
unassessed, not an equal revision.

The compiled Codegen contracts diagnose omitted accessors or public singleton
aliases, heredoc text advertised as callable API, and nonpublic methods exposed
as public, each with a distinct validator defect. A cited pipeline failure only wakes
diagnosis: the selected template must independently reproduce its own failed
and protected checks against the pinned source before enrollment. The scheduler
then creates, validates and freezes the package without a manually authored
trial directory. Unsupported observations remain preparation work.

With Core 1.9.82, Tasker 0.4.11, Learning 0.1.23 and Factory 0.1.14, technical
checks retain bounded failure codes and opaque task references beside their
cited receipt IDs. Independent diagnosis preserves that provenance. Raw errors,
task bodies and latest pipeline snapshots are not substituted for task-bound
evidence. A changed failure code alone never creates a distinct repair episode.

A closed operation stays closed for its original failure. Another episode on
the same operation requires an immutable, root-bound diagnostic receipt and
native controls distinguishing it from prior failures. A different name, code,
source digest or observation is not sufficient. With an authenticated retained
parent, preparation preserves the prior repaired behavior as additional
candidate qualification checks; an unsupported parent cannot be enrolled.
An occupied scheduler slot resumes before preparation freezes another package.
After declined or deferred retention, the next eligible trial inherits the
restored G1 selection, including its new rollback selection ID. This is not
credit for retaining G2. An unavailable restored selection blocks preparation
on that source family rather than substituting installed bytes.

Technical, workflow and screened change observations can wake diagnosis while
another trial runs. A matching recovery withdraws the observation. A saved
reply may finish publication after restart, but a consumed admission without
a reply is not another generation opportunity. Ties and losses keep the
authenticated G1 as parent without earning winner credit.
If the first proposer returns a rejected edit, its private admission and
terminal record remain authoritative. The normal actor can still deliver the
other proposer's first request under the existing authenticated assignment.
An input difference is recorded separately from matched deployment evidence;
the rejected pair cannot enter transfer or be promoted.

`growth_status` reports the controller and bound trial workspaces under
`reactor`. Invocation totals count distinct response-backed native request
IDs; replay is not a new call. Incomplete usage stays unknown. A selection,
approval or rollback alone is not a reported gain.
`reactor.scheduler` includes the current reader measurements and reservation
plus the latest recorded disposition for each weakness. A failed preparation
can therefore be distinguished from a consumed model attempt.
When waiting, the scheduler also records the reason and blocked identities.
An unassessed comparison exposes each arm's disposition and the admitted input
change separately from the reason matching failed. No response text, sealed
answers or request IDs are included in this projection.

The structured repair schema offers only the authorized statement texts as
`before` values, without indentation from the surrounding method excerpt.
It requires a nonempty, single-line `after` with no outer whitespace. The editor
and independent evaluator still check returned bytes without rewriting them.

Each package binds its editable methods, public obligations, independent good
and wrong controls, selected source, route, limits and private transfer cases.
Qualification uses Eval's inert canonical snapshot delivery and Exec's native
read-confined child. The actual Codegen calls supply the delivered evidence;
timestamps, identities, cached output and an already-visible fact earn no causal
credit. Transfer resolves the frozen enrollment rather than a derived B request
ID, and supplies the real public source to the repairer.

Qualification, review, comparison and transfer select the native protocol from
the complete registered owner/method/path pair, not the profile's display name.
The nondefault-profile regression loads its compiled catalog in each fresh
worker and reaches nine C executions, G2 restart and rollback. An unknown pair
is not a new protocol. The historical Factory B scope remains rejected: its
declared method and pinned statement disagree, and its frozen files are not
rewritten or repurposed into a new attempt.

The templates pin Codegen 0.2.25 source bytes and use Eval 0.3.50, Exec 0.1.23
and legion-settings 1.4.9. CI pins their exact tested revisions. Native controls
exercise preparation, independent review, cold G0/G1, nine blinded C executions,
cold G2, restart, rollback and terminal-slot release. Deterministic test
transports are not evidence of a model-generated improvement.
The literal confirmation path requires Eval's call-aware safety check so
nonexecuting operation names do not prevent the frozen behavioral measurement.

The original accessor profile remains trial-only: its frozen package has no
confirmation panel and cannot earn durable retention. The separate
`codegen-sibling-heredoc-v1` template precommits three transfer cases and twenty
disjoint confirmation cases. Confirmation requires a net lead of at least two
over each control, no protected losses and compliance with its frozen assistance
and cost limits. A retained decision still earns no gain credit until the next
repair actually consumes the selected winner.
Confirmation reopens the authenticated G1 selection pinned by its native plan;
rollback's new selection ID does not change that frozen comparison. Ordinary
comparison inputs still require the live selected parent. A failed confirmation
advance remains a refusal even when no final panel result has been written.
Cold confirmation uses the existing one-dispatch worker channel. The daemon
authenticates completed recovery and its rollback generation/manifest before
forwarding the pinned inference request; the cold process receives no provider
configuration.

Its `sibling_literal_exclusion_v1` comparison requires removal of one falsely
callable declaration from the actual B request, with all other fields unchanged.
It independently checks the restricted static source/client relationship,
rejects a duplicate claim elsewhere in the request, and requires restoring A
to restore the false declaration. The historical accessor comparison is
unchanged; arbitrary deletions or different assignment text do not qualify.

`codegen-sibling-visibility-v1` uses `sibling_visibility_exclusion_v1`.
It checks a bounded `extend self` module and an explicit client call. The
removed declaration must identify a private or protected instance method with
no public singleton override. Dynamic visibility changes, ambiguous owners and
unrelated request edits do not qualify. Native controls protect explicit
singleton methods and methods after a `public` reset. The template independently
rechecks accessor and heredoc behavior on a carried parent, retaining only
checks that actually passed. Its three transfer cases and twenty separate
confirmation cases use the same lead and regression rules as the heredoc trial.
These are independently authored test materials, not evidence of a live gain.
On an inherited visibility trial, the next A request consumes the validator's
result for the new public reproduction. The baseline, edited and restored
causal probes also use the selected validator. Neither sealed answers nor
an earlier model response supplies that evidence.

`codegen-sibling-aliases-v1` requires a public singleton alias bound to an
existing method and a real client call missed by the validator. The
`sibling_alias_declaration_v1` comparison accepts the addition of exactly that
binding to the downstream request, with all other evidence unchanged. It uses
three blind transfer cases and twenty separate confirmation cases. Release
order determines which earlier controls must distinguish a new failure, not
which trial runs first. The scheduler still ranks observations and verifies
historical packages. Repairs on a selected parent must preserve its recovered
behavior, including when the alias and visibility trials run in reverse order.

Retained-use observation supports the sibling validator's Array result through
the real public evidence consumer, not a whole-request String comparison.
Credit requires a fresh call from the selected source and the exact outgoing
packet, reply and proposal; saved or copied traces are insufficient. Retained
dependencies are checked against the selected source vector even when the next
repair edits another file. This capability does not change any frozen trial's
confirmation or retention rule.

New packages freeze `route_policy: enrollment_pinned_v1` and an explicit provider,
instance and model. Set `extensions.mind_growth.contract_preparation.route` for
future packages; when absent, preparation inherits the manager's enrolled route.
Changing that setting cannot change an existing package. Historical profiles
remain vLLM-only. Cold consumers verify the frozen route, and generation,
independent review and both comparison arms use the same pin without fallback.
The native controls exercise vLLM and Ollama in separate fixture trials; they do
not make live calls to either provider.

## Optional Swarm review

One agent ID contributes one vote per proposal. Replaying the same ballot
is idempotent. A conflicting vote returns `:already_voted`. A new quorum
event requires the decision to change. A missing Swarm workspace cannot
record a vote. Swarm consensus remains advisory and separate from
governance approval.

The host can supply `lex-swarm` for collaborative reviews. Create a charter
with `create_build_swarm`, join with `join_build_swarm`, then call
`execute_swarm_build` and `complete_build_swarm` with the returned `charter_id`.
Closed charters cannot run again. Parallel builds still require the unattended
build-enable setting and all governance checks.

Use `consensus.threshold` above 0.5 and at most 1.0. Set
`consensus.escalation_threshold` between zero and that majority threshold,
excluding the upper bound. Each competition defaults to the configured
`competition.trial_iterations` and `competition.history_limit`. Both
are positive integers. A trial records supplied metrics and the requested
iteration count. Only positive `invocation_count` values establish an
observation. An incomplete or tied comparison cannot select a winner.
Replacements are recorded in this process only.

An `integration_sweep` compares adjacent proposals from the workspace. Static
checks report name collisions, invalid categories and duplicate or malformed
method names. The `unverified` list identifies omitted metadata. A compatible
result means no conflict was found in supplied declarations. The comparison
never invokes a runner, installs code or activates an extension.

## Diagnostics

Each direct model attempt emits one `unknown` log immediately before dispatch.
Search for `action=gaia_llm_call source=lex-mind-growth` to see the operation,
API, message size in bytes, phase and proposal or extension reference. Skipped
calls emit no marker. A retry has its own marker.

Debug logs show how many observations went into each practice decision, which
method was selected, why a forecast was withheld and how many correct predictions
it needs to recover. The dream agenda reports the categories with architectural
gaps. These decisions are separate from permission to build an extension.

For a build, follow `proposal_id` from risk assessment through the build stages
and isolated phase check. A cycle summary counts held and failed builds as
well as completed ones. A successful activation reports `scope=process`.
Warnings identify missing build providers, invalid inputs, failed builds,
stale registrations and phases exceeding the configured tick budget.

Composition changes share a `rule_id` across add and remove operations. Impact
scores identify whether a peer distribution was available. A cross-extension
report marked `scope=static` runs no phase. Enabling or disabling a verification
record changes only this process's view of that registration.

## Development

```bash
bundle install
mkdir -p tmp
bundle exec rspec --format json --out tmp/rspec_results.json --format progress --out tmp/rspec_progress.txt
bundle exec rubocop -A
```

Development and CI load published Codegen, Eval, Exec, Settings, Learning, Affect
and shared LLM artifacts, including the native vLLM test provider and Synapse.
The remaining pinned core LLM, Self and Coldstart sources qualify implementation
compatibility; they do not establish publication or deployment readiness.
An explicitly selected `GEM_HOME` inside this checkout may use an already
prepared `.ci-dependencies` directory beneath that home and its separate lock.
This developer bundle uses the same Gemfile and full suite. A normal gem home,
the runtime dependency paths and the existing CI companion selection are unchanged.
Independent pinned reviews require Eval 0.3.54 or later and the native logical
routing and terminal receipt API from core LLM 0.16.91 or later. Missing native support leaves that
review unassessed without an approval or a second attempt.

Source-edit exercises additionally require a real Git
project. Pass its `source_root:` to `run_growth_cycle` or `ContractPreparation`;
the existing repository, revision and file commitments still apply. An installed
gem without a Git project cannot establish that source-edit target.

The CI Codegen checkout is a source fixture at the published release commit. It
does not change Bundler's selected gem, and the fixture verifies that its target
bytes match the installed artifact. Full macOS suites require native transfer
isolation. Mapping and transfer checks use the actual JSON, logging and Exec APIs
with temporary files.

## License

MIT
