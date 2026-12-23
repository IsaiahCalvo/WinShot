"""Score WinShot X conformance and same-workload competitor measurements."""

import argparse
from collections import Counter
from decimal import Decimal
from fractions import Fraction
import json
from pathlib import Path
import sys
from tempfile import NamedTemporaryFile

import live_measurements as live


HERE = Path(__file__).resolve().parent
REPO = HERE.parent
CONTRACT = REPO / "contracts" / "feature-parity-evals.json"
WINDOWS_BENCH = REPO / "artifacts" / "evals" / "windows-competitors"
CANDIDATE_DIR = HERE / "candidates"
CANDIDATE_PATHS = (
    (REPO / "apps" / "windows-native" / "native-baseline.json", "windows"),
    (REPO / "crates" / "winshot-core" / "bench-results.json", "rust"),
)
PEERS = live.PEERS
METRICS = {
    "size": ("bytes", "total", "lower"),
    "startup": ("ms", "p95", "lower"),
    "capture_latency": ("ms", "p95", "lower"),
    "idle_ram": ("bytes", "p95", "lower"),
    "active_ram": ("bytes", "p95", "lower"),
    "cpu": ("core_percent", "mean", "lower"),
    "gpu": ("engine_ms_per_output_second", "mean", "lower"),
    "scrolling_reliability": ("failure_rate", "proportion", "lower"),
    "ocr_latency": ("ms", "p95", "lower"),
    "feature_parity": ("percent", "proportion", "higher"),
}
EXECUTORS = ("rust", "windows", "macos")
STATUSES = {"pass", "fail", "skip", "unsupported", "missing"}
FIXTURE = "deterministic-fixture"


def no_duplicates(entries):
    result = {}
    for key, value in entries:
        if key in result:
            raise ValueError(f"duplicate JSON key {key!r}")
        result[key] = value
    return result


def read(path):
    try:
        with path.open(encoding="utf-8-sig") as stream:
            return json.load(stream, parse_float=Decimal, object_pairs_hook=no_duplicates)
    except (ValueError, OSError) as error:
        raise ValueError(f"{path}: {error}") from error


def evidence_path(path):
    """Use portable paths for evidence inside the checkout."""
    return path.relative_to(REPO).as_posix() if path.is_relative_to(REPO) else path.as_posix()


def nonempty(value):
    return isinstance(value, str) and bool(value.strip())


def exact(value):
    if type(value) not in (int, Decimal, Fraction):
        raise ValueError(f"expected a JSON number, got {value!r}")
    if isinstance(value, Decimal) and not value.is_finite():
        raise ValueError("measurement must be finite")
    result = Fraction(value)
    if result < 0:
        raise ValueError("measurement must be nonnegative")
    return result


def count(value, name, minimum=0):
    if type(value) is not int or value < minimum:
        raise ValueError(f"{name} must be an integer >= {minimum}")
    return value


def validate_contract(contract):
    if contract.get("schema_version") != 1:
        raise ValueError("unsupported contract schema")
    features = contract["features"]
    by_id = {feature["id"]: feature for feature in features}
    if len(by_id) != len(features) or not by_id:
        raise ValueError("contract IDs must be unique and nonempty")
    for feature in features:
        if feature["eval_type"] not in {FIXTURE, "live-os-harness", "visual-golden"}:
            raise ValueError(f"invalid eval type for {feature['id']}")
    return by_id


def get_report(path, required, expected, field, features):
    if not path.exists() and not required:
        return None
    return validate_report(read(path), path, expected, field, features)


