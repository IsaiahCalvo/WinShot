"""Record benchmark rounds and gate each candidate against the accepted evidence."""

import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
from fractions import Fraction
import json
import os
import sys

import live_measurements as live
import scorecard


HISTORY = scorecard.HERE / "hillclimb-history.jsonl"
BASELINE_PRODUCTS = {"windows": "winshot-x", "macos": "winshot-x-probe"}


@contextmanager
def locked_history(path):
    # Keep the lock across reading the incumbent and appending the decision.
    with path.open("a+", encoding="utf-8", newline="\n") as stream:
        stream.seek(0)
        if os.name == "nt":
            import msvcrt

            msvcrt.locking(stream.fileno(), msvcrt.LK_LOCK, 1)
        else:
            import fcntl

            fcntl.flock(stream, fcntl.LOCK_EX)
        try:
            yield stream
        finally:
            stream.seek(0)
            if os.name == "nt":
                msvcrt.locking(stream.fileno(), msvcrt.LK_UNLCK, 1)
            else:
                fcntl.flock(stream, fcntl.LOCK_UN)


def last_checkpoint(stream, revision):
    number = 0
    checkpoint = {}
    for number, line in enumerate(stream, 1):
        try:
            entry = json.loads(line, object_pairs_hook=scorecard.no_duplicates)
            if not line.endswith("\n") or entry["schema_version"] != 1:
                raise ValueError("incomplete entry or unsupported history schema")
            if entry["round"] != number:
                raise ValueError("incorrect round number")
            if entry["contract_revision"] != revision:
                raise ValueError("history uses a different feature contract revision")
            if entry["decision"] in ("baseline-recorded", "accepted", "accepted-with-override"):
                checkpoint = entry["checkpoint"]
                if not isinstance(checkpoint, dict) or not checkpoint:
                    raise ValueError("accepted round has no checkpoint")
        except (ValueError, KeyError, TypeError) as error:
            raise ValueError(f"history line {number}: {error}") from error
    return number + 1, checkpoint


def snapshot(report, observations):
    core = {}
    invalid = []
    for name, row in report.get("metrics", {}).items():
        measurement, error = scorecard.measurement(report, name, [])
        if error == "silent scrolling corruption":
            invalid.append(error)
        # Zero-valued resource counters matter when gating regressions even
        # though their resolution prevents a competitor ratio.
        if error == "zero measurement has no demonstrated positive resolution":
            measurement = {"value": Fraction(0), "profile": row["profile"]}
        if measurement is not None:
            unit, statistic, direction = scorecard.METRICS[name]
            core[f"metric/{name}"] = {
                "value_exact": str(measurement["value"]), "profile": measurement["profile"],
                "unit": unit, "statistic": statistic, "direction": direction,
                "evidence": row["evidence"],
            }
            if "attempts" in measurement:
                core[f"metric/{name}"]["attempts"] = measurement["attempts"]
    core.update({f"observation/{name}": row for name, row in observations.items() if row["valid"] is True})
    return {
        "version": report["version"],
        "environment": report.get("environment"),
        "sources": report["sources"],
        "passed_features": sorted(name for name, result in report.get("features", {}).items()
                                  if result["status"] == "pass"),
        "checks": core,
        "invalid_checks": invalid,
    }


def assess(checkpoint, proposed):
    regressions, missing, gains = [], [], []
    for platform, current in proposed.items():
        regressions.extend(f"{platform}: {issue}" for issue in current["invalid_checks"])
        prior = checkpoint.get(platform, {"passed_features": [], "checks": {}})
        old_passes, new_passes = set(prior["passed_features"]), set(current["passed_features"])
        regressions.extend(f"{platform} {feature}: lost passing feature" for feature in sorted(old_passes - new_passes))
        gains.extend(f"{platform} {feature}: new passing feature" for feature in sorted(new_passes - old_passes))
        before, after = prior["checks"], current["checks"]
        for name, old in before.items():
            new = after.get(name)
            check = f"{platform} {name}"
            if new is None:
                missing.append(f"{check}: validated measurement missing")
                continue
            # Match the scorecard's same-machine rule for macOS bundle sizes.
            different_mac_bundle = (platform == "macos" and old["profile"] == "macos-app-bundle-logical"
                                    and current["environment"] != prior["environment"])
            if (different_mac_bundle or not live.compatible(new, old, current["environment"], prior["environment"])
                    or old.get("attempts") != new.get("attempts")):
                missing.append(f"{check}: environment, workload or sample counts differ")
                continue
            old_value, new_value = Fraction(old["value_exact"]), Fraction(new["value_exact"])
            delta = old_value - new_value if old["direction"] == "lower" else new_value - old_value
            if delta:
                message = f"{check}: {old_value} to {new_value} {old['unit']}"
                (gains if delta > 0 else regressions).append(message)
        gains.extend(f"{platform} {name}: new validated measurement" for name in sorted(after.keys() - before.keys()))
    return {"regressions": regressions, "missing_evidence": missing, "gains": gains}


