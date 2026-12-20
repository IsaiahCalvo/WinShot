"""Discovery and presentation for live measurements alongside the parity contract."""

from fractions import Fraction


PEERS = {
    "sharex": ("ShareX", "windows"),
    "winshotx.com": ("winshotx.com", "windows"),
    "windows-snipping-tool": ("Windows Snipping Tool", "windows"),
    "shottr": ("Shottr", "macos"),
    "cleanshot-x": ("CleanShot X", "macos"),
    "macos-apple-screenshot": ("Apple Screenshot", "macos"),
}
PRODUCT_NAMES = {
    "winshot-x": "WinShot X",
    **{key: name for key, (name, _) in PEERS.items()},
    "winshot-x-probe": "WinShot X native probe",
}
METRIC_LABELS = {
    "portable_zip": "Portable ZIP",
    "setup_download": "Setup download",
    "dmg_download": "DMG download",
    "expanded_size": "Expanded ZIP / logical app bundle",
    "allocated_size": "Allocated app bundle",
    "executable_size": "Executable",
    "idle_private": "Idle private RAM",
    "idle_working_set": "Idle working set",
    "idle_footprint": "Idle physical footprint",
    "idle_cpu": "Idle CPU",
    "ready": "Reported readiness",
    "process_registration": "Process registration",
    "editor_footprint": "1080p PNG editor peak footprint",
    "lifetime_peak_footprint": "Lifetime peak physical footprint",
    "launch_to_pid": "Launch request to PID",
    "launchservices_checkin": "LaunchServices check-in",
    "capture_median": "Warm 1080p capture median",
    "capture_p95": "Warm 1080p capture p95",
    "ocr_median": "Offline 1080p OCR median",
    "ocr_p95": "Offline 1080p OCR p95",
    "ocr_lines": "OCR lines recognized",
    "h264_frames": "4K60 H.264 hardware encode frames",
    "h264_drops": "4K60 H.264 dropped frames",
    "h264_burst_fps": "4K60 H.264 burst throughput",
    "h264_burst_cpu": "4K60 H.264 burst CPU",
    "h264_paced_fps": "4K60 H.264 paced throughput",
    "h264_paced_cpu": "4K60 H.264 paced CPU",
    "main_package_size": "Main package expanded size",
    "shared_framework_size": "Shared frameworks expanded size",
    "resource_split_size": "Resource splits expanded size",
    "home_private": "Open home private RAM",
    "home_working_set": "Open home working set",
    "home_shared_gpu": "Open home shared GPU memory",
    "rectangle_overlay_ready": "Live rectangle overlay readiness",
    "screenshot_app_size": "Screenshot.app logical size",
    "screencapture_size": "screencapture logical size",
    "screencaptureui_app_size": "screencaptureui.app logical size",
    "preview_app_size": "Preview.app logical size",
    "full_1080p_png_median": "1080p full-display PNG median",
    "full_1080p_png_p95": "1080p full-display PNG p95",
    "region_800x600_png_median": "800×600 region PNG median",
    "region_800x600_png_p95": "800×600 region PNG p95",
    "winshot_editor_first_visible": "First .winshot editor on screen",
    "winshot_editor_warm_visible": "Warm .winshot editor on screen",
    "ocr_12_line_latency": "12-line OCR latency",
    "ocr_12_line_accuracy": "12-line OCR accuracy",
    "h264_4k_encode_fps": "4K H.264 encode throughput",
    "h264_4k_encode_cpu": "4K H.264 encode CPU",
    "h264_4k_encode_drops": "4K H.264 encode dropped frames",
    "xctests_passed": "XCTests passed",
    "xctests_total": "XCTests total",
    "executable_size_rust_linked": "Rust-linked executable",
    "ready_rust_linked": "Rust-linked readiness",
    "ready_p95_rust_linked": "Rust-linked readiness p95",
    "dxgi_reopen_first_frame": "DXGI first frame after reopening duplication",
    "dcomp_hidden_commit": "Hidden DirectComposition commit",
    "d2d_render_fence": "Direct2D render and pixel fence per frame",
    "h264_aac_4k_fps": "4K60 H.264 and AAC throughput including finalize",
    "h264_aac_4k_fps_rust_linked": "Rust-linked 4K60 H.264 and AAC throughput including finalize",
    "fresh_full_1080p_median": "Fresh 1080p full-display capture",
    "direct_region_800x600_pooled": "Direct 800×600 region capture, pooled",
    "direct_region_800x600_best_batch": "Direct 800×600 region capture, fastest batch",
}