def validate_report(report, path, expected, field, features):
    if report.get("schema_version") != 1 or report.get(field) != expected:
        raise ValueError(f"{path}: expected schema_version 1 and {field} {expected!r}")
    if expected in PEERS and report.get("platform") != PEERS[expected][1]:
        raise ValueError(f"{path}: incorrect platform for {expected}")
    if not nonempty(report.get("version")):
        raise ValueError(f"{path}: version must identify the measured build")
    if (expected != "rust" or report.get("observations") or report.get("metrics")) and not nonempty(report.get("environment")):
        raise ValueError(f"{path}: environment must identify the benchmark rig")
    for key in ("features", "metrics"):
        if key in report and not isinstance(report[key], dict):
            raise ValueError(f"{path}: {key} must be an object")
    for feature_id, row in report.get("features", {}).items():
        if feature_id not in features:
            raise ValueError(f"{path}: unknown feature {feature_id}")
        if not isinstance(row, dict) or row.get("status") not in STATUSES:
            raise ValueError(f"{path}: invalid result for {feature_id}")
        if row["status"] in {"pass", "fail", "unsupported"}:
            if not nonempty(row.get("evidence")):
                raise ValueError(f"{path}: evidence required for {feature_id}")
        if field == "platform" and row["status"] == "pass":
            mode = FIXTURE if expected == "rust" else features[feature_id]["eval_type"]
            if row.get("eval_type") != mode:
                raise ValueError(f"{path}: {feature_id} requires {mode} evidence")
    unknown_metrics = set(report.get("metrics", {})) - METRICS.keys()
    if unknown_metrics:
        raise ValueError(f"{path}: unknown metrics {', '.join(sorted(unknown_metrics))}")
    if "feature_parity" in report.get("metrics", {}):
        raise ValueError(f"{path}: feature parity must come from results by feature ID")
    observations = report.get("observations", {})
    if not isinstance(observations, dict):
        raise ValueError(f"{path}: observations must be an object")
    normalized = {}
    for key, row in observations.items():
        if not nonempty(key) or not isinstance(row, dict):
            raise ValueError(f"{path}: invalid observation {key!r}")
        if not all(nonempty(row.get(field)) for field in ("unit", "statistic", "profile", "evidence")):
            raise ValueError(f"{path}: observation {key} requires unit, statistic, profile and evidence")
        if row.get("direction") not in {"lower", "higher"} or type(row.get("valid")) is not bool:
            raise ValueError(f"{path}: observation {key} requires direction and a validity flag")
        value = exact(row["value"])
        normalized[key] = {name: row[name] for name in ("unit", "statistic", "profile", "evidence", "valid", "direction")}
        normalized[key]["value_exact"] = str(value)
    report = {**report, "observations": normalized}
    return report


def feature_results(report, feature_ids):
    results = report.get("features", {}) if report else {}
    statuses = {key: results.get(key, {}).get("status", "missing") for key in feature_ids}
    totals = Counter(statuses.values())
    return {"status": "pass" if totals["pass"] == len(feature_ids) else
            "fail" if totals["fail"] or totals["unsupported"] else "blocked",
            "passed": totals["pass"], "required": len(feature_ids),
            "counts": dict(sorted(totals.items())), "outstanding": {
                key: status for key, status in statuses.items() if status != "pass"}}


def archived_packages(path):
    if not path.exists():
        return {}
    raw = read(path)
    packages = raw.get("packages", raw)
    reports = {}
    for key, product in (("our-winshot","release"), ("sharex","sharex"), ("winshotx-rival","winshotx.com")):
        if key not in packages:
            continue
        package = packages[key]
        size = package["expanded"]["bytes"]
        count(size,"expanded package bytes",1)
        if not nonempty(package.get("release")):
            raise ValueError(f"{key}: missing archive version")
        reports[product] = {"platform":"windows","version":package["release"],"metrics":{
            "size":{"unit":"bytes","statistic":"total","profile":"windows-x64-expanded-portable",
                    "value":size,"valid":True,"evidence":evidence_path(path)}}}
    return reports


