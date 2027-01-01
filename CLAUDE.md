# lex-mind-growth

Mind Growth compares the current extension inventory with five cognitive models, proposes improvements and manages approved work. Use [the README](README.md) for examples and the [client](lib/legion/extensions/mind_growth/client.rb) for the full public interface.

## Architecture

- The [Analyzer](lib/legion/extensions/mind_growth/runners/analyzer.rb) reads the consolidated Self metacognition catalog. An unavailable or empty inventory stops a growth cycle before it proposes work.
- CognitiveModels checks global workspace, free energy, dual process, somatic marker and working memory coverage. ConceptProposal tracks evaluation and status. ProposalStore retains the newest proposals and can rehydrate them from cache.
- FitnessEvaluator ranks observations using invocation rate, impact, health, errors and latency. PhaseAllocator selects candidate tick phases. CompositionMap holds rules for planning downstream calls.
- [Defaults](lib/legion/extensions/mind_growth/settings.rb) live under `extensions.mind_growth`. The [constants](lib/legion/extensions/mind_growth/helpers/constants.rb) define the status, category, evaluation and risk vocabularies. Read configurable values from settings.

## Runner guide

The 18 modules under `Legion::Extensions::MindGrowth::Runners` have separate responsibilities.

| Area | Runners | Starting points |
| --- | --- | --- |
| Coverage and proposals | Analyzer, Proposer, Validator | `cognitive_profile`, `recommend_priorities`, `propose_concept`, `evaluate_proposal`, `validate_fitness` |
| Planning and execution | Orchestrator, Builder | `run_growth_cycle`, `growth_status`, `build_extension`, `build_status` |
| Approval | Governance, RiskAssessor | `submit_proposal`, `vote_on_proposal`, `tally_votes`, `assess_risk` |
| Activation | Wirer, IntegrationTester | `analyze_fit`, `wire_extension`, `test_extension_in_tick`, `test_cross_extension`, `benchmark_tick` |
| Tracking | Monitor, Retrospective, Dashboard | `health_check`, `decay_check`, `trend_analysis`, `learning_extraction`, `full_dashboard` |
| New capabilities | Composer, DreamIdeation | `evaluate_output` plans dispatch. `dream_agenda_items` supplies Imagination with `:architectural_gap` entries. |
| Improvement | Evolver, CompetitiveEvolver | `select_for_improvement`, `propose_improvement`, `run_trial`, `compare_results`, `declare_winner` |
| Collaboration | SwarmBuilder, ConsensusBuilder | `create_build_swarm`, `execute_swarm_build`, `vote_in_swarm`, `resolve_disagreement` |

## Practice and forecasts

Load `legion/extensions/mind_growth/runners/analyzer` directly for standalone analysis. This avoids registering the governance listener.

- `recommend_practice(task:, outcomes:, now:, consumed_ids: [])` takes independent, verified outcomes for one task and relationship generation. A recovery or consumed evidence ID closes the episode. The default minimum is two new failures.
- `calibrate_forecast(focus:, grades:)` replays one topic's grades. Two misses move it to `:shadow` by default. Two consecutive correct withheld predictions restore eligibility.
- GAIA owns the scoped history and decides whether to act. Neither analysis call creates a proposal, grants permission or starts work.

## Evaluation and governance

Exact name matches block duplicate proposals. Semantic review uses the most recent 20 candidates and a similarity threshold of 0.8 by default. Optional model calls use the native response. When evaluating a proposal, explicit scores take precedence. The configured fallback score defaults to 0.7 and must remain below the automatic approval floor.

Every dimension must meet the applicable minimum. These dimensions are novelty, fit, cognitive value, implementability and composability. The approval floor is 0.6 and the automatic approval floor is 0.9. Governance requires at least three votes. Configuration can tighten these limits.

| Risk | Unattended behavior |
| --- | --- |
| Low | Eligible after score and other checks pass |
| Medium | Wait for an approved governance quorum |
| High | Requires human action |
| Critical | Blocked |

## Build pipeline and activation

1. `Legion::Extensions::MindGrowth::Actor::GrowthCycle` waits for its first interval, 3600 seconds by default. The actor checks `autonomous_build` and the presence of Codegen or Exec. The orchestrator rechecks opt-in before proposing and before building.
2. For unattended work, set `extensions.mind_growth.autonomous_build` to true and configure an existing `extensions.mind_growth.base_path` outside the daemon working tree. The target must stay within that directory after resolving symlinks. The timer, governance callbacks and parallel swarm builds share this check. `force: true` bypasses only the score threshold.
3. Builder stages cover scaffolding, implementation, tests, validation and registration. Codegen, the LLM client and Exec provide the optional stages. Inspect each stage's result for skipped work. Registration requires the Self metacognition registry. A shared budget limits the pipeline to three failed attempts and 600,000 milliseconds by default. Operators may reduce either budget.
4. Successful unattended work stops at `:passing`. After explicit review, `Legion::Extensions::MindGrowth::Runners::Orchestrator.post_build_pipeline(proposal_id:)` verifies the host's current sensory phase and measures one isolated `filter_signals` call. Unsupported targets stay at `:passing`. An `activated: true` result concerns this process. The optional proposal cache cannot guarantee recovery after restart.

## Development

The [Gemfile](Gemfile) uses sibling gems when their directories and gemspecs exist. GAIA supplies its own optional phase probe and has its own integration tests. Keep generated test reports under the ignored `tmp/` directory. Follow the [full test and lint commands](README.md#development).
