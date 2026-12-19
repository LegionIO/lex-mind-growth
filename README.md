# lex-mind-growth

**Version**: 0.3.5

A LegionIO cognitive architecture extension for autonomous cognitive expansion. Analyzes the current extension ecosystem against five reference cognitive models (Global Workspace, Free Energy Principle, Dual Process, Somatic Marker, Working Memory), identifies capability gaps, proposes new extensions to address them, evaluates proposals through a multi-dimensional scoring pipeline, and manages a staged build lifecycle for approved proposals.

All 25 phases of the mind growth roadmap are complete.

## What It Does

Provides an autonomous growth loop for the cognitive architecture across multiple dimensions:

1. **Analyze** — compare the consolidated `lex-agentic-self` metacognition subsystem catalog against reference model requirements to find gaps. An empty or unavailable inventory stops growth before proposal creation.
2. **Propose** — generate concept proposals for missing capabilities, scored on novelty, fit, cognitive value, implementability, and composability. Optional LLM enrichment and redundancy checking.
3. **Build** — execute the staged build pipeline (scaffold, implement, test, validate, register). Registration requires the consolidated metacognition registry. Other optional stages retain stub behavior when their dependencies are unavailable; a stub result is not evidence that code was generated or tested.
4. **Validate** — confirm proposal structure and fitness of live extensions
5. **Govern** — vote-based governance with quorum, cooldown, and risk tiers
6. **Monitor** — health scoring, usage stats, decay detection, and auto-pruning
7. **Evolve** — evolutionary pressure: select weak extensions for improvement, merge, replace. Competitive tournament evolution (v0.2.1).
8. **Swarm** — coordinate multi-agent build swarms with consensus voting (v0.2.0)
9. **Introspect** — retrospective session reports, trend analysis, and learning extraction
10. **CLI** — `legion mind-growth` with 10 subcommands (v0.2.1 via LegionIO)

## Optional GAIA integration

Use `legion-gaia` 0.12.0 or later when testing or wiring runners into GAIA's tick cycle.
The integration calls `Legion::Gaia::PhaseWiring.resolve_runner_class` with `ext_sym:`
and `runner_sym:`. Bundler uses a sibling GAIA checkout for local integration tests
when available. Standalone analysis and forecast calibration work without GAIA.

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

## Analyzer settings

Each call reads the current rules under `extensions.mind_growth`. You can override
individual settings. The example shows the defaults.

```json
{
  "extensions": {
    "mind_growth": {
      "practice": {
        "history_limit": 256,
        "window_seconds": 2592000,
        "attempt_limit": 12,
        "citation_limit": 4,
        "min_failures": 2
      },
      "forecast_calibration": {
        "miss_limit": 2,
        "recovery_hits": 2,
        "max_grades": 256
      }
    }
  }
}
```

Use positive integers. Practice requires `min_failures <= attempt_limit <= history_limit`.
Both forecast thresholds must fit within `max_grades`. An invalid policy raises
`ArgumentError` before the analyzer processes evidence. Practice keeps only the most
recent `history_limit` outcomes and rejects longer lists of consumed IDs. Forecast
calibration rejects oversized histories with `reason: :invalid_input` and `mode: :shadow`.
Each call reconstructs the decision from its supplied history. No counters carry over
to the next person, task, or call.

## Usage

```ruby
require 'legion/extensions/mind_growth'

client = Legion::Extensions::MindGrowth::Client.new

# Analyze gaps against reference cognitive models
client.analyze_gaps(existing_extensions: [:emotion, :memory, :prediction, :identity])
# => { success: true,
#      models: [
#        { model: :global_workspace, coverage: 0.2, missing: [:attention, :broadcasting, ...] },
#        { model: :free_energy, coverage: 0.17, missing: [:free_energy, :predictive_coding, ...] },
#        ...
#      ],
#      recommendations: [:attention, :working_memory, :executive_function, ...] }

# Full cognitive profile
client.cognitive_profile(existing_extensions: [:emotion, :memory])
# => { success: true, total_extensions: 2,
#      model_coverage: [...], overall_coverage: 0.15 }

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
# => { success: true, proposals: [...], count: 0 }

# Evaluate fitness of live extensions
client.validate_fitness(extensions: [
  { invocation_count: 500, impact_score: 0.8, health_score: 1.0, error_rate: 0.02, avg_latency_ms: 120 },
  { invocation_count: 5,   impact_score: 0.3, health_score: 0.6, error_rate: 0.3,  avg_latency_ms: 4000 }
])
# => { success: true, ranked: [...], prune_candidates: 1, improvement_candidates: 0 }
```

## Autonomous Build Policy

Unattended builds are disabled by default. To opt in, configure Legion settings:

```json
{
  "mind_growth": {
    "autonomous_build": true,
    "base_path": "/srv/legion-generated"
  }
}
```

Create the build directory before enabling the setting. It must be outside the daemon's
Git working tree (or its working directory when not in Git). Symlinks are resolved;
per-request `base_path` overrides must stay within the configured directory.

The hourly actor, governance-quorum callbacks, and parallel swarm builds share the same
orchestration gate. They assess each approved proposal with `RiskAssessor` before building:

| Risk | Unattended behavior |
|------|---------------------|
| Low | Eligible at the auto-approval score threshold |
| Medium | Held until governance quorum approves |
| High | Held for explicit human action; quorum cannot substitute |
| Critical | Blocked |

`force: true` bypasses only the score threshold, never opt-in, path, risk, or governance
checks. A quorum callback can release a lower-scoring approved proposal but still
applies the same safety checks. Build traces include each held proposal's reason.

Successful unattended builds stop at `:passing`; they never wire themselves into GAIA.
After reviewing the generated code and approving activation, explicitly invoke:

```ruby
Legion::Extensions::MindGrowth::Runners::Orchestrator.post_build_pipeline(proposal_id: proposal_id)
```

Explicit `client.build_extension` calls remain manual operations with their existing
path contract. The autonomous opt-in is not required for those calls.

## Development

```bash
bundle install
bundle exec rspec
bundle exec rubocop
```

## License

MIT