def measurement(report, metric, feature_ids, is_peer=False):
    if report is None:
        return None, "report absent"
    unit, statistic, _ = METRICS[metric]
    if metric == "feature_parity":
        result = feature_results(report, feature_ids)
        if not report.get("features") or is_peer and (
            result["counts"].get("missing") or result["counts"].get("skip")
        ):
            return None, "feature coverage audit absent or incomplete"
        return {"value": Fraction(result["passed"] * 100, len(feature_ids)),
                "profile": "same-contract-feature-ids"}, None

    row = report.get("metrics", {}).get(metric)
    if row is None:
        return None, "metric absent"
    if not isinstance(row, dict):
        raise ValueError(f"{metric}: measurement must be an object")
    if row.get("supported") is False:
        return None, "workload unsupported"
    if row.get("valid") is not True:
        return None, "output validity not established"
    if not all(nonempty(row.get(key)) for key in ("profile", "evidence")):
        raise ValueError(f"{metric}: profile and evidence are required")
    if row.get("unit") != unit or row.get("statistic") != statistic:
        return None, f"expected {unit}/{statistic}"
    data = {"profile": row["profile"]}
    if metric == "scrolling_reliability":
        total = count(row["attempts"], "attempts", 1)
        successes = count(row["successes"], "successes")
        corrupt = count(row["silent_corruptions"], "silent_corruptions")
        if successes + corrupt > total:
            raise ValueError("scrolling successes plus corruptions exceed attempts")
        data.update(value=Fraction(total-successes, total), attempts=total, silent_corruptions=corrupt)
        if corrupt:
            return None, "silent scrolling corruption"
    else:
        value = exact(row["value"])
        if value == 0:
            return None, "zero measurement has no demonstrated positive resolution"
        data["value"] = value
    return data, None


def compare(metric, current, reference, feature_ids, reference_is_peer):
    left, left_reason = measurement(current, metric, feature_ids)
    right, right_reason = measurement(reference, metric, feature_ids, is_peer=reference_is_peer)
    if left is None or right is None:
        row = {"status": "blocked", "reason": "; ".join(
            description for data, reason, label in ((left,left_reason,"candidate"),(right,right_reason,"reference"))
            if data is None for description in [f"{label}: {reason}"])}
        if left is not None:
            row["candidate_exact"] = str(left["value"])
        if right is not None:
            row["reference_exact"] = str(right["value"])
        return row
    if left["profile"] != right["profile"]:
        return {"status": "blocked", "reason": "workload profiles differ"}
    requires_same_rig = metric not in {"size", "feature_parity"} or (
        metric == "size" and reference.get("platform") == "macos"
    )
    if requires_same_rig and current["environment"] != reference["environment"]:
        return {"status":"blocked", "reason":"benchmark environments differ"}
    if metric == "scrolling_reliability" and left["attempts"] != right["attempts"]:
        return {"status":"blocked", "reason":"scrolling attempt counts differ"}
    candidate, baseline = left["value"], right["value"]
    numerator, denominator = (baseline, candidate) if METRICS[metric][2] == "lower" else (candidate, baseline)
    ratio = numerator / denominator if denominator else None
    # A perfect observed result on both sides ties. A single zero yields a
    # directional zero or infinity for this finite suite, with exact counts kept.
    if numerator == denominator:
        ratio = Fraction(1)
    # Zero parity for the reference cannot demonstrate a comparable feature benefit.
    zero_parity = reference_is_peer and metric == "feature_parity" and baseline == 0 and candidate != 0
    good = not zero_parity and (ratio is None or ratio >= 10)
    result = {
        "status":"pass" if good else "blocked" if zero_parity else "fail",
        "ratio_exact":str(ratio) if ratio is not None else "infinite",
        "candidate_exact":str(candidate),
        "reference_exact":str(baseline),
        "change":"improved" if numerator > denominator else "regressed" if numerator < denominator else "tied",
        "unit":METRICS[metric][0],
        "statistic":METRICS[metric][1],
        "profile":left["profile"],
    }
    if zero_parity:
        result.update(ratio_exact=None, reason="reference verified no feature coverage")
    elif ratio:
        result["remaining_factor"] = round(float(max(Fraction(1), 10 / ratio)), 4)
    elif ratio is None:
        result["remaining_factor"] = 1
    if metric == "scrolling_reliability":
        result["attempts"] = left["attempts"]
    return result