# These comparisons use different measurement boundaries and stay outside the gates.
DIAGNOSTICS = {
    "sharex": ("windows", {
        "executable_size_rust_linked": ("expanded_size", "Rust-linked EXE versus expanded portable package"),
        "ready": ("ready", "Standalone tray and hotkeys versus ShareX startup log"),
    }),
    "winshotx.com": ("windows", {
        "executable_size_rust_linked": ("expanded_size", "Rust-linked EXE versus expanded portable package"),
    }),
    "windows-snipping-tool": ("windows", {
        "executable_size_rust_linked": ("main_package_size", "Rust-linked EXE versus expanded main package"),
        "ready": ("ready", "Standalone tray and hotkeys versus responsive Snipping Tool home window"),
    }),
    "cleanshot-x": ("macos", {
        "allocated_size": ("allocated_size", "Allocated app bundles with different feature coverage"),
    }),
    "macos-apple-screenshot": ("macos-m4-kernels", {
        "fresh_full_1080p_median": ("full_1080p_png_median", "Fresh capture versus a timed PNG file workflow"),
        "direct_region_800x600_pooled": ("region_800x600_png_median", "Pooled region capture versus a timed PNG file workflow"),
        "direct_region_800x600_best_batch": ("region_800x600_png_median", "Fastest region batch versus median PNG file workflow"),
    }),
}


def label(key):
    key = key.removeprefix("diagnostic_")
    if key.endswith("_p95") and key[:-4] in METRIC_LABELS:
        return METRIC_LABELS[key[:-4]] + " p95"
    return METRIC_LABELS.get(key, key.replace("_", " ").capitalize())


def payloads(document):
    if not isinstance(document, dict):
        raise ValueError("measurement input must be an object")
    if "reports" not in document:
        return [document]
    reports = document["reports"]
    if document.get("schema_version") != 1 or not isinstance(reports, list) or not reports:
        raise ValueError("expected schema_version 1 with a nonempty reports list")
    if not all(isinstance(report, dict) for report in reports):
        raise ValueError("each report must be an object")
    return reports


def discover(paths, read, validate, identify):
    found = {}
    for path in paths:
        for input_report in payloads(read(path)):
            key = identify(input_report)
            if key in found:
                raise ValueError(f"{path}: duplicate baseline {key}")
            found[key] = {**validate(input_report, path, key), "sources": [path.as_posix()]}
    return found


def merge_candidate(left, right):
    if any(left.get(key) != right.get(key) for key in ("version", "environment")):
        raise ValueError(f"{right['sources']}: multiple {right['platform']} builds or environments; select one with --result")
    merged = {**left, "sources": left["sources"] + right["sources"]}
    for field in ("features", "metrics", "observations"):
        old, new = left.get(field, {}), right.get(field, {})
        for key in old.keys() & new.keys():
            if old[key] != new[key]:
                raise ValueError(f"{right['sources']}: conflicting {field} entry {key}")
        merged[field] = {**old, **new}
    return merged


def compatible(left, right, left_environment, right_environment):
    return (
        all(left[key] == right[key] for key in ("unit", "statistic", "profile", "direction"))
        and (left["unit"] == "bytes" and left["statistic"] == "total"
             or left_environment == right_environment)
    )


def ratio_details(candidate, reference, direction):
    top, bottom = (reference, candidate) if direction == "lower" else (candidate, reference)
    # A measured zero may be a rounded counter. Keep it visible without a 10x claim.
    if not top or not bottom:
        return {"status": "blocked", "reason": "comparison includes an observed zero"}
    ratio = top / bottom
    target = reference / 10 if direction == "lower" else reference * 10
    return {
        "status": "pass" if ratio >= 10 else "below-target",
        "ratio_exact": str(ratio),
        "ratio": round(float(ratio), 4),
        "remaining_factor": round(float(max(Fraction(1), 10 / ratio)), 4),
        "target_exact": str(target),
    }


