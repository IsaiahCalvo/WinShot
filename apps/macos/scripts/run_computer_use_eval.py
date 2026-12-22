#!/usr/bin/env python3
"""Compile and run the signed WinShot macOS desktop evaluation."""

import argparse
from collections import Counter
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[3]
SCRIPTS = ROOT / "apps/macos/scripts"
BASELINE = "bbbf7b399970605c6c08f2299f0b354d093b0ab5"
DEFAULT_APP = ROOT / "apps/macos/dist/WinShot X.app"
DEFAULT_REPORT = ROOT / "evals/macos-computer-use/macos-computer-use-eval.json"
DEFAULT_EVIDENCE = Path.home() / "winshot-evals/m4-computer-use"
QR = ROOT / "evals/fixtures/qr-vectors/qr-000.png"


def run(*args, check=True, **kwargs):
    return subprocess.run(
        tuple(map(str, args)), cwd=ROOT, check=check, text=True, **kwargs
    )


def output(*args):
    return run(*args, stdout=subprocess.PIPE).stdout.strip()


def inspect_app(path, declared_commit, baseline, allow_ad_hoc=False):
    info = {"path": str(path), "declared_source_commit": declared_commit}
    if not path.is_dir():
        return info, [f"No app bundle at {path}"]

    verified = run("/usr/bin/codesign", "--verify", "--deep", "--strict", path,
                   capture_output=True, check=False)
    descriptor = run("/usr/bin/codesign", "--display", "--verbose=4", path,
                     capture_output=True, check=False)
    for line in descriptor.stderr.splitlines():
        key, _, value = line.partition("=")
        if key in {"Signature", "Identifier", "Authority", "CDHash", "TeamIdentifier"}:
            info.setdefault(key, []).append(value)
    certificate = run(SCRIPTS / "signing-identity.sh", "--check-app", path,
                      capture_output=True, check=False)
    info["strict_signature_verified"] = verified.returncode == 0
    info["certificate_signature_verified"] = certificate.returncode == 0
    info["ad_hoc_signature_accepted_for_eval"] = (
        allow_ad_hoc and info.get("Signature") == ["adhoc"] and verified.returncode == 0
    )
    blockers = []
    if verified.returncode:
        blockers.append(f"Strict bundle signature verification failed: {verified.stderr.strip()}")
    if certificate.returncode and not info["ad_hoc_signature_accepted_for_eval"]:
        detail = (certificate.stderr or certificate.stdout).strip()
        blockers.append(f"App bundle did not pass the WinShot certificate-signature check: {detail}")
    if info.get("Identifier") != ["com.kalvoe.winshotx"]:
        blockers.append("Bundle identifier is not com.kalvoe.winshotx")
    if declared_commit != baseline:
        blockers.append("No signed bundle was identified as a build of the exact baseline commit")
    return info, blockers


def blocked_rows(manifest, reasons):
    detail = ". ".join(reasons)
    return [{**item, "status": "BLOCKED", "detail": detail, "evidence": []} for item in manifest]


