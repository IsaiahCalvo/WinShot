#!/usr/bin/env python3
"""Measure the signed local build and passively sample running competitors."""

import argparse
import ctypes
import datetime
import json
import math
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


def command(*args, timeout=45):
    run = subprocess.run(args, text=True, capture_output=True, timeout=timeout)
    if run.returncode:
        raise RuntimeError(f"{Path(args[0]).name} exited {run.returncode}: {run.stderr.strip() or run.stdout.strip()}")
    return run.stdout.strip()


def resource_snapshot(pid):
    # These fields follow the UUID in macOS RUSAGE_INFO_V0.
    data = (ctypes.c_uint64 * 64)()
    if LIBPROC.proc_pid_rusage(pid, 0, data):
        raise OSError(ctypes.get_errno(), "proc_pid_rusage")
    return data


def resources(pid):
    data = resource_snapshot(pid)
    return {
        "cpu_ns": data[2] + data[3],
        "package_idle_wakeups": data[4],
        "interrupt_wakeups": data[5],
        "pageins": data[6],
    }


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
    # DispatchTime in the app uses uptime, which excludes system sleep.
    started = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)
    command(*arguments)
    while time.clock_gettime_ns(time.CLOCK_UPTIME_RAW) - started < 10_000_000_000:
        if ready.exists():
            pid, timestamp, registered, conflicts, *phases = map(int, ready.read_text().split())
            trial = {"elapsed_ms": (timestamp - started) / 1e6, "registered_hotkeys": registered,
                     "hotkey_conflicts": conflicts}
            if phases:
                process_start, will_finish, menu_ready, *remaining = phases
                hotkeys_ready = remaining[0] if remaining else timestamp
                trial.update({"request_to_swift_entry_ms": (process_start - started) / 1e6,
                              "swift_entry_to_appkit_delegate_ms": (will_finish - process_start) / 1e6,
                              "status_item_menu_and_services_ms": (menu_ready - will_finish) / 1e6,
                              "hotkey_registration_ms": (hotkeys_ready - menu_ready) / 1e6,
                              "after_hotkey_registration_ms": (timestamp - hotkeys_ready) / 1e6})
                if len(remaining) > 1:
                    trial["menu_icon_assigned"] = bool(remaining[1])
            return pid, trial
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
        "window_create_ms": ms("window_begin" if "window_begin" in timings else "project_end", "window_created"),
        "canvas_setup_ms": ms("canvas_begin" if "canvas_begin" in timings else "window_created", "canvas_ready"),
        "window_order_ms": ms("canvas_ready", "window_ordered"),
        "window_to_image_draw_ms": ms("window_ordered", "image_drawn"),
        "app_receipt_to_image_drawn_ms": ms("received", "image_drawn"),
        "request_to_display_turn_end_ms": ms("request", "display_turn_end"),
    }


def idle_window(pid, samples, duration):
    processes = {"winshot": pid, **{name: sample[1] for name, sample in samples.items()}}
    start = time.monotonic_ns()
    before = {name: resources(process) for name, process in processes.items()}
    time.sleep(duration)
    after = {name: resources(process) for name, process in processes.items()}
    elapsed = time.monotonic_ns() - start
    result = {}
    for name in processes:
        delta = {key: after[name][key] - value for key, value in before[name].items()}
        result[name] = {"window_seconds": elapsed / 1e9, **delta,
                        "cpu_percent_one_core": 100 * delta["cpu_ns"] / elapsed}
    return result


def measure_idle(app, duration, no_hotkeys=False):
    """Launch a fresh app and sample peak footprint and CPU in back-to-back windows."""
    executable = app / "Contents/MacOS/WinShotX"
    if subprocess.run(["/usr/bin/pgrep", "-f", "^" + re.escape(str(executable))],
                      stdout=subprocess.DEVNULL).returncode == 0:
        raise RuntimeError("Quit the running WinShot app before measuring a fresh launch.")
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        pid, ready = launch(app, work / "ready", work / "editor", no_hotkeys)
        try:
            windows = []
            for label in ("initial", "settled"):
                start = time.monotonic_ns()
                before = resource_snapshot(pid)
                peak = before[9]
                while True:
                    remaining = (duration * 1e9 - (time.monotonic_ns() - start)) / 1e9
                    if remaining <= 0:
                        break
                    time.sleep(min(1, remaining))
                    peak = max(peak, resource_snapshot(pid)[9])
                end = resource_snapshot(pid)
                elapsed = time.monotonic_ns() - start
                cpu = 100 * (end[2] + end[3] - before[2] - before[3]) / elapsed
                windows.append({"window": label, "seconds": elapsed / 1e9, "cpu_percent_one_core": cpu,
                                "footprint_peak_sample_mib": max(peak, end[9]) / MIB,
                                "footprint_end_mib": end[9] / MIB})
            return {"app": str(app), "launch": ready, "idle": windows}
        finally:
            quit_benchmark(pid)