def gate(statuses):
    if "fail" in statuses:
        return "fail"
    if "blocked" in statuses:
        return "blocked"
    return "pass"


def regression(results, previous, candidate_checks, feature_ids):
    if not previous:
        return {"status":"not-requested","improved":False,"metrics":{},"lost_features":{}}
    checked = {}
    lost = {}
    improved = False
    for platform, report in previous.items():
        current = results[platform]
        before = feature_results(report, feature_ids[platform])
        after = candidate_checks[platform]
        if not current or not report.get("features"):
            checked[platform] = {"features":{"status":"blocked","reason":"matched feature reports required"}}
        else:
            lost[platform] = sorted(set(after["outstanding"]) - set(before["outstanding"]))
            improved |= bool(set(before["outstanding"]) - set(after["outstanding"]))
            checked[platform] = {}
        if platform == "rust":
            continue
        for metric in METRICS:
            row = compare(metric, current, report, feature_ids[platform], reference_is_peer=False)
            if row.get("change") and row["status"] != "blocked":
                row["status"] = "fail" if row["change"] == "regressed" else "pass"
                improved |= row["change"] == "improved"
            checked[platform][metric] = row
    statuses = [row["status"] for rows in checked.values() for row in rows.values()]
    if any(lost.values()):
        statuses.append("fail")
    return {"status":gate(statuses),"improved":improved,"metrics":checked,"lost_features":lost}


def evaluate(contract, peers, results, previous, require_10x):
    features = validate_contract(contract)
    all_ids = sorted(features)
    required = {platform: all_ids for platform in ("windows","macos")}
    required["rust"] = [key for key in all_ids if features[key]["rust_result_required"]]
    conformance = {platform: feature_results(results[platform], required[platform]) for platform in EXECUTORS}
    quality = {}
    for platform in ("windows","macos"):
        observation, reason = measurement(results[platform], "scrolling_reliability", all_ids)
        if observation is None:
            quality[platform] = {"status":"fail" if reason=="silent scrolling corruption" else "blocked","reason":reason}
        else:
            fail_rate = observation["value"]
            quality[platform] = {"status":"pass" if fail_rate <= Fraction(1,100) else "fail",
                                 "failure_rate_exact":str(fail_rate),"attempts":observation["attempts"],
                                 "silent_corruptions":0}
    comparisons = {peer: {
        "name": name, "platform":platform, "metrics":{
            metric:compare(metric,results[platform],peers[peer],all_ids,reference_is_peer=True)
            for metric in METRICS}}
        for peer,(name,platform) in PEERS.items()}
    conformance_gate = gate([row["status"] for row in conformance.values()])
    quality_gate = gate([row["status"] for row in quality.values()])
    tenfold = gate([row["status"] for peer in comparisons.values() for row in peer["metrics"].values()])
    changes = regression(results, previous, conformance, required)
    release_gates = [conformance_gate,quality_gate]
    if previous:
        release_gates.append(changes["status"])
    if require_10x:
        release_gates.append(tenfold)
    decision = {"pass":"pass","fail":"reject","blocked":"blocked"}[gate(release_gates)]
    if decision == "pass" and previous:
        decision = "accept-improvement" if changes["improved"] else "no-change"
    return {"schema_version":1,"product":contract["product"],"contract_revision":contract["source_revision"],
            "feature_count":len(features),"require_10x":require_10x,
            "gates":{"conformance":conformance_gate,"scrolling_quality":quality_gate,
                     "no_regression":changes["status"],"tenfold":tenfold},
            "decision":decision,"conformance":conformance,"scrolling_quality":quality,
            "comparisons":comparisons,"regressions":changes,
            "versions":{"candidate":{k:r["version"] if r else None for k,r in results.items()},
                        "reference":{k:r["version"] if r else None for k,r in peers.items()},
                        "incumbent":{k:r["version"] for k,r in previous.items()}}}