def write_report(path, report):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as target:
        temporary = Path(target.name)
        try:
            target.write(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
            target.flush()
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def evaluate(options):
    source_commit = output("git", "rev-parse", "HEAD")
    baseline = output("git", "rev-parse", "--verify", f"{options.baseline}^{{commit}}")
    declared_commit = (output("git", "rev-parse", "--verify", f"{options.app_commit}^{{commit}}")
                       if options.app_commit else None)
    blockers = []
    if source_commit != baseline:
        # The evaluator commit itself changes HEAD. Permit later evaluator
        # commits only when the macOS app and its Rust inputs still match.
        source_diff = run("git", "diff", "--quiet", baseline, "--",
                          "apps/macos/Sources", "apps/macos/Startup", "apps/macos/Package.swift",
                          "apps/macos/Info.plist", "apps/macos/Entitlements.plist", "apps/macos/Resources",
                          "crates", "Cargo.toml", "Cargo.lock", "src/WinShot/Overlay/QuickActionsMenu.cs",
                          "src/WinShot/App.xaml.cs", check=False)
        if source_diff.returncode:
            blockers.append("Working app sources or Windows references differ from the requested baseline")
    else:
        dirty = output("git", "status", "--porcelain", "--",
                       "apps/macos/Sources", "apps/macos/Startup", "apps/macos/Package.swift",
                       "apps/macos/Info.plist", "apps/macos/Entitlements.plist", "apps/macos/Resources",
                       "crates", "Cargo.toml", "Cargo.lock", "src/WinShot/Overlay/QuickActionsMenu.cs",
                       "src/WinShot/App.xaml.cs")
        if dirty:
            blockers.append("Working app sources or Windows references contain changes")

    now = datetime.now(timezone.utc)
    evidence = options.evidence.resolve() / now.strftime("%Y%m%dT%H%M%S.%fZ")
    app = options.app.resolve()
    bundle_info, signature_blockers = inspect_app(app, declared_commit, baseline, options.allow_ad_hoc)
    blockers.extend(signature_blockers)
    app_verified = not blockers
    report = {
        "schema": 1,
        "baseline_commit": baseline,
        "checkout_head": source_commit,
        "started_utc": now.isoformat(),
        "host": platform.node(),
        "architecture": platform.machine(),
        "macos": platform.mac_ver()[0],
        "app_bundle": bundle_info,
        "evidence_root": str(evidence),
        "input": "CGEvent HID mouse and keyboard events",
        "window_evidence": "PID-owned on-screen CGWindowID mapped from AX or capture overlay",
    }
    with tempfile.TemporaryDirectory(prefix="winshot-computer-use-") as directory:
        scratch = Path(directory)
        binary = scratch / "computer-use-eval"
        build = run("swiftc", "-O", "-warnings-as-errors", SCRIPTS / "computer_use_eval.swift",
                    "-o", binary, check=False, capture_output=True)
        report["swift_build"] = {
            "command": "swiftc -O -warnings-as-errors",
            "exit_code": build.returncode,
            "diagnostics": build.stderr.strip(),
        }
        if build.returncode:
            raise RuntimeError(f"Swift compilation failed. {build.stderr.strip()}")
        manifest = json.loads(output(binary, "--list"))
        if options.cases:
            requested = set(options.cases)
            known = {item["id"] for item in manifest if item["id"] != "cleanup"}
            unknown = requested - known
            if unknown:
                raise ValueError(f"Unknown evaluation cases: {', '.join(sorted(unknown))}")
            manifest = [item for item in manifest if item["id"] in requested or item["id"] == "cleanup"]
            report["selected_cases"] = [item["id"] for item in manifest if item["id"] != "cleanup"]
        preflight = json.loads(output(binary, "--preflight"))
        report["preflight"] = preflight
        blockers.extend(preflight["blockers"])
        if blockers:
            if app_verified and preflight["consoleReady"] and preflight["accessibility"]:
                inspection = run(binary, "--inspect", app, scratch / "profiles", evidence, QR,
                                 check=False, capture_output=True)
                report["ax_only_inspection"] = (json.loads(inspection.stdout)
                                                if inspection.returncode == 0 else inspection.stderr.strip())
            rows = blocked_rows(manifest, blockers)
        else:
            execution = run(binary, "--run", app, scratch / "profiles", evidence, QR, *options.cases,
                            check=False, stdout=subprocess.PIPE)
            if execution.returncode == 2:
                blockers.append("Swift runner refused the live session. See its console diagnostics")
                rows = blocked_rows(manifest, blockers)
            elif execution.returncode != 0:
                raise RuntimeError(f"Swift runner exited {execution.returncode}")
            else:
                rows = json.loads(execution.stdout)
    report["isolated_profile_removed"] = True
    report["blockers"] = blockers
    expected_ids = [item["id"] for item in manifest]
    if len(set(expected_ids)) != len(expected_ids) or [row["id"] for row in rows] != expected_ids:
        raise RuntimeError("Run returned missing, duplicated, or misordered evaluation cases")
    tally = Counter(row["status"] for row in rows)
    report["counts"] = {state: tally[state] for state in ("PASS", "FAIL", "BLOCKED")}
    report["live_app_launched"] = isinstance(report.get("ax_only_inspection"), dict) or any(
        row["evidence"] for row in rows
    ) or any(
        row["status"] in {"PASS", "FAIL"} for row in rows if row["id"] != "cleanup"
    )
    report["results"] = rows
    report["completed_utc"] = datetime.now(timezone.utc).isoformat()
    write_report(options.report.resolve(), report)
    print(" ".join(f"{count} {state}" for state, count in report["counts"].items()))
    if blockers:
        for reason in blockers:
            print(f"BLOCKED {reason}", file=sys.stderr)
    print(options.report.resolve())
    if tally["FAIL"]:
        return 1
    return 2 if tally["BLOCKED"] else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP,
                        help="Certificate-signed WinShot X.app built from the baseline")
    parser.add_argument("--app-commit",
                        help="Build provenance from the operator or build record, required for a live run")
    parser.add_argument("--allow-ad-hoc", action="store_true",
                        help="Accept a strictly verified ad hoc test bundle. macOS permissions still apply.")
    parser.add_argument("--baseline", default=BASELINE,
                        help="Exact app source commit to evaluate (defaults to the original baseline)")
    parser.add_argument("--report", type=Path, default=DEFAULT_REPORT)
    parser.add_argument("--evidence", type=Path, default=DEFAULT_EVIDENCE)
    parser.add_argument("--case", dest="cases", action="append", default=[], metavar="ID",
                        help="Run only this case and cleanup. Repeat to select multiple cases.")
    options = parser.parse_args()
    if options.cases and options.report.resolve() == DEFAULT_REPORT:
        parser.error("Use --report for a focused run so it cannot overwrite the full report")
    return evaluate(options)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, RuntimeError, subprocess.SubprocessError, ValueError) as error:
        print(f"Evaluation runner error. {error}", file=sys.stderr)
        raise SystemExit(1)