def measure_matched_capture(app, trials, output):
    """Run the release capture path and Apple's CLI against the same live desktop."""
    command("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app))
    with tempfile.TemporaryDirectory(prefix="winshot-png-", dir=output.parent) as directory:
        filesystem = command("/bin/df", "-T", "apfs", directory)
        if len(filesystem.splitlines()) < 2:
            raise RuntimeError("Matched capture trials must write to APFS.")
        macos = Path(__file__).resolve().parents[1]
        env = {**os.environ, "WINSHOT_MATCHED_CAPTURE_DIR": directory,
               "WINSHOT_MATCHED_CAPTURE_TRIALS": str(trials)}
        subprocess.run(["/usr/bin/swift", "test", "--package-path", str(macos), "-c", "release",
                        "--filter", "FastCapturePNGTests/testMatchedLiveCapturePNG"],
                       env=env, check=True, timeout=300)
        rows = json.loads((Path(directory) / "trials.json").read_text())
    capture = {}
    for width in (1920, 800):
        capture[str(width)] = {}
        for tool in ("winshot", "apple"):
            group = [row for row in rows if row["width"] == width and row["tool"] == tool]
            if [row["trial"] for row in group] != list(range(1, trials + 1)):
                raise RuntimeError(f"Incomplete {width}-pixel {tool} sample.")
            keys = ["elapsed_ms", "bytes"]
            if tool == "winshot":
                keys += ["acquire_ms", "encode_ms", "atomic_write_ms"]
            capture[str(width)][tool] = {
                key: summarize_trials([row[key] for row in group]) for key in keys
            }
    idle = measure_idle(app, 30, no_hotkeys=True)
    logical, allocated = bundle_size(app)
    return {
        "commit": command("/usr/bin/git", "-C", str(macos), "rev-parse", "HEAD"),
        "chip": command("/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"),
        "os_build": command("/usr/bin/sw_vers", "-buildVersion"),
        "capture": capture,
        "trials": rows,
        "bundle": {"logical_bytes": logical, "allocated_bytes": allocated,
                   "executable_bytes": (app / "Contents/MacOS/WinShotX").stat().st_size},
        "idle": idle,
    }


def summarize_trials(values):
    return {"median": statistics.median(values), "p95": sorted(values)[math.ceil(len(values) * .95) - 1]}


def measure(app, idle_seconds, trials, no_hotkeys, fixture, shottr_app, cleanshot_app):
    command("/usr/bin/codesign", "--verify", "--strict", str(app))
    size, allocated = bundle_size(app)
    competitors = {
        "shottr": competitor_snapshot(shottr_app, "Shottr"),
        "cleanshot": competitor_snapshot(cleanshot_app, "CleanShot X"),
    }
    screenshot = Path("/System/Applications/Utilities/Screenshot.app")
    if screenshot.is_dir():
        logical, disk = bundle_size(screenshot)
        competitors["apple_screenshot"] = ({
            "logical_bytes": logical,
            "allocated_bytes": disk,
            "source": "Installed Screenshot.app bundle only. Capture and editor workloads were not timed.",
        }, None)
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
            pid, timing = launch(app, ready, profile, no_hotkeys)
            launches.append(timing)
            try:
                if trial == trials - 1:
                    time.sleep(2)
                    initial = footprint(pid)
                    samples = {
                        name: (entry, competitor_pid, footprint(competitor_pid))
                        for name, snapshot in competitors.items() if snapshot
                        for entry, competitor_pid in [snapshot] if competitor_pid
                    }
                    first_idle = idle_window(pid, samples, idle_seconds)
                    end = footprint(pid)
                    settled_idle = idle_window(pid, samples, idle_seconds)
                    settled_memory = footprint(pid)
                    for name, (entry, competitor_pid, first) in samples.items():
                        last = footprint(competitor_pid)
                        entry.update({
                            "footprint_start": first, "footprint_end": last,
                            "idle_footprint_bytes": max(first["phys_footprint"], last["phys_footprint"]),
                            "idle_cpu_percent": first_idle[name]["cpu_percent_one_core"],
                            "settled_idle": settled_idle[name],
                            "source": "Passive observation of the running process during the same intervals",
                        })
                    editor = editor_metrics(json.loads(command(str(probe), str(pid), str(app), str(fixture), str(profile))))
                    profile.unlink(missing_ok=True)
                    reopened_editor = editor_metrics(json.loads(command(str(probe), str(pid), str(app), str(fixture), str(profile))))
            finally:
                quit_benchmark(pid)

        ready.unlink(missing_ok=True)
        profile.unlink(missing_ok=True)
        try:
            args = ["--benchmark-no-hotkeys"] if no_hotkeys else []
            cold_editor = editor_metrics(json.loads(command(str(probe), "0", str(app), str(fixture), str(profile), str(ready), *args)))
        finally:
            if ready.exists():
                quit_benchmark(int(ready.read_text().split()[0]))

    media = json.loads(command(str(binary), "--benchmark-media", timeout=90))
    memory = max(initial["phys_footprint"], end["phys_footprint"])
    cpu_percent = first_idle["winshot"]["cpu_percent_one_core"]
    video = media["videotoolbox_4k60"]
    launch_times = [trial["elapsed_ms"] for trial in launches]
    result = {
        "schema_version": 3,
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
            **first_idle["winshot"], "physical_footprint_bytes": memory,
            "physical_footprint_mib": memory / MIB, "footprint_start": initial, "footprint_end": end,
            "settled": {**settled_idle["winshot"], "footprint_end": settled_memory},
        },
        "launch": {
            "method": "Fresh processes via Launch Services, with the OS file cache left in place",
            "ready_marker": "Status item assigned, hotkeys attempted, and the launch callback reached readiness.",
            "times_ms": launch_times, "first_ms": launch_times[0], "median_ms": statistics.median(launch_times),
            "trials": launches,
        },
        "editor_open": {
            "method": "Open a project via Launch Services in a running app; measure canvas draw and observe on-screen window.",
            "fixture_bytes": fixture_bytes, **editor,
            "second_open_in_running_app": reopened_editor,
            "cold_launch_services": cold_editor,
        },
        "media": media,
        "targets_passed": {
            "allocated_bundle_under_0_95_mib": allocated < 0.95 * MIB,
            "signed_bundle_under_2_mib": max(size, allocated) < 2 * MIB,
            "menu_ready_under_100_ms": statistics.median(launch_times) < 100 and not no_hotkeys
                                       and all(t["registered_hotkeys"] and not t["hotkey_conflicts"] for t in launches),
            "idle_footprint_at_most_12_1_mib": max(memory, settled_memory["phys_footprint"]) <= 12.1 * MIB,
            "idle_cpu_at_most_0_0002_percent": max(cpu_percent, settled_idle["winshot"]["cpu_percent_one_core"]) <= 0.0002,
            "editor_receipt_to_image_drawn_under_45_ms": editor["app_receipt_to_image_drawn_ms"] < 45,
            "editor_request_to_drawn_and_onscreen_under_130_ms": editor["request_to_drawn_and_onscreen_ms"] < 130,
            "warm_editor_request_to_drawn_and_onscreen_under_45_ms": reopened_editor["request_to_drawn_and_onscreen_ms"] < 45,
            "warm_editor_receipt_to_image_drawn_under_12_ms": reopened_editor["app_receipt_to_image_drawn_ms"] < 12,
            "hardware_h264_at_least_60_5_fps": (video["hardware"] and video["throughput_fps"] >= 60.5
                                               and video["process_cpu_percent"] < 1.2 and video["dropped_frames"] == 0
                                               and video["encoder_reported_drops"] == 0),
            "vision_12_lines_under_45_ms": (media["vision_12_lines"]["warm_median_ms"] < 45
                                            and media["vision_12_lines"]["character_accuracy"] == 1),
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
            settled_cpu = settled_idle["winshot"]["cpu_percent_one_core"]
            ratios["settled_idle_cpu"] = settled_idle[name]["cpu_percent_one_core"] / settled_cpu if settled_cpu else None
        result[f"{name}_baseline"] = baseline
        result[f"{name}_to_winshot_ratio"] = ratios
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=Path(__file__).resolve().parents[1] / "dist/WinShot X.app")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--idle-seconds", type=float, default=60)
    parser.add_argument("--idle-only", action="store_true", help="Measure two idle windows with real hotkeys and quit.")
    parser.add_argument("--matched-capture-trials", type=int,
                        help="Run paired live capture trials per size and two 30-second idle windows.")
    parser.add_argument("--launch-trials", type=int, default=5)
    parser.add_argument("--no-hotkeys", action="store_true", help="Skip hotkey registration and settings for diagnostic runs.")
    parser.add_argument("--editor-fixture", type=Path, help="Use the same v1 fixture as a prior measurement.")
    parser.add_argument("--shottr-app", type=Path, default=Path("/Applications/Shottr.app"))
    parser.add_argument("--cleanshot-app", type=Path, default=Path("/Applications/CleanShot X.app"))
    args = parser.parse_args()
    if args.idle_seconds <= 0 or args.launch_trials < 1:
        parser.error("Use a positive idle interval and at least one launch trial.")
    fixture = args.editor_fixture.resolve() if args.editor_fixture else None
    args.output.parent.mkdir(parents=True, exist_ok=True)
    if args.matched_capture_trials is not None:
        if args.idle_only or args.matched_capture_trials < 1:
            parser.error("Use a positive capture trial count without --idle-only.")
        data = measure_matched_capture(args.app.resolve(), args.matched_capture_trials, args.output.resolve())
    elif args.idle_only:
        if args.no_hotkeys:
            parser.error("--idle-only measures the app with real hotkeys.")
        data = measure_idle(args.app.resolve(), args.idle_seconds)
    else:
        data = measure(args.app.resolve(), args.idle_seconds, args.launch_trials, args.no_hotkeys, fixture, args.shottr_app, args.cleanshot_app)
    encoded = json.dumps(data, indent=2) + "\n"
    args.output.write_text(encoded)
    print(encoded, end="")


if __name__ == "__main__":
    main()