def append_round(stream, entry):
    stream.seek(0, os.SEEK_END)
    stream.write(json.dumps(entry, separators=(",", ":")) + "\n")
    stream.flush()
    os.fsync(stream.fileno())


def print_comparisons(comparisons):
    for peer, builds in comparisons.items():
        has_ratios = False
        for build, data in builds.items():
            rows = []
            for metric, row in data["metrics"].items():
                if "ratio" not in row or metric.endswith("_p95"):
                    continue
                text = f"{live.label(metric)} {row['ratio']:.2f}x"
                if "remaining_factor" in row and row["status"] != "diagnostic":
                    text += " (10x met)" if row["status"] == "pass" else f" ({row['remaining_factor']:.2f}x more to 10x)"
                else:
                    text += f" ({row['reason']})"
                rows.append(text)
            if rows:
                has_ratios = True
                print(f"{live.PRODUCT_NAMES[peer]} vs {build}: " + ", ".join(rows))
        if not has_ratios:
            print(f"{live.PRODUCT_NAMES[peer]} has no comparable measurements for a ratio.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    scorecard.input_arguments(parser)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--record-baseline", action="store_true", help="initialize history with the released Windows build and macOS probe")
    mode.add_argument("--override", metavar="REASON", help="advance despite listed regressions or unavailable comparisons")
    args = parser.parse_args()
    if args.override is not None and not args.override.strip():
        parser.error("--override requires a reason")
    if args.record_baseline and args.result:
        parser.error("--result applies to candidate rounds")
    try:
        contract = scorecard.read(args.contract)
        features = scorecard.validate_contract(contract)
        inputs = scorecard.discover_inputs(args, features, include_candidates=not args.record_baseline)
        results, _, baselines, _, _ = inputs
        score = scorecard.scorecard_data(contract, inputs, {}, False)
        revision = score["contract_revision"]
        comparisons = score["live_comparisons"]
        with locked_history(HISTORY) as stream:
            round_number, checkpoint = last_checkpoint(stream, revision)
            entry = {
                "schema_version": 1,
                "round": round_number,
                "timestamp_utc": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
                "contract_revision": revision,
                "live_comparisons": comparisons,
            }
            if args.record_baseline:
                if checkpoint:
                    print("Baseline already recorded. The accepted checkpoint is still in effect.")
                    print_comparisons(comparisons)
                    return 0
                required = (scorecard.PEERS.keys() | set(BASELINE_PRODUCTS.values())) - baselines.keys()
                if required:
                    raise ValueError(f"missing live baselines: {', '.join(sorted(required))}")
                entry.update(decision="baseline-recorded", checkpoint={
                    platform: snapshot(baselines[key], baselines[key]["observations"])
                    for platform, key in BASELINE_PRODUCTS.items()
                }, live_baselines=baselines)
            else:
                if not checkpoint:
                    raise ValueError("record the baseline before evaluating candidates")
                # Discovered builds still inform the scorecard. An explicit
                # submission only advances the named platform checkpoints.
                submitted = {result.split("=", 1)[0] for result in args.result}
                proposed = {
                    platform: snapshot(report, score["candidate_observations"][platform])
                    for platform, report in results.items() if report is not None
                    and (not submitted or platform in submitted)
                }
                findings = assess(checkpoint, proposed)
                if not proposed or any(not (row["checks"] or row["passed_features"]) for row in proposed.values()):
                    findings["missing_evidence"].append("each submitted platform needs a validated measurement or passing feature")
                    decision = "rejected" if findings["regressions"] else "blocked"
                elif findings["regressions"] or findings["missing_evidence"]:
                    decision = "accepted-with-override" if args.override else (
                        "rejected" if findings["regressions"] else "blocked")
                else:
                    decision = "accepted" if findings["gains"] else "no-change"
                entry.update(decision=decision, findings=findings, proposed=proposed)
                if decision in ("accepted", "accepted-with-override"):
                    entry["checkpoint"] = {**checkpoint, **proposed}
                    if decision == "accepted-with-override":
                        entry["override_reason"] = args.override.strip()
            append_round(stream, entry)
    except (ValueError, TypeError, KeyError, AttributeError, OSError) as error:
        parser.exit(2, f"Invalid hill-climb input: {error}\n")
    print(f"{entry['decision']}: round {entry['round']} written to {HISTORY.name}")
    for check, findings in entry.get("findings", {}).items():
        for finding in findings:
            print(f"  {check}: {finding}")
    print_comparisons(comparisons)
    return {"rejected": 1, "blocked": 3}.get(entry["decision"], 0)


if __name__ == "__main__":
    sys.exit(main())
