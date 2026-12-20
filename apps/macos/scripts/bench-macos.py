#!/usr/bin/env python3
"""Measure a local signed app without recording the desktop or probing other apps."""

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
CLEANSHOT = {
    "version": "5.0.4",
    "logical_bytes": 76_937_596,
    "allocated_bytes": 77_340_672,
    "idle_footprint_bytes": 212_747_752,
    "idle_cpu_percent": 0.03332956632850922,
    "source": "Prior passive measurement on this MacBook Pro",
}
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


def launch(app, ready, no_hotkeys):
    ready.unlink(missing_ok=True)
    arguments = ["/usr/bin/open", "-g", "-n", str(app), "--args", "--ready-file", str(ready)]
    if no_hotkeys:
        arguments.append("--benchmark-no-hotkeys")
    started = time.monotonic_ns()
    command(*arguments)
    while time.monotonic_ns() - started < 10_000_000_000:
        if ready.exists():
            pid, timestamp = map(int, ready.read_text().split())
            return pid, (timestamp - started) / 1e6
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


def shottr_snapshot(app):
    if not app.is_dir():
        return None
    size, allocated = bundle_size(app)
    result = {
        "version": command("/usr/libexec/PlistBuddy", "-c", "Print CFBundleShortVersionString",
                           str(app / "Contents/Info.plist")),
        "logical_bytes": size,
        "allocated_bytes": allocated,
    }
    executable = str(app / "Contents/MacOS/Shottr")
    matches = subprocess.run(["/usr/bin/pgrep", "-xf", executable], text=True, capture_output=True)
    if matches.returncode == 0 and len(matches.stdout.split()) == 1:
        return result, int(matches.stdout)
    return result, None


def measure(app, idle_seconds, trials, no_hotkeys, fixture, shottr_app):
    command("/usr/bin/codesign", "--verify", "--strict", str(app))
    size, allocated = bundle_size(app)
    shottr = shottr_snapshot(shottr_app)
    binary = app / "Contents/MacOS/WinShotX"
    launches = []
    with tempfile.TemporaryDirectory(prefix="winshot-bench-") as scratch:
        scratch = Path(scratch)
        ready = scratch / "menu-ready.txt"
        probe = scratch / "editor-open"
        command("/usr/bin/swiftc", "-O", str(Path(__file__).with_name("measure-editor-open.swift")), "-o", str(probe))
        if fixture is None:
            fixture = scratch / "Synthetic.winshot"
            command(str(binary), "--benchmark-project", str(fixture))
        fixture_bytes = fixture.stat().st_size
        for trial in range(trials):
            pid, elapsed = launch(app, ready, no_hotkeys)
            launches.append(elapsed)
            try:
                if trial == trials - 1:
                    time.sleep(2)
                    initial = footprint(pid)
                    if shottr and shottr[1]:
                        try:
                            shottr_start = footprint(shottr[1])
                            shottr_cpu = cpu_ns(shottr[1])
                        except (OSError, subprocess.SubprocessError):
                            shottr_start = None
                    else:
                        shottr_start = None
                    start = time.monotonic_ns()
                    cpu_before = cpu_ns(pid)
                    time.sleep(idle_seconds)
                    elapsed_ns = time.monotonic_ns() - start
                    cpu_after = cpu_ns(pid)
                    if shottr_start:
                        try:
                            shottr_cpu_after = cpu_ns(shottr[1])
                            shottr_end = footprint(shottr[1])
                            shottr[0].update({
                                "footprint_start": shottr_start, "footprint_end": shottr_end,
                                "idle_footprint_bytes": max(shottr_start["phys_footprint"], shottr_end["phys_footprint"]),
                                "idle_cpu_percent": 100 * (shottr_cpu_after - shottr_cpu) / elapsed_ns,
                                "source": "Passive observation of the already running process during the same interval",
                            })
                        except (OSError, subprocess.SubprocessError):
                            pass
                    end = footprint(pid)
                    project_open = float(command(str(probe), str(pid), str(app), str(fixture)))
            finally:
                quit_benchmark(pid)

    media = json.loads(command(str(binary), "--benchmark-media"))
    memory = max(initial["phys_footprint"], end["phys_footprint"])
    cpu_percent = 100 * (cpu_after - cpu_before) / elapsed_ns
    video = media["videotoolbox_4k60"]
    result = {
        "schema_version": 1,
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
            "ready_marker": "Status item and its menu are assigned. The full menu is built on first use. Hotkey registration follows.",
            "times_ms": launches, "first_ms": launches[0], "median_ms": statistics.median(launches),
        },
        "editor_open": {
            "method": "Open synthetic v1 project via Launch Services in a running app and detect on-screen editor window",
            "fixture_bytes": fixture_bytes,
            "time_ms": project_open,
        },
        "media": media,
        "cleanshot_baseline": CLEANSHOT,
        "cleanshot_to_winshot_ratio": {
            "logical_bundle_bytes": CLEANSHOT["logical_bytes"] / size,
            "allocated_bundle_bytes": CLEANSHOT["allocated_bytes"] / allocated,
            "idle_physical_footprint": CLEANSHOT["idle_footprint_bytes"] / memory,
            "idle_cpu": CLEANSHOT["idle_cpu_percent"] / cpu_percent if cpu_percent else None,
        },
        "targets_passed": {
            "bundle_under_5_mib": size < 5 * MIB,
            "bundle_under_2_5_mib": size < 2.5 * MIB,
            "idle_footprint_under_18_mib": memory < 18 * MIB,
            "idle_cpu_under_0_01_percent": cpu_percent < 0.01,
            "first_launch_under_120_ms": launches[0] < 120,
            "allocated_bundle_under_1_5_mib": allocated < 1.5 * MIB,
            "menu_launch_median_under_95_ms": statistics.median(launches) < 95,
            "idle_footprint_under_8_5_mib": memory < 8.5 * MIB,
            "idle_footprint_under_5_8_mib": memory < 5.8 * MIB,
            "editor_open_under_75_ms": project_open < 75,
            "hardware_h264_4k60": (video["hardware"] and video["throughput_fps"] >= 60
                                    and video["process_cpu_percent"] < 1.8 and video["dropped_frames"] == 0),
            "vision_12_lines_under_80_ms": media["vision_12_lines"]["warm_median_ms"] < 80,
        },
    }
    if shottr:
        baseline, _ = shottr
        ratios = {"logical_bundle_bytes": baseline["logical_bytes"] / size,
                  "allocated_bundle_bytes": baseline["allocated_bytes"] / allocated}
        if "idle_footprint_bytes" in baseline:
            ratios["idle_physical_footprint"] = baseline["idle_footprint_bytes"] / memory
        if cpu_percent and "idle_cpu_percent" in baseline:
            ratios["idle_cpu"] = baseline["idle_cpu_percent"] / cpu_percent
        result["shottr_baseline"] = baseline
        result["shottr_to_winshot_ratio"] = ratios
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
    args = parser.parse_args()
    if args.idle_seconds <= 0 or args.launch_trials < 1:
        parser.error("Use a positive idle interval and at least one launch trial.")
    fixture = args.editor_fixture.resolve() if args.editor_fixture else None
    data = measure(args.app.resolve(), args.idle_seconds, args.launch_trials, args.no_hotkeys, fixture, args.shottr_app)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    encoded = json.dumps(data, indent=2) + "\n"
    args.output.write_text(encoded)
    print(encoded, end="")


if __name__ == "__main__":
    main()
