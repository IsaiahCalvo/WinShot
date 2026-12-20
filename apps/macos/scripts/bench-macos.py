#!/usr/bin/env python3
"""Measure the signed local build and passively sample running competitors."""

import argparse
import ctypes
import datetime
import json
import os
from pathlib import Path
import re
import signal
import statistics
import subprocess
import tempfile
import time

MIB = 2**20
LIBPROC = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
LIBPROC.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
LIBPROC.proc_pid_rusage.restype = ctypes.c_int


def command(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT, timeout=45).strip()


def cpu_ns(pid):
    # RUSAGE_INFO_V0 begins with UUID bytes, user nanoseconds and system nanoseconds.
    data = (ctypes.c_uint64 * 64)()
    if LIBPROC.proc_pid_rusage(pid, 0, data):
        raise OSError(ctypes.get_errno(), "proc_pid_rusage")
    return data[2] + data[3]


def footprint(pid):
    output = command("/usr/bin/footprint", "-f", "bytes", "--noCategories", "--pid", str(pid))
    keys = ("phys_footprint", "phys_footprint_peak")
    result = {}
    for key in keys:
        match = re.search(rf"^\s*{key}:\s*([\d,]+) B\b", output, flags=re.MULTILINE)
        if match is None:
            raise RuntimeError(f"footprint did not report {key}\n{output}")
        result[key] = int(match.group(1).replace(",", ""))
    return result


def launch(app, ready, profile, no_hotkeys):
    ready.unlink(missing_ok=True)
    arguments = ["/usr/bin/open", "-g", "-n", str(app), "--args", "--ready-file", str(ready), "--editor-profile", str(profile)]
    if no_hotkeys:
        arguments.append("--benchmark-no-hotkeys")
    started = time.monotonic_ns()
    command(*arguments)
    while time.monotonic_ns() - started < 10_000_000_000:
        if ready.exists():
            pid, timestamp, registered, conflicts = map(int, ready.read_text().split())
            return pid, (timestamp - started) / 1e6, registered, conflicts
        time.sleep(0.01)
    raise RuntimeError("App did not report menu-bar readiness within 10 seconds.")


def quit_benchmark(pid):
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    deadline = time.monotonic() + 2
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return
        time.sleep(0.025)
    raise RuntimeError(f"Benchmark process {pid} did not exit.")


def bundle_size(app):
    files = [p for p in app.rglob("*") if p.is_file() and not p.is_symlink()]
    size = sum(p.stat().st_size for p in files)
    allocated = int(command("/usr/bin/du", "-sk", str(app)).split()[0]) * 1024
    return size, allocated


def competitor_snapshot(app, binary):
    if not app.is_dir():
        return None
    size, allocated = bundle_size(app)
    result = {
        "version": command("/usr/libexec/PlistBuddy", "-c", "Print CFBundleShortVersionString",
                           str(app / "Contents/Info.plist")),
        "logical_bytes": size,
        "allocated_bytes": allocated,
    }
    executable = str(app / "Contents/MacOS" / binary)
    matches = subprocess.run(["/usr/bin/pgrep", "-xf", executable], text=True, capture_output=True)
    if matches.returncode == 0 and len(matches.stdout.split()) == 1:
        return result, int(matches.stdout)
    return result, None


def editor_metrics(timings):
    def ms(start, end):
        return (timings[end] - timings[start]) / 1e6

    return {
        "time_ms": ms("request", "onscreen"),
        "request_to_image_drawn_ms": ms("request", "image_drawn"),
        "request_to_drawn_and_onscreen_ms": max(ms("request", "image_drawn"), ms("request", "onscreen")),
        "request_to_app_ms": ms("request", "received"),
        "feature_load_ms": ms("received", "features_loaded"),
        "zip_parse_and_inflate_ms": ms("zip_begin", "zip_end"),
        "image_decode_ms": ms("zip_end", "image_end"),
        "annotation_parse_ms": ms("image_end", "project_end"),
        "toolbar_build_ms": ms("toolbar_begin", "toolbar_end"),
        "window_create_ms": ms("project_end", "window_created"),
        "canvas_setup_ms": ms("window_created", "canvas_ready"),
        "window_order_ms": ms("canvas_ready", "window_ordered"),
        "window_to_image_draw_ms": ms("window_ordered", "image_drawn"),
        "app_receipt_to_image_drawn_ms": ms("received", "image_drawn"),
        "request_to_display_turn_end_ms": ms("request", "display_turn_end"),
    }


