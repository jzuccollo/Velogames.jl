---
trigger: model_decision
description: Standing Velogames.jl architectural decisions, scraper/archive traps, Bayesian calibration choices, deploy-clone operations, and gate-result reporting discipline. Load when modifying the Bayesian model, scrapers, archive, simulation, backtesting, or publishing/deploy workflow.
---

# Velogames.jl — standing lessons and architectural decisions

## Data integrity & scraper traps

- **Cloudflare & headed-browser transport:** Cloudflare blocks `HTTP.jl` on both Velogames and PCS; fixed in Sept 2026 via a headed-browser transport (Julia fetches again; reconstruction deliberately cannot).
- **Velogames rate-limiting under burst:** Challenge pages parse as HTML, so blocks get misreported as parse failures. Rate-limit penalties are per IP and escalate on retries.
- **PCS Oct 2026 layout change:** Startlist, `/gc` `resultCont`, and specialty breakdown (100-row cap) were fixed Oct 2026; stage profiles still return 0 stages; the one-day model ignores Hills.
- **VG team column went national after Euros:** Broke domestique discount and team cap at Bernocchi/Tre Valli; teams are now sourced from PCS (Oct 2026).
- **Render config path trap:** A race config placed outside `data/` silently runs with no odds.
- **PCS `/result` on grand tours:** Returns final-stage result, not GC (GC scraper scopes to active `resTab` on `/gc`).
- **Race history ignores course changes:** History signal and one-day model cannot see finish type (e.g. Veneto 2025 finished in Verona).

## Model & calibration decisions

- **BayesianConfig reparameterisation:** 3 precision scale factors (`market_precision_scale=4.0`, `history_precision_scale=2.0`, `ability_precision_scale=1.0`) + fixed within-group ratios; access effective variances via `pcs_variance(config)`, `odds_variance(config)`, etc.
  - `market_discount` (default `8.0`): inflates non-market signal variances at the race level when odds are present.
  - Block-correlation discount: `within_cluster_correlation=0.5`, `between_cluster_correlation=0.15` across market/history/ability clusters.
  - `_odds_to_oracle_ratio=5.0`; trajectory signal removed; `vg_hist_decay_rate=0.8`.
  - Last-start DNF signal shipped (`10d/0.5`, ties on team points); recent-points form adds nothing.
- **Calibration workflow:** Primary tuning uses prior predictive checks (`src/prior_checks.jl`) and prospective evaluation (`src/prospective_eval.jl`), not backtesting (too few races with market signals to tune 5 parameters). Per-signal SBC passes `skip_block_correlation=true` to isolate conjugate updates from post-hoc discounts.
- **Simulation noise (`simulation_df`):** Student-t draws via `_rand_t(rng, df)` (`simulation_df=5` in notebooks, `nothing` default Gaussian). PIT right-skew comes from converting strength to VG points (underestimating cheap/mid-tier outsiders), not rank ordering.
- **Known model blind spots:**
  - GT 2nd–4th sprinters over-predicted (~32% unmodelled DNF + outcome compression).
  - Classics/breakaway raiders under-rated (both in GTs and one-day races).
  - Paired-race form transfer (e.g. Québec→Montréal) is noise; do not hand-adjust off a two-day-old result.
  - One-day `simulate_race` lacks a shared race-day / team-block factor, making extreme-tail team correlation too optimistic.
- **Stage-race roadmap (Phase 4):** Per-stage optimisation (skip per-stage jersey bonuses, model overall race points/jersey, accept 3–4× slowdown) using base Bayesian strength + stage-type modifiers + α-blended persistent/stage noise. Note `render_stagerace.jl` had an undefined `vg_history` bug at line 87.

## Archive, publishing & deploy-clone operations

- **Shared archive:** `~/Dropbox/code/velogames/archive/{data_type}/{pcs_slug}/{year}.arrow` (or `.feather` legacy); archive key is `"predictions"` (plural).
- **Split with `vgleague`:** Phase 3 publication moved to Python (`~/code/vgleague`), which builds and deploys every page of the combined site. `~/code/velogames-deploy` runs the ETL behind `vgleague`'s launchd hook and deploys nothing — always pull `velogames-deploy` after pushing `velogames` or committed changes never run.
- **League roster archive:** If the assessor warns "No archived roster" after a race, the hook failed; run `ingest_league.jl`.

## Reporting discipline

- **Gate-result scrutiny:** Fact-check data-coverage claims; a metric's null result is not proof a mechanism has no value if the metric cannot observe its real mode of action.