def markdown(score):
    lines = ["# WinShot X scorecard", "", f"**Decision** {score['decision']}", "",
             "| Gate | Status |","| --- | --- |"]
    lines += [f"| {name.replace('_',' ')} | {status} |" for name,status in score["gates"].items()]
    lines += ["", "| Platform | Passed | Required | Status |", "| --- | ---: | ---: | --- |"]
    for name,row in score["conformance"].items():
        lines.append(f"| {name} | {row['passed']} | {row['required']} | {row['status']} |")
    lines.extend(live.executive_table(score.get("live_comparisons", {})))
    regressions = score["regressions"]
    if regressions["status"] != "not-requested":
        lines += ["","## Incumbent comparison","",
                  "| Platform | Check | Status | Details |","| --- | --- | --- | --- |"]
        for platform, rows in regressions["metrics"].items():
            for name, row in rows.items():
                detail = row.get("reason") or row.get("change", "")
                lines.append(f"| {platform} | {name.replace('_',' ')} | {row['status']} | {detail} |")
        for platform, features in regressions["lost_features"].items():
            if features:
                lines.append(f"| {platform} | Lost feature passes | fail | {', '.join(features)} |")
    lines += ["","| Reference | Platform | Metric | Exact ratio | Remaining factor | Status | Details |",
              "| --- | --- | --- | ---: | ---: | --- | --- |"]
    for peer in score["comparisons"].values():
        for metric,row in peer["metrics"].items():
            ratio = row.get("ratio_exact") or "—"
            detail = row.get("reason")
            if not detail:
                detail = f"{row['candidate_exact']} vs {row['reference_exact']} {row['unit']}"
            elif row.get("reference_exact") is not None:
                detail += f"; reference value {row['reference_exact']}"
            gap = f"{row['remaining_factor']:,.2f}×" if "remaining_factor" in row else "-"
            lines.append(f"| {peer['name']} | {peer['platform']} | {metric.replace('_',' ')} | {ratio} | {gap} | {row['status']} | {detail} |")
    if score.get("released_windows_size"):
        lines += ["", "## Published Windows portable packages", "",
                  "The released build comparison uses expanded x64 archive bytes.", "",
                  "| Release | Reference | Candidate bytes | Reference bytes | Exact ratio | 10× |",
                  "| --- | --- | ---: | ---: | ---: | --- |"]
        for peer,row in score["released_windows_size"].items():
            lines.append(f"| {row['release']} | {PEERS[peer][0]} {row['reference_release']} | "
                         f"{row['candidate_exact']} | {row['reference_exact']} | {row['ratio_exact']} | {row['status']} |")
    lines += ["","Scrolling ratios use observed failure rates. Feature parity ratios use verified coverage percentages.",
              "The 10× gate applies to the decision when the run uses `--require-10x`.", ""]
    if score.get("run_mode") == "baseline-only":
        lines += ["Baseline-only run. Release qualification requires candidate evidence.", ""]
    lines.extend(live.baseline_table(score.get("live_baselines", {})))
    candidates = {
        key: {"version": score["versions"]["candidate"][key],
              "environment": score["candidate_environments"][key], "observations": observations}
        for key, observations in score.get("candidate_observations", {}).items()
    }
    names = {"windows": "Windows", "macos": "macOS", "rust": "Rust"}
    names.update({key: report["version"] for key, report in candidates.items() if key not in names})
    lines.extend(live.observation_table(candidates, names, "Candidate measurements"))
    lines.extend(live.comparison_table(score.get("live_comparisons", {})))
    lines.append("")
    return "\n".join(lines)