def compare_live(candidate, reference, key):
    left = candidate.get("observations", {}).get(key)
    right = reference.get("observations", {}).get(key)
    if not left or not right or left["valid"] is not True or right["valid"] is not True:
        return {"status": "blocked", "reason": "one or both observations absent or unvalidated"}
    a, b = Fraction(left["value_exact"]), Fraction(right["value_exact"])
    row = {"candidate_exact": str(a), "reference_exact": str(b), "unit": left["unit"],
           "reference_unit": right["unit"]}
    different_mac = reference.get("platform") == "macos" and candidate["environment"] != reference["environment"]
    if different_mac or not compatible(left, right, candidate["environment"], reference["environment"]):
        if key in ("ready", "ready_p95") and a and b and candidate.get("product") == "winshot-x" and reference["product"] == "sharex":
            return {**row, "status": "diagnostic", "ratio": round(float(b / a), 4),
                    "reason": "the apps use different readiness signals"}
        return {**row, "status": "blocked", "reason": "workload profiles or machines differ"}
    details = ratio_details(a, b, left["direction"])
    if "ratio" in details and candidate.get("scope") == "prototype":
        details.pop("remaining_factor")
        details.pop("target_exact")
        details.update(status="diagnostic", reason="probe bundle has prototype feature scope")
    return {**row, **details}


def diagnostic_metrics(peer, track, candidate, reference):
    observations = candidate["observations"]
    rows = {}
    if peer == "shottr" and track == "macos-m4-kernels":
        supplied = candidate.get("reported_shottr_ratios", {})
        for key in ("fresh_full_1080p_median", "direct_region_800x600_pooled"):
            if key in supplied and key in observations:
                row = observations[key]
                rows[f"diagnostic_{key}"] = {
                    "status": "diagnostic", "candidate_exact": row["value_exact"], "unit": row["unit"],
                    "ratio": float(Fraction(supplied[key])), "evidence": supplied["evidence"],
                    "reason": "Kernel Lab handoff ratio. The checked-in Shottr baseline lacks this timing.",
                }
    source_track, metrics = DIAGNOSTICS.get(peer, (None, {}))
    if track != source_track:
        return rows
    for key, (peer_key, reason) in metrics.items():
        if key == peer_key and compare_live(candidate, reference, key)["status"] != "blocked":
            continue
        left, right = observations.get(key), reference["observations"].get(peer_key)
        if not left or not right or not left["valid"] or not right["valid"]:
            continue
        a, b = Fraction(left["value_exact"]), Fraction(right["value_exact"])
        if not a or not b:
            continue
        if left["unit"] == right["unit"]:
            ratio = b / a
        elif (left["unit"], right["unit"]) == ("MiB", "bytes"):
            ratio = b / (a * 2**20)
        else:
            continue
        rows[f"diagnostic_{key}"] = {
            "status": "diagnostic", "candidate_exact": str(a), "unit": left["unit"],
            "reference_exact": str(b), "reference_unit": right["unit"], "ratio": round(float(ratio), 4),
            "reason": reason, "candidate_evidence": left["evidence"], "reference_evidence": right["evidence"],
        }
    return rows


def reference_comparisons(baselines, candidates):
    released = baselines.get("winshot-x")
    probe = baselines.get("winshot-x-probe")
    pairs = {}
    for key in PEERS:
        if key not in baselines:
            continue
        peer = baselines[key]
        platform = peer["platform"]
        builds = {"published Windows" if platform == "windows" else "native macOS probe":
                  (released if platform == "windows" else probe, None)}
        for track, candidate in candidates.items():
            if candidate["platform"] == platform:
                name = "candidate" if track == platform else candidate["version"]
                builds[name] = (candidate, track)
        pairs[key] = {}
        for name, (build, track) in builds.items():
            if build is None:
                continue
            run = peer.get("matched_endpoint_run")
            if not run or run["environment"] != build["environment"]:
                run = {}
            timed = run.get("observations", {})
            pairs[key][name] = {
                "version": build["version"],
                "metrics": {
                    **{metric: compare_live(build, run if metric in timed else peer, metric) for metric in
                       sorted(set(build.get("observations", {})) | set(peer["observations"]) | set(timed))},
                    **diagnostic_metrics(key, track, build, peer),
                },
            }
    return pairs