def measure(app, idle_seconds, trials, no_hotkeys, fixture, shottr_app, cleanshot_app):
    command("/usr/bin/codesign", "--verify", "--strict", str(app))
    size, allocated = bundle_size(app)
    competitors = {
        "shottr": competitor_snapshot(shottr_app, "Shottr"),
        "cleanshot": competitor_snapshot(cleanshot_app, "CleanShot X"),
    }
    binary = app / "Contents/MacOS/WinShotX"
    launches = []
    with tempfile.TemporaryDirectory(prefix="winshot-bench-") as scratch:
        scratch = Path(scratch)
        ready = scratch / "menu-ready.txt"
        profile = scratch / "editor-profile.json"
        probe = scratch / "editor-open"
        command("/usr/bin/swiftc", "-O", str(Path(__file__).with_name("measure-editor-open.swift")), "-o", str(probe))
        if fixture is None:
            fixture = scratch / "Synthetic.winshot"
            command(str(binary), "--benchmark-project", str(fixture))
        fixture_bytes = fixture.stat().st_size
        for trial in range(trials):
            pid, elapsed, registered, conflicts = launch(app, ready, profile, no_hotkeys)
            launches.append({"elapsed_ms": elapsed, "registered_hotkeys": registered, "hotkey_conflicts": conflicts})
            try:
                if trial == trials - 1:
                    time.sleep(2)
                    initial = footprint(pid)
                    samples = {
                        name: (entry, competitor_pid, footprint(competitor_pid))
                        for name, snapshot in competitors.items() if snapshot
                        for entry, competitor_pid in [snapshot] if competitor_pid
                    }
                    competitor_start = {name: cpu_ns(sample[1]) for name, sample in samples.items()}
                    start = time.monotonic_ns()
                    cpu_before = cpu_ns(pid)
                    time.sleep(idle_seconds)
                    cpu_after = cpu_ns(pid)
                    elapsed_ns = time.monotonic_ns() - start
                    competitor_end = {name: cpu_ns(sample[1]) for name, sample in samples.items()}
                    for name, (entry, competitor_pid, first) in samples.items():
                        last = footprint(competitor_pid)
                        entry.update({
                            "footprint_start": first, "footprint_end": last,
                            "idle_footprint_bytes": max(first["phys_footprint"], last["phys_footprint"]),
                            "idle_cpu_percent": 100 * (competitor_end[name] - competitor_start[name]) / elapsed_ns,
                            "source": "Passive observation of the already running process during the same interval",
                        })
                    end = footprint(pid)
                    editor = editor_metrics(json.loads(command(str(probe), str(pid), str(app), str(fixture), str(profile))))
            finally:
                quit_benchmark(pid)

    media = json.loads(command(str(binary), "--benchmark-media"))
    memory = max(initial["phys_footprint"], end["phys_footprint"])
    cpu_percent = 100 * (cpu_after - cpu_before) / elapsed_ns
    video = media["videotoolbox_4k60"]
    launch_times = [trial["elapsed_ms"] for trial in launches]
    result = {
        "schema_version": 2,
        "measured_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "chip": command("/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"),
        "macos": command("/usr/bin/sw_vers", "-productVersion"),
        "global_hotkeys_disabled": no_hotkeys,
        "screens_recorded": 0,
        "bundle": {
            "logical_bytes": size, "logical_mib": size / MIB,
            "allocated_bytes": allocated, "allocated_mib": allocated / MIB,
        },
        "idle": {
            "window_seconds": elapsed_ns / 1e9, "physical_footprint_bytes": memory,
            "physical_footprint_mib": memory / MIB, "footprint_start": initial, "footprint_end": end,
            "cpu_ns": cpu_after - cpu_before, "cpu_percent_one_core": cpu_percent,
        },
        "launch": {
            "method": "Fresh processes via Launch Services, with the OS file cache left in place",
            "ready_marker": "Status item and initial menu assigned; global hotkey registrations attempted.",
            "times_ms": launch_times, "first_ms": launch_times[0], "median_ms": statistics.median(launch_times),
            "trials": launches,
        },
        "editor_open": {
            "method": "Open a project via Launch Services in a running app; measure canvas draw and observe on-screen window.",
            "fixture_bytes": fixture_bytes, **editor,
        },
        "media": media,
        "targets_passed": {
            "allocated_bundle_under_1_2_mib": allocated < 1.2 * MIB,
            "menu_ready_under_100_ms": statistics.median(launch_times) < 100 and not no_hotkeys
                                       and all(t["registered_hotkeys"] and not t["hotkey_conflicts"] for t in launches),
            "idle_footprint_at_most_11_5_mib": memory <= 11.5 * MIB,
            "idle_footprint_under_9_mib": memory < 9 * MIB,
            "idle_cpu_at_most_0_00015_percent": cpu_percent <= 0.00015,
            "editor_drawn_and_onscreen_under_65_ms": editor["request_to_drawn_and_onscreen_ms"] < 65,
            "hardware_h264_at_least_62_fps": (video["hardware"] and video["throughput_fps"] >= 62
                                              and video["process_cpu_percent"] < 1.3 and video["dropped_frames"] == 0),
            "vision_12_lines_under_80_ms": media["vision_12_lines"]["warm_median_ms"] < 80,
        },
    }
    for name, snapshot in competitors.items():
        if not snapshot:
            continue
        baseline, _ = snapshot
        ratios = {"logical_bundle_bytes": baseline["logical_bytes"] / size,
                  "allocated_bundle_bytes": baseline["allocated_bytes"] / allocated}
        if "idle_footprint_bytes" in baseline:
            ratios["idle_physical_footprint"] = baseline["idle_footprint_bytes"] / memory
        if "idle_cpu_percent" in baseline:
            ratios["idle_cpu"] = baseline["idle_cpu_percent"] / cpu_percent if cpu_percent else None
        result[f"{name}_baseline"] = baseline
        result[f"{name}_to_winshot_ratio"] = ratios
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=Path(__file__).resolve().parents[1] / "dist/WinShot X.app")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--idle-seconds", type=float, default=60)
    parser.add_argument("--launch-trials", type=int, default=5)
    parser.add_argument("--no-hotkeys", action="store_true", help="Skip hotkey registration and settings for diagnostic runs.")
    parser.add_argument("--editor-fixture", type=Path, help="Use the same v1 fixture as a prior measurement.")
    parser.add_argument("--shottr-app", type=Path, default=Path("/Applications/Shottr.app"))
    parser.add_argument("--cleanshot-app", type=Path, default=Path("/Applications/CleanShot X.app"))
    args = parser.parse_args()
    if args.idle_seconds <= 0 or args.launch_trials < 1:
        parser.error("Use a positive idle interval and at least one launch trial.")
    fixture = args.editor_fixture.resolve() if args.editor_fixture else None
    data = measure(args.app.resolve(), args.idle_seconds, args.launch_trials, args.no_hotkeys, fixture, args.shottr_app, args.cleanshot_app)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    encoded = json.dumps(data, indent=2) + "\n"
    args.output.write_text(encoded)
    print(encoded, end="")


if __name__ == "__main__":
    main()