def input_paths(overrides, keys, default):
    paths = {key:(default/f"{key}.json",False) for key in keys} if default else {}
    for item in overrides:
        key, sep, path = item.partition("=")
        if not sep or key not in keys or not path:
            raise ValueError(f"expected KEY=PATH with KEY from {', '.join(keys)}")
        if key in paths and paths[key][1]:
            raise ValueError(f"duplicate input for {key}")
        paths[key] = (Path(path),True)
    return paths


def input_arguments(parser):
    parser.add_argument("--contract", type=Path, default=CONTRACT)
    parser.add_argument("--baseline-dir", type=Path, default=REPO/"artifacts"/"evals"/"baselines")
    parser.add_argument("--results-dir", type=Path, default=REPO/"artifacts"/"evals"/"results")
    parser.add_argument("--windows-archive", type=Path,
                        help="Optional Windows benchmark baseline.json or raw inventory.json for package sizes")
    parser.add_argument("--baseline", action="append", default=[], metavar="PEER=PATH")
    parser.add_argument("--result", action="append", default=[], metavar="PLATFORM=PATH")


def discover_inputs(args, features, *, include_candidates=True):
    peer_paths = input_paths(args.baseline, PEERS, args.baseline_dir)
    result_paths = input_paths(args.result, EXECUTORS, args.results_dir)

    def validate_baseline(report, path, product):
        if product not in live.PRODUCT_NAMES:
            raise ValueError(f"{path}: unknown baseline product {product!r}")
        platform = PEERS[product][1] if product in PEERS else (
            "macos" if product == "winshot-x-probe" else "windows")
        if report.get("platform") != platform:
            raise ValueError(f"{path}: incorrect baseline platform for {product}")
        baseline = validate_report(report, path, product, "product", features)
        if "matched_endpoint_run" in baseline:
            run = baseline["matched_endpoint_run"]
            count(run["trials_per_workflow"], "trials_per_workflow", minimum=1)
            baseline["matched_endpoint_run"] = validate_report({
                "schema_version": 1, "product": product, "platform": platform,
                "version": baseline["version"], "environment": run["environment"],
                "observations": run["observations"],
            }, path, product, "product", features)
            baseline["matched_endpoint_run"]["trials_per_workflow"] = run["trials_per_workflow"]
        return baseline

    baseline_paths = sorted((HERE / "competitors").glob("*.json"))
    probe = HERE / "macos-native-probe.json"
    if probe.is_file():
        baseline_paths.append(probe)
    live_baselines = live.discover(baseline_paths, read, validate_baseline, lambda row: row.get("product"))
    peers = {}
    for key, (path, required) in peer_paths.items():
        report = get_report(path, required, key, "product", features)
        if report is not None:
            baseline = live_baselines.get(key, {})
            if report["version"] == baseline.get("version") and report["environment"] == baseline.get("environment"):
                report["observations"] = {**baseline["observations"], **report["observations"]}
            live_baselines[key] = {**report, "sources": [evidence_path(path)]}
        peers[key] = live_baselines.get(key)

    results = {key: None for key in EXECUTORS}
    if include_candidates:
        results = discover_candidates(result_paths, features)

    archive_path = args.windows_archive
    if archive_path is None:
        archive_path = WINDOWS_BENCH / "baseline.json"
        if not archive_path.exists():
            archive_path = WINDOWS_BENCH / "inventory.json"
    elif not archive_path.is_file():
        raise ValueError(f"{archive_path}: Windows archive input does not exist")
    archive = archived_packages(archive_path)
    for peer in PEERS:
        if peers[peer] is None:
            peers[peer] = archive.get(peer)
    return results, peers, live_baselines, archive, archive_path


