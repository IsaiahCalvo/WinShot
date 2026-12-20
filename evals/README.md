# WinShot X parity and benchmark inputs

The feature contract is [feature-parity-evals.json](../contracts/feature-parity-evals.json). Source status describes the audit. A feature earns a pass only through a result with the specified evidence. Windows and macOS must pass every row. Rust reports component fixtures for rows marked `rust_result_required`.

## Run

```text
python evals/fixture_vectors.py --check
python evals/scorecard.py
python evals/hillclimb_tracker.py --record-baseline
python evals/hillclimb_tracker.py
python -B -m unittest discover -s evals
```

Each fixture manifest contains named inputs and expected outputs. Paths resolve from `evals/fixtures`. Compare output image dimensions and decoded row-major RGB hashes. PNG hashes identify the distributed file bytes. ZIP round trips compare decoded pixels and JSON semantics. The v1 project retains source pixels within its blackout area. The separate flattened fixture tests an opaque blackout over the source.

## Input files

The scorecard reads live baselines from `evals/competitors/*.json` and the initial Apple Silicon probe from `evals/macos-native-probe.json`. The Windows data comes from `artifacts/evals/windows-competitors/baseline.json`. The scorecard also reads the original archive sizes directly, with `--windows-archive PATH` available to select an alternate archive inventory.

Candidate discovery checks `apps/windows-native/native-baseline.json`, `crates/winshot-core/bench-results.json` and `evals/candidates/*.json`. Use schema 1 reports as shown below. Each JSON file can hold one report or a schema 1 object with a `reports` list. The fixed paths can infer their platform. Other schema 1 files declare `windows`, `macos` or `rust`. Reports for one platform merge when the build version and environment match and entries agree. Use `--result PLATFORM=PATH` to choose one report explicitly. Existing files in `artifacts/evals/results/{rust,windows,macos}.json` serve as a fallback. If there is no Windows report, discovery imports executable size, hidden tray readiness and idle resources from the raw native benchmark as observations. Discovery skips raw formats it cannot import at the fixed paths. Existing peer files in `artifacts/evals/baselines/` and explicit `--baseline PEER=PATH` can supply alternate peer results.

Reports with `"historical": true` stay available through `--result`. A report with a separate `comparison_track` name carries observations for its own rig or workload. The scorecard shows these alongside the platform candidate. The tracker records them when you run it without `--result`. With `--result PLATFORM=PATH`, the tracker evaluates the named platforms and keeps other discoveries available for scorecard comparisons.

This partial candidate report illustrates the shape.

```json
{
  "schema_version": 1,
  "platform": "windows",
  "version": "candidate build identifier",
  "environment": "rig identifier with frozen OS, hardware, driver, power and display setup",
  "features": {
    "CAP-016": {
      "status": "pass",
      "eval_type": "deterministic-fixture",
      "evidence": "run log or artifact reference"
    }
  },
  "metrics": {
    "startup": {
      "value": 125,
      "unit": "ms",
      "statistic": "p95",
      "profile": "cold process to working capture hotkey at shipping defaults",
      "valid": true,
      "evidence": "trace and raw samples"
    },
    "scrolling_reliability": {
      "attempts": 300,
      "successes": 297,
      "silent_corruptions": 0,
      "unit": "failure_rate",
      "statistic": "proportion",
      "profile": "frozen scrolling suite identifier",
      "valid": true,
      "evidence": "case outcomes and stitched output checks"
    }
  }
}
```

Peer reports add `product` with the key from the peer filename and use the matching platform. To score a peer's coverage, review the same feature IDs and report `pass`, `fail`, or `unsupported` for each. Supply evidence for each of those statuses. Use `skip` or `missing` for unresolved rows. Rust passes use `deterministic-fixture` evidence for their component even when the desktop feature requires a visual comparison.

| ID | Unit / statistic | Workload to freeze in profile |
| --- | --- | --- |
| `size` | bytes / total | Architecture, distribution channel and the exact boundary for included files. Use `windows-x64-expanded-portable` to match the Windows archive inventory. |
| `startup` | ms / p95 | Cold process to working capture hotkey. |
| `capture_latency` | ms / p95 | Same input gesture through the first usable visible capture feedback and output validity check. |
| `idle_ram`, `active_ram` | bytes / p95 | Memory counter, owned process tree, settled idle or specified capture/edit workload. |
| `cpu` | core_percent / mean | App-tree CPU with 100% equal to one logical core, for the same workload and sampling interval. |
| `gpu` | engine_ms_per_output_second / mean | Same validated output, hardware path and summed GPU engine time. |
| `scrolling_reliability` | failure_rate / proportion | Same supported cases and attempts, including exact output checks and expected safe refusals. |
| `ocr_latency` | ms / p95 | Same image set and language through valid text output, with the same quality floor. |
| `feature_parity` | percent / proportion | Computed from per-ID results against the same contract. |

Set `valid` true only after checking that the measured operation completed and met the workload quality floor. A report may use `supported: false` to record unsupported workloads. Missing, incompatible or unvalidated data blocks the affected comparison. The program uses exact fractions for thresholds and writes them as strings in JSON. An infinite scroll improvement applies to the observed suite when the candidate has zero failures and the reference has some. If both report zero failures, the ratio is one. A 10× ratio for feature coverage can exceed the 100% ceiling.

Use `observations` for measurements outside the release contract, such as setup download bytes or Rust microbenchmarks. Each named row has a nonnegative numeric `value`, `unit`, `statistic`, `profile`, `direction` (`lower` or `higher`), `valid` and `evidence`. Use consistent keys, profiles and environments across rounds. The live baseline files show the measurement IDs and profiles needed to reproduce the published comparisons. Runtime and macOS app comparisons require matching machines and workloads. The Apple Screenshot baseline includes a `matched_endpoint_run` with fresh PNG timings for the matching M4 rig. Windows readiness signals and the older macOS capture-only versus PNG timings remain diagnostic. Idle CPU percentages use the denominator shown in the table.

The decision requires all conformance claims to pass and scrolling to achieve at least 99% success with zero silent corruption on both platforms. Supply `--previous rust=PATH --previous windows=PATH --previous macos=PATH` to check an incumbent build. Any lost passing feature or adverse comparable metric rejects the candidate. Accepted improvements require at least one better result. Add `--require-10x` when the decision must also clear all peer ratios at 10 or more.

The six-competitor summary shows diagnostic ratios for selected package sizes and timings. Check each row's comparison basis before using the ratio. The release gate uses matched workloads and verified feature coverage.

`latest-scorecard.json` and `SCORECARD.md` record the current decision. A baseline-only run exits 0 with release qualification shown as blocked. Candidate exit codes are 0 for pass, accepted improvement or no change, 1 for rejection, 2 for invalid input and 3 for missing evidence.

## Track improvement over time

`--record-baseline` initializes `evals/hillclimb-history.jsonl` once. The published Windows build and native Mac probe seed the Windows and macOS checkpoints. For each submitted platform, subsequent runs compare the candidate to its last accepted checkpoint. They reject any lost feature pass or worsened measurement and block if a prior measurement is missing or incomparable. A platform with no submitted report keeps its checkpoint. Each evaluated round records its UTC time, proposed evidence, peer ratios and decision. The tracker advances when comparable evidence improves or the candidate adds verified coverage and no check regresses. A tied round exits successfully and keeps the incumbent.

Use `--override "reason"` when you intend to accept a known regression or change the benchmark scope. The tracker records that reason with the affected checks and replaces the checkpoint for each submitted platform. It still requires valid evidence for each submitted platform. The hill-climb decision tracks progress independently of release qualification.