def display_value(value, unit):
    number = float(Fraction(value))
    if unit == "bytes":
        return f"{number / 2**20:,.3f} MiB"
    if unit == "ms":
        return f"{number:,.2f} ms"
    if unit == "MiB":
        return f"{number:,.6f} MiB"
    if unit in ("%", "percent"):
        return f"{number:.8f}".rstrip("0").rstrip(".") + "%"
    if unit in ("machine_percent", "core_percent"):
        return f"{number:.6f}".rstrip("0").rstrip(".") + ("% of machine" if unit == "machine_percent" else "% of one core")
    return f"{number:,.6g} {unit}"


def observation_table(reports, names, title):
    products = [key for key in names if key in reports]
    if not products:
        return []
    metrics = dict.fromkeys([*METRIC_LABELS, *sorted({
        metric for key in products for metric in reports[key]["observations"]
    })])
    lines = ["", f"## {title}", "",
             "| Measurement | " + " | ".join(names[key] for key in products) + " |",
             "| --- |" + " ---: |" * len(products)]
    for name in ("version", "machine"):
        cells = [(reports[key]["version"] if name == "version"
                  else (reports[key].get("environment") or "-").split(" | ")[0]) for key in products]
        lines.append(f"| {name.capitalize()} | " + " | ".join(cells) + " |")
    for metric in metrics:
        rows = [reports[key]["observations"].get(metric) for key in products]
        if any(rows):
            cells = [display_value(row["value_exact"], row["unit"]) if row else "-" for row in rows]
            lines.append(f"| {label(metric)} | " + " | ".join(cells) + " |")
    return lines


def baseline_table(baselines):
    lines = observation_table(baselines, PRODUCT_NAMES, "Live baseline measurements")
    if lines:
        lines.extend(["",
                  "The Windows app and overlay measurements each use 12 timing trials. Snipping Tool uses a live desktop and measures window readiness. Its shared frameworks and resource splits have separate size rows.",
                  "The rival Windows build has package measurements only. Shottr lacks MP4/GIF screen recording and a video/GIF editor.",
                  "The native macOS probe tests selected components. Its output includes 12/12 OCR lines and 300/300 encoded frames."])
    return lines


def comparison_table(comparisons):
    lines = ["", "## Live peer comparisons", "",
             "Remaining factor shows how much further WinShot X must improve to reach 10×. Where 10× is met it shows 1.00×.",
             "",
             "| Reference | WinShot X build | Measurement | WinShot X | Reference value | Ratio | Remaining factor | Details |",
             "| --- | --- | --- | ---: | ---: | ---: | ---: | --- |"]
    for key, builds in comparisons.items():
        for build, comparisons_for_build in builds.items():
            for metric, row in comparisons_for_build["metrics"].items():
                if "candidate_exact" not in row:
                    continue
                candidate = display_value(row["candidate_exact"], row["unit"])
                reference = (display_value(row["reference_exact"], row["reference_unit"])
                             if "reference_exact" in row else "-")
                ratio = f"{row['ratio']:,.2f}×" if "ratio" in row else "-"
                gap = f"{row['remaining_factor']:,.2f}×" if "remaining_factor" in row else "-"
                detail = row.get("reason", "10× met" if row["status"] == "pass" else "below 10×")
                lines.append(f"| {PRODUCT_NAMES[key]} | {build} | {label(metric)} | "
                             f"{candidate} | {reference} | {ratio} | {gap} | {detail} |")
    return lines


def executive_table(comparisons):
    entries = {
        peer: [(label(key), row["ratio"], row["reason"])
               for build in builds.values() for key, row in build["metrics"].items()
               if key.startswith("diagnostic_")]
        for peer, builds in comparisons.items()
    }
    if not any(entries.values()):
        return []
    lines = ["", "## Six-competitor comparison", "",
             "These ratios describe measured workload or package differences. Release parity requires matched tests.", "",
             "| Competitor | WinShot X result | Comparison basis |", "| --- | --- | --- |"]
    for peer, rows in entries.items():
        results = "<br>".join(f"{metric} {ratio:,.2f}×" for metric, ratio, _ in rows)
        basis = "<br>".join(dict.fromkeys(reason for _, _, reason in rows))
        lines.append(f"| {PRODUCT_NAMES[peer]} | {results or 'No candidate ratio'} | {basis or 'Matching evidence pending'} |")
    return lines + [""]