def windows_native_candidate(raw, path):
    """Translate process and hidden-tray benchmarks into candidate observations."""
    build, startup, idle = (raw[key] for key in ("build", "startup", "idle"))
    machine, windows = raw["machine"], raw["windows"]
    gpu = ", ".join(raw.get("gpu", []))
    environment = " | ".join(filter(None, (
        machine["Model"], f"Windows {windows['version']} {windows['build']}", gpu, "hidden native tray"
    )))
    version = f"Native {build['runtime']}/{build['optimize']} ({raw['timestamp_utc']})"
    observations = {}
    for name, value, unit, statistic, profile, field in (
        ("executable_size", build["bytes"], "bytes", "total", "windows-native-executable-logical", "build/bytes"),
        ("ready", startup["ready"]["median_ms"], "ms", "median", "windows-native-hidden-tray-and-hotkeys", "startup/ready/median_ms"),
        ("ready_p95", startup["ready"]["p95_ms"], "ms", "p95", "windows-native-hidden-tray-and-hotkeys", "startup/ready/p95_ms"),
        ("idle_private", idle["private_bytes"], "bytes", "sample", "windows-native-hidden-tray-private-10s", "idle/private_bytes"),
        ("idle_working_set", idle["working_set_bytes"], "bytes", "sample", "windows-native-hidden-tray-working-set-10s", "idle/working_set_bytes"),
        ("native_idle_cpu", idle["cpu_percent_of_one_core"], "core_percent", "mean",
         "windows-native-hidden-tray-cpu-10s", "idle/cpu_percent_of_one_core"),
    ):
        observations[name] = {"value": value, "unit": unit, "statistic": statistic, "profile": profile,
                              "direction": "lower", "valid": True, "evidence": f"{evidence_path(path)}#/{field}"}
    return {
        "schema_version": 1, "platform": "windows", "version": version, "environment": environment,
        "observations": observations,
    }


def discover_candidates(result_paths, features):
    explicit = {key for key, (_, required) in result_paths.items() if required}
    known = {path: platform for path, platform in CANDIDATE_PATHS}
    paths = [path for path, platform in CANDIDATE_PATHS if path.exists() and platform not in explicit]
    paths.extend(sorted(CANDIDATE_DIR.glob("*.json")))

    benchmark_defaults = {}

    def candidate_documents(path):
        document = read(path)
        if isinstance(document, dict) and not {"schema_version", "reports"} & document.keys():
            native_fields = {"build", "startup", "idle", "machine", "windows", "timestamp_utc"}
            if native_fields <= document.keys():
                if known.get(path, "windows") != "windows":
                    raise ValueError(f"{path}: Windows native benchmark at a non-Windows path")
                if "windows" not in explicit:
                    if "windows" in benchmark_defaults:
                        raise ValueError(f"{path}: multiple raw Windows benchmarks; select a schema 1 report with --result")
                    benchmark_defaults["windows"] = (path, document)
                return []
            if path in known and not {"features", "metrics", "observations", "version"} & document.keys():
                return []
        reports = []
        for row in live.payloads(document):
            platform = row.get("platform", known.get(path))
            if not isinstance(platform, str) or platform not in EXECUTORS:
                raise ValueError(f"{path}: expected platform among {', '.join(EXECUTORS)}")
            if path in known and platform != known[path]:
                raise ValueError(f"{path}: expected {known[path]} platform")
            if row.get("historical"):
                continue
            if platform in explicit and (
                not row.get("comparison_track") or path.resolve() == result_paths[platform][0].resolve()
            ):
                continue
            reports.append({**row, "platform": platform})
        return reports

    results = {}
    for path in paths:
        for row in candidate_documents(path):
            platform = row["platform"]
            report = validate_report(row, path, platform, "platform", features)
            report["sources"] = [evidence_path(path)]
            track = report.get("comparison_track", platform)
            if "comparison_track" in report and (
                not nonempty(track) or track in EXECUTORS or report.get("features") or report.get("metrics")
            ):
                raise ValueError(f"{path}: comparison track requires a separate name and observations only")
            if track in results:
                report = live.merge_candidate(results[track], report)
            results[track] = report
    for key, (path, required) in result_paths.items():
        if key not in results:
            results[key] = get_report(path, required, key, "platform", features)
            if results[key] is not None:
                results[key]["sources"] = [evidence_path(path)]
        if results[key] is None and key in benchmark_defaults:
            raw_path, raw = benchmark_defaults[key]
            normalized = windows_native_candidate(raw, raw_path)
            results[key] = validate_report(normalized, raw_path, key, "platform", features)
            results[key]["sources"] = [evidence_path(raw_path)]

    return results


def scorecard_data(contract, inputs, previous, require_10x):
    results, peers, baselines, archive, archive_path = inputs
    score = evaluate(contract, peers, results, previous, require_10x)
    if "release" in archive:
        released = archive["release"]
        score["released_windows_size"] = {
            peer: {**compare("size", released, row, [], True), "release": released["version"],
                   "reference_release": row["version"], "evidence": evidence_path(archive_path)}
            for peer, row in archive.items() if peer in PEERS
        }
    elif "winshot-x" in baselines:
        released = baselines["winshot-x"]
        score["released_windows_size"] = {
            peer: {**compare("size", released, baselines[peer], [], True),
                   "release": released["version"], "reference_release": baselines[peer]["version"],
                   "evidence": released["sources"][0]}
            for peer in ("sharex", "winshotx.com") if peer in baselines
        }
    candidates = {}
    for key, report in results.items():
        if report is None:
            continue
        observations = dict(report["observations"])
        size, _ = measurement(report, "size", [])
        if size and "expanded_size" not in observations and size["profile"] in {
            "windows-x64-expanded-portable", "macos-app-bundle-logical"
        }:
            observations["expanded_size"] = {
                **report["metrics"]["size"], "direction": "lower", "value_exact": str(size["value"])
            }
            del observations["expanded_size"]["value"]
        candidates[key] = {**report, "observations": observations}
    score.update(live_baselines=baselines, live_comparisons=live.reference_comparisons(baselines, candidates),
                 candidate_sources={key: report["sources"] for key, report in candidates.items()},
                 candidate_environments={key: report.get("environment") for key, report in candidates.items()},
                 candidate_observations={key: report["observations"] for key, report in candidates.items()})
    return score


def write_output(path, content):
    with NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            stream.write(content.encode("utf-8"))
            stream.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def write_scorecard(score, out_dir=HERE):
    out_dir.mkdir(parents=True, exist_ok=True)
    write_output(out_dir / "latest-scorecard.json", json.dumps(score, indent=2, default=str) + "\n")
    write_output(out_dir / "SCORECARD.md", markdown(score))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    input_arguments(parser)
    parser.add_argument("--out-dir", type=Path, default=HERE, help="Directory for generated scorecard files")
    parser.add_argument("--previous", action="append", default=[], metavar="PLATFORM=PATH")
    parser.add_argument("--require-10x", action="store_true")
    args = parser.parse_args()
    try:
        contract = read(args.contract)
        features = validate_contract(contract)
        previous_paths = input_paths(args.previous, EXECUTORS, None)
        if previous_paths and set(previous_paths) != set(EXECUTORS):
            raise ValueError("--previous requires rust, windows and macos together")
        previous = {k:get_report(*value,k,"platform",features) for k,value in previous_paths.items()}
        inputs = discover_inputs(args, features)
        score = scorecard_data(contract, inputs, previous, args.require_10x)
        baseline_only = (bool(inputs[2]) and not any(inputs[0].values()) and not previous and not args.require_10x)
        score["run_mode"] = "baseline-only" if baseline_only else "candidate"
        write_scorecard(score, args.out_dir)
    except (ValueError, TypeError, KeyError, AttributeError, OSError) as error:
        parser.exit(2, f"Invalid scorecard input: {error}\n")
    print(f"{score['decision']}: {score['feature_count']} features; wrote latest-scorecard.json and SCORECARD.md")
    if baseline_only:
        return 0
    return {"reject":1,"blocked":3}.get(score["decision"],0)


if __name__ == "__main__":
    sys.exit(main())
