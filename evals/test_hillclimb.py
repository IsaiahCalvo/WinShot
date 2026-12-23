"""Regression checks for live measurement discovery and accepted checkpoints."""

import argparse
from contextlib import redirect_stdout
from fractions import Fraction
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import hillclimb_tracker as tracker
import scorecard


class HillClimb(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(dir=scorecard.HERE)
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.candidate = self.directory / "windows.json"
        self.history = self.directory / "history.jsonl"
        self.rust = self.directory / "bench-results.json"
        self.features = scorecard.validate_contract(scorecard.read(scorecard.CONTRACT))
        self.competing_products = {
            "sharex", "winshotx.com", "windows-snipping-tool", "shottr", "cleanshot-x",
            "macos-apple-screenshot",
        }

    def local_args(self):
        return ["--results-dir", str(self.directory), "--baseline-dir", str(self.directory),
                "--windows-archive", str(scorecard.HERE / "competitors" / "windows-competitors.json")]

    def inputs(self, *args):
        parser = argparse.ArgumentParser()
        scorecard.input_arguments(parser)
        return scorecard.discover_inputs(
            parser.parse_args([*self.local_args(), *args]), self.features
        )

    def run_tracker(self, *args):
        argv = ["tracker", *self.local_args(), *args]
        with (
            patch.object(tracker, "HISTORY", self.history),
            patch.object(scorecard, "CANDIDATE_PATHS", ()),
            patch.object(scorecard, "CANDIDATE_DIR", self.directory / "candidates"),
            patch("sys.argv", argv),
            redirect_stdout(io.StringIO()),
        ):
            return tracker.main()

    def report(self, version, value, status="pass", valid=True):
        report = {
            "schema_version": 1, "platform": "windows", "version": version, "environment": "fixture",
            "features": {"CAP-016": {"status": status, "evidence": "fixture",
                                     "eval_type": self.features["CAP-016"]["eval_type"]}},
            "observations": {
                "runtime": {"value": value, "unit": "ms", "statistic": "p95", "profile": "fixture",
                            "direction": "lower", "evidence": "fixture", "valid": valid},
                "idle": {"value": 0, "unit": "core_percent", "statistic": "mean", "profile": "fixture",
                         "direction": "lower", "evidence": "fixture", "valid": True},
            },
        }
        self.candidate.write_text(json.dumps(report), encoding="utf-8")
        return ("--result", f"windows={self.candidate}")

    def test_history_protects_latest_accepted_evidence(self):
        self.assertEqual(self.run_tracker("--record-baseline"), 0)
        self.assertEqual(self.run_tracker(*self.report("fixture-1", 10), "--override", "new test workload"), 0)
        candidates = self.directory / "candidates"
        candidates.mkdir()
        (candidates / "mac.json").write_text(json.dumps({
            "schema_version": 1, "platform": "macos", "version": "unsubmitted macOS",
            "environment": "different rig",
        }), encoding="utf-8")
        self.assertEqual(self.run_tracker(*self.report("fixture-2", 9)), 0)
        self.assertEqual(self.run_tracker(*self.report("fixture-3", 9, status="skip")), 1)
        self.assertEqual(self.run_tracker(*self.report("fixture-4", 10)), 1)
        self.assertEqual(self.run_tracker(*self.report("fixture-5", 9, valid=False)), 3)
        self.assertEqual(self.run_tracker("--record-baseline"), 0)
        rows = [json.loads(line) for line in self.history.read_text(encoding="utf-8").splitlines()]
        self.assertEqual([row["decision"] for row in rows],
                         ["baseline-recorded", "accepted-with-override", "accepted", "rejected", "rejected", "blocked"])
        self.assertEqual(rows[1]["override_reason"], "new test workload")
        self.assertEqual(rows[2]["checkpoint"]["windows"]["version"], "fixture-2")
        self.assertEqual(rows[2]["checkpoint"]["macos"], rows[0]["checkpoint"]["macos"])
        self.assertEqual(set(rows[2]["proposed"]), {"windows"})
        self.assertEqual(set(rows[0]["live_comparisons"]), self.competing_products)
        self.assertEqual(set(rows[2]["live_comparisons"]), self.competing_products)

    def test_zero_resource_and_higher_is_better_metrics(self):
        report = {"version": "test", "environment": "fixture", "sources": []}
        def candidate(idle, fps):
            return tracker.snapshot(report, {
                "idle": {"value_exact": str(idle), "valid": True, "profile": "idle", "unit": "core_percent",
                         "statistic": "mean", "direction": "lower"},
                "fps": {"value_exact": str(fps), "valid": True, "profile": "record", "unit": "fps",
                        "statistic": "mean", "direction": "higher"},
            })
        checked = tracker.assess({"windows": candidate(0, 60)}, {"windows": candidate(1, 59)})
        self.assertEqual(len(checked["regressions"]), 2)

    def test_macos_bundle_size_requires_the_same_environment(self):
        size = {"value": 168331, "unit": "bytes", "statistic": "total", "direction": "lower",
                "profile": "macos-app-bundle-logical", "valid": True, "evidence": "fixture"}

        def bundle(environment, value):
            metric = {**size, "value": value}
            report = {"version": "fixture", "environment": environment, "sources": [], "metrics": {"size": metric}}
            return {"macos": tracker.snapshot(report, {"expanded_size": {**metric, "value_exact": str(value)}})}

        checkpoint = bundle("M4 probe", 168331)
        different_rig = tracker.assess(checkpoint, bundle("M3 native", 2419868))
        self.assertEqual(different_rig["regressions"], [])
        self.assertEqual(len(different_rig["missing_evidence"]), 2)
        same_rig = tracker.assess(checkpoint, bundle("M4 probe", 168332))
        self.assertEqual(len(same_rig["regressions"]), 2)
        self.assertEqual(same_rig["missing_evidence"], [])

    def test_discovery_loads_both_fixed_paths_and_candidates_directory(self):
        self.report("fixture", 10)
        self.rust.write_text(json.dumps({
            "schema_version": 1, "version": "rust fixture", "environment": "fixture",
            "observations": {"filter": {"value": 3, "unit": "ms", "statistic": "median", "profile": "fixture",
                                        "direction": "lower", "evidence": "fixture", "valid": True}},
        }), encoding="utf-8")
        (self.directory / "candidates").mkdir()
        (self.directory / "candidates" / "mac.json").write_text(json.dumps({
            "schema_version": 1, "platform": "macos", "version": "mac fixture", "environment": "fixture",
        }), encoding="utf-8")
        with (
            patch.object(scorecard, "CANDIDATE_DIR", self.directory / "candidates"),
            patch.object(scorecard, "CANDIDATE_PATHS", ((self.candidate, "windows"), (self.rust, "rust"))),
        ):
            results, _, _, _, _ = self.inputs()
        self.assertEqual(results["rust"]["observations"]["filter"]["value_exact"], "3")
        self.assertEqual(results["windows"]["version"], "fixture")
        self.assertEqual(results["macos"]["version"], "mac fixture")

    def test_six_peers_and_wave_three_in_scorecard(self):
        with patch.object(scorecard, "CANDIDATE_PATHS", ()):
            old_wave = scorecard.CANDIDATE_DIR / "macos-wave3.json"
            inputs = self.inputs("--result", f"macos={old_wave}")
        contract = scorecard.read(scorecard.CONTRACT)
        score = scorecard.scorecard_data(contract, inputs, {}, True)
        self.assertEqual(set(score["comparisons"]), self.competing_products)
        self.assertEqual(set(score["live_comparisons"]), self.competing_products)
        windows = score["live_baselines"]["windows-snipping-tool"]["observations"]
        apple = score["live_baselines"]["macos-apple-screenshot"]["observations"]
        wave = score["candidate_observations"]["macos"]
        self.assertEqual(windows["main_package_size"]["value_exact"], "613022329")
        self.assertEqual(windows["shared_framework_size"]["value_exact"], "159200119")
        self.assertEqual(Fraction(windows["rectangle_overlay_ready"]["value_exact"]), Fraction("884.97475000000009"))
        self.assertEqual(Fraction(windows["rectangle_overlay_ready_p95"]["value_exact"]), Fraction("1584.6352000000002"))
        self.assertEqual(apple["screenshot_ui_idle_footprint"]["value_exact"], "19645136")
        self.assertEqual(wave["xctests_passed"]["value_exact"], "41")
        self.assertEqual(score["conformance"]["macos"]["passed"], 0)
        probe_capture = score["live_comparisons"]["macos-apple-screenshot"]["native macOS probe"]["metrics"]
        self.assertEqual(probe_capture["full_1080p_png_p95"]["status"], "blocked")
        allocated = score["live_comparisons"]["cleanshot-x"]["candidate"]["metrics"]["allocated_size"]
        self.assertEqual(allocated["status"], "blocked")
        self.assertEqual((allocated["unit"], allocated["reference_unit"]), ("MiB", "bytes"))
        output = scorecard.markdown(score)
        self.assertIn("Windows Snipping Tool", output)
        self.assertIn("Apple Screenshot", output)
        self.assertIn("WinShot X macOS Wave 3", output)

    def test_round_two_keeps_app_and_kernel_evidence_separate(self):
        with patch.object(scorecard, "CANDIDATE_PATHS", ()):
            inputs = self.inputs(
                "--result", f"macos={scorecard.CANDIDATE_DIR / 'macos-wave4.json'}",
                "--result", f"windows={scorecard.CANDIDATE_DIR / 'windows-native-wave3.json'}",
            )
        score = scorecard.scorecard_data(scorecard.read(scorecard.CONTRACT), inputs, {}, True)
        observations = score["candidate_observations"]
        self.assertEqual(observations["macos"]["xctests_passed"]["value_exact"], "42")
        self.assertNotIn("fresh_full_1080p_median", observations["macos"])
        self.assertEqual(observations["windows"]["executable_size"]["value_exact"], "446976")
        self.assertEqual(observations["windows"]["executable_size_rust_linked"]["value_exact"], "1162752")
        self.assertEqual(Fraction(observations["windows"]["h264_aac_4k_cpu"]["value_exact"]), Fraction("18.204"))
        self.assertEqual(Fraction(observations["windows"]["h264_aac_4k_cpu_rust_linked"]["value_exact"]),
                         Fraction("15.457"))
        self.assertEqual(observations["rust"]["shared_fixtures_passed"]["value_exact"], "86")
        self.assertEqual(score["gates"]["tenfold"], "blocked")
        self.assertEqual(set(score["live_comparisons"]), self.competing_products)
        lab = score["versions"]["candidate"]["macos-m4-kernels"]
        apple = score["live_comparisons"]["macos-apple-screenshot"][lab]["metrics"]
        full = apple["diagnostic_fresh_full_1080p_median"]
        self.assertEqual(full["status"], "diagnostic")
        self.assertAlmostEqual(full["ratio"], 15.58, places=2)
        self.assertNotIn("remaining_factor", full)
        shottr = score["live_comparisons"]["shottr"][lab]["metrics"]["diagnostic_fresh_full_1080p_median"]
        self.assertEqual(shottr["ratio"], 1.70)
        self.assertNotIn("reference_exact", shottr)
        self.assertIn("Six-competitor comparison", scorecard.markdown(score))

    def test_discovers_current_candidates_and_keeps_benchmark_tracks_separate(self):
        inputs = self.inputs()
        score = scorecard.scorecard_data(scorecard.read(scorecard.CONTRACT), inputs, {}, False)
        observations = score["candidate_observations"]
        mac_verification = scorecard.read(scorecard.CANDIDATE_DIR / "macos-rust-linked.json")["verification"]
        round11_mac = mac_verification["round11_benchmark"]
        for metric, historical, current in [
            ("xctests_passed", 246, 261),
            ("xctests_total", 260, 275),
            ("compiler_warnings", 0, 0),
            ("expanded_size", 2419372, 2485708),
            ("allocated_size", 2428928, 2494464),
            ("idle_footprint", 11780888, 11764504),
            ("shared_fixtures_passed", 86, 86),
            ("shared_fixtures_total", 86, 86),
            ("rust_release_tests_passed", 127, 127),
            ("rust_release_tests_total", 127, 127),
            ("ocr_12_line_exact_runs", 20, 20),
            ("h264_frames", 240, 240),
            ("h264_4k_encode_drops", 0, 0),
        ]:
            with self.subTest(platform="macos", metric=metric):
                self.assertEqual(round11_mac[metric], historical)
                self.assertEqual(observations["macos"][metric]["value_exact"], str(current))
        for metric, expected, places in [
            ("idle_cpu", 0, 0), ("idle_cpu_first_60s", 0.000088, 6),
            ("warm_editor_draw", 5.00, 2), ("winshot_editor_warm_visible", 110.58, 2),
            ("ocr_12_line_latency", 34.85, 2), ("ocr_12_line_latency_p95", 40.01, 2),
            ("h264_4k_encode_fps", 56.89, 2), ("h264_4k_encode_cpu", 1.766, 3),
        ]:
            with self.subTest(platform="macos", metric=metric):
                value = Fraction(observations["macos"][metric]["value_exact"])
                self.assertAlmostEqual(float(value), expected, places=places)
        self.assertEqual((mac_verification["xctests_skipped"], mac_verification["xctests_failed"]), (14, 0))
        self.assertEqual(len(mac_verification["new_contract_checks"]), 17)
        self.assertNotIn("fresh_full_1080p_median", observations["macos"])
        self.assertEqual(observations["windows"]["self_test_passed_rust_linked"]["value_exact"], "21")
        self.assertEqual(observations["windows"]["self_test_passed_round7"]["value_exact"], "61")
        self.assertEqual(observations["windows"]["self_test_passed_rust_linked_round7"]["value_exact"], "106")
        startup = observations["windows"]["inputs_ready"]
        self.assertEqual(Fraction(startup["value_exact"]), Fraction("65.8995"))
        native_track_a = observations["windows"]
        self.assertEqual(native_track_a["self_test_passed_track_a_round7"]["value_exact"], "78")
        self.assertEqual(native_track_a["self_test_total_track_a_round7"]["value_exact"], "78")
        self.assertEqual(native_track_a["self_test_passed_rust_linked_track_a_round7"]["value_exact"], "124")
        self.assertEqual(native_track_a["self_test_total_rust_linked_track_a_round7"]["value_exact"], "124")
        self.assertEqual(Fraction(native_track_a["inputs_ready_rust_linked_track_a_round7"]["value_exact"]),
                         Fraction("56.225"))
        for round_number, build, passed, median, p95, fps, cpu, bytes_on_disk in [
            (11, "standalone", 172, "47.9344", "56.3525", "95.428", "21.123", 1032704),
            (11, "linked", 223, "64.0078", "82.986", "73.758", "20.168", 1751040),
            (12, "standalone", 202, "37.2356", "40.8281", "91.417", "26.187", 1178112),
            (12, "linked", 253, "43.5442", "48.473", "90.508", "9.428", 1892864),
            (13, "standalone", 203, "109.1701", "121.7562", "60.812", "21.379", 1260544),
            (13, "linked", 254, "144.3949", "250.2164", "85.015", "32.102", 1975296),
            (14, "standalone", 206, "160.2512", "292.3795", "42.53", "14.398", 1279488),
            (14, "linked", 257, "130.499", "249.2927", "48.3", "22.641", 1993728),
        ]:
            for metric, expected in {
                "self_test_passed": passed, "self_test_total": passed, "idle_cpu": 0,
                "launch_to_inputs_ready": median, "launch_to_inputs_ready_p95": p95,
                "h264_aac_4k_fps": fps, "h264_aac_4k_cpu": cpu, "h264_aac_4k_dropped_frames": 0,
                "executable_size": bytes_on_disk,
            }.items():
                with self.subTest(round_number=round_number, build=build, metric=metric):
                    row = observations["windows"][f"{metric}_{build}_round{round_number}"]
                    self.assertEqual(Fraction(row["value_exact"]), Fraction(expected))
        self.assertEqual(observations["windows"]["idle_private_linked_round11"]["value_exact"], "6414336")
        self.assertEqual(observations["windows"]["idle_private_linked_round12"]["value_exact"], "6451200")
        self.assertEqual(observations["windows"]["idle_private_linked_round13"]["value_exact"], "6578176")
        self.assertEqual(observations["windows"]["idle_private_standalone_round14"]["value_exact"], "6557696")
        self.assertEqual(observations["windows"]["idle_private_linked_round14"]["value_exact"], "6586368")
        rust = scorecard.read(scorecard.CANDIDATE_DIR / "rust-core.json")
        windows = scorecard.read(scorecard.CANDIDATE_DIR / "windows-native-wave4.json")
        release_tests = observations["rust"]["rust_release_tests_passed"]["value_exact"]
        self.assertEqual(int(release_tests), rust["observations"]["rust_release_tests_passed"]["value"])
        self.assertEqual(release_tests, "119")
        mapped = sum(feature["status"] == "pass" for feature in rust["features"].values())
        self.assertEqual(mapped, 102)
        self.assertEqual(rust["scorecard_validation"]["mapped_fixture_feature_ids"], mapped)
        native_mapped = sum(feature["status"] == "pass" for feature in windows["features"].values())
        self.assertEqual(native_mapped, 311)
        for round_number, passed, base, promoted in [
            (11, 175, 145, 30), (12, 205, 175, 30), (13, 209, 205, 4), (14, 211, 209, 2),
            (15, 221, 211, 10), (16, 231, 221, 10), (17, 241, 231, 10), (18, 253, 241, 12),
            (19, 273, 253, 20), (20, 287, 273, 14),
        ]:
            windows_round = windows[f"round{round_number}_conformance"]
            self.assertEqual((windows_round[f"verified_with_round{round_number}"], windows_round["base_passed"]),
                             (passed, base))
            self.assertEqual(len(windows_round["promoted"]), promoted)
            self.assertEqual(windows_round["rust_workspace_release_tests"], 129)
            self.assertEqual(windows_round["shared_fixture_cases"], 86)
        self.assertEqual(windows["round12_conformance"]["editor_passed"], 69)
        windows_promoted = ["CAP-029", "OS-008", "QAC-010", "QAC-014"]
        self.assertEqual(windows["round13_conformance"]["promoted"], windows_promoted)
        self.assertEqual(windows["round13_conformance"]["editor_passed"], 69)
        for feature in windows_promoted:
            self.assertEqual(windows["features"][feature]["status"], "pass")
        windows_round14 = windows["round14_conformance"]
        self.assertEqual(windows_round14["required"], 380)
        self.assertEqual(windows_round14["promoted"], ["QAC-013", "QAC-016"])
        for feature in windows_round14["promoted"]:
            self.assertEqual(windows["features"][feature]["status"], "pass")
        windows_round16 = windows["round16_conformance"]
        for feature in windows_round16["promoted"]:
            self.assertEqual(windows["features"][feature]["status"], "pass")
        for build, total in [("standalone", 210), ("linked", 261)]:
            measured = windows["round16_measurements"][build]
            self.assertEqual((measured["self_test_passed"], measured["self_test_total"]), (total, total))
            self.assertEqual(measured["h264_aac_4k_dropped_frames"], 0)
        e2e_dir = scorecard.HERE / "windows-computer-use"
        e2e = scorecard.read(e2e_dir / "round16-windows-e2e-results.json")
        self.assertEqual(e2e["counts"], {"PASS": 61, "FAIL": 1, "BLOCKED": 0})
        self.assertEqual(windows_round16["windows_e2e"], e2e["counts"])
        menu = e2e["features"]["quick-access-each-menu-command"]
        self.assertEqual(menu["status"], "FAIL")
        self.assertIn("Timed out waiting for the Windows Share window", menu["evidence"]["reason"])
        self.assertTrue(menu["evidence"]["completed"]["openWith"]["selectedApp"])
        stack = e2e["features"]["quick-access-hide-and-close-stack"]
        self.assertEqual(stack["status"], "PASS")
        self.assertTrue(stack["evidence"]["restoredEditedCapture"])
        windows_round17 = windows["round17_conformance"]
        self.assertEqual(windows_round17["promoted"], [
            "VID-002", "VID-005", "VID-006", "VID-008", "VID-009", "GIF-009", "QAC-004", "OCR-007", "OCR-008", "CLR-002",
        ])
        for feature in windows_round17["promoted"]:
            self.assertEqual(windows["features"][feature]["status"], "pass")
        for build, total in [("standalone", 210), ("linked", 261)]:
            measured = windows["round17_measurements"][build]
            self.assertEqual((measured["self_test_passed"], measured["self_test_total"]), (total, total))
            self.assertEqual(measured["h264_aac_4k_dropped_frames"], 0)
        e2e = scorecard.read(e2e_dir / "round17-windows-e2e-results.json")
        self.assertEqual(e2e["counts"], {"PASS": 70, "FAIL": 1, "BLOCKED": 1})
        self.assertEqual(windows_round17["windows_e2e"], e2e["counts"])
        menu = e2e["features"]["quick-access-each-menu-command"]
        self.assertEqual(menu["status"], "FAIL")
        self.assertIn("Timed out waiting for the Windows Share window", menu["evidence"]["reason"])
        picker = e2e["features"]["color-sample-each-connected-display"]
        self.assertEqual(picker["status"], "BLOCKED")
        self.assertIn("1 connected display", picker["evidence"])
        windows_round18 = windows["round18_conformance"]
        self.assertEqual(windows_round18["promoted"], [
            "PIN-002", "OCR-001", "OCR-009", "CAP-002", "CAP-008", "CAP-009",
            "CAP-010", "CAP-014", "CAP-021", "SET-010", "OS-002", "OS-021",
        ])
        for feature in windows_round18["promoted"]:
            self.assertEqual(windows["features"][feature]["status"], "pass")
        for build, total, size, private in [("standalone", 214, 1519104, 6623232), ("linked", 265, 2226688, 6606848)]:
            measured = windows["round18_measurements"][build]
            self.assertEqual((measured["self_test_passed"], measured["self_test_total"]), (total, total))
            self.assertEqual(measured["h264_aac_4k_dropped_frames"], 0)
            self.assertEqual((measured["build"]["bytes"], measured["idle"]["private_bytes"]), (size, private))
        e2e = scorecard.read(e2e_dir / "round18-windows-e2e-results.json")
        self.assertEqual(e2e["counts"], {"PASS": 79, "FAIL": 1, "BLOCKED": 1})
        self.assertEqual(windows_round18["windows_e2e"], e2e["counts"])
        self.assertEqual(e2e["features"]["quick-access-each-menu-command"]["status"], "FAIL")
        self.assertEqual(e2e["features"]["color-sample-each-connected-display"]["status"], "BLOCKED")
        windows_round19 = windows["round19_conformance"]
        self.assertEqual(windows_round19["promoted"], [
            "CFG-054", "CFG-055", "CFG-056", "CAP-007", "CAP-025", "CFG-057", "CFG-063",
            "CFG-064", "CFG-058", "CAP-018", "CAP-006", "CFG-098", "CFG-050", "SET-007",
            "CAP-027", "CAP-028", "OS-018", "CFG-051", "CFG-052", "CFG-053",
        ])
        for feature in windows_round19["promoted"]:
            self.assertEqual(windows["features"][feature]["status"], "pass")
        for build, total, size, private, p95, fps in [
            ("standalone", 214, 1535488, 6594560, "211.3368", "69.469"),
            ("linked", 265, 2242048, 6578176, "269.0177", "76.740"),
        ]:
            measured = windows["round19_measurements"][build]
            self.assertEqual((measured["self_test_passed"], measured["self_test_total"]), (total, total))
            self.assertEqual((measured["build"]["bytes"], measured["idle"]["private_bytes"]), (size, private))
            self.assertEqual(measured["idle"]["cpu_percent_of_one_core"], 0)
            self.assertEqual(measured["startup"]["ready"]["p95_ms"], Fraction(p95))
            self.assertEqual(measured["mf_encode"]["fps_including_finalize"], Fraction(fps))
            self.assertEqual(measured["h264_aac_4k_dropped_frames"], 0)
        e2e = scorecard.read(e2e_dir / "round19-windows-e2e-results.json")
        self.assertEqual(e2e["counts"], {"PASS": 92, "FAIL": 1, "BLOCKED": 1})
        self.assertEqual(windows_round19["windows_e2e"], e2e["counts"])
        menu = e2e["features"]["quick-access-each-menu-command"]
        self.assertEqual(menu["status"], "FAIL")
        self.assertIn("Timed out waiting for the Windows Share window", menu["evidence"]["reason"])
        picker = e2e["features"]["color-sample-each-connected-display"]
        self.assertEqual(picker["status"], "BLOCKED")
        self.assertIn("1 connected display", picker["evidence"])
        windows_round20 = windows["round20_conformance"]
        self.assertEqual(windows_round20["promoted"], [
            "HIS-009", "SCR-008", "SCR-010", "SCR-014", "SCR-009", "SCR-011", "CAP-020",
            "CFG-025", "OS-015", "OS-017", "CFG-047", "CFG-048", "CFG-049", "CAP-011",
        ])
        for feature in windows_round20["promoted"]:
            self.assertEqual(windows["features"][feature]["status"], "pass")
        self.assertEqual(windows_round20["windows_e2e"], {"PASS": 99, "FAIL": 1, "BLOCKED": 1})
        for build, total, size, private, p95, fps in [
            ("standalone", 214, 1484288, 6574080, "235.5549", "80.1"),
            ("linked", 265, 2194432, 6574080, "195.1122", "64.188"),
        ]:
            measured = windows["round20_measurements"][build]
            self.assertEqual((measured["self_test_passed"], measured["self_test_total"]), (total, total))
            self.assertEqual((measured["build"]["bytes"], measured["idle"]["private_bytes"]), (size, private))
            self.assertEqual(measured["idle"]["cpu_percent_of_one_core"], 0)
            self.assertEqual(measured["startup"]["ready"]["p95_ms"], Fraction(p95))
            self.assertEqual(measured["mf_encode"]["fps_including_finalize"], Fraction(fps))
            self.assertEqual(measured["h264_aac_4k_dropped_frames"], 0)
        windows_round20b = windows["round20b_conformance"]
        self.assertEqual((windows_round20b["verified_with_round20b"], windows_round20b["base_passed"]), (311, 287))
        self.assertEqual(windows_round20b["promoted"], [
            "REC-001", "REC-005", "REC-007", "REC-010", "REC-011", "REC-012", "REC-013",
            "REC-014", "REC-015", "REC-016", "REC-018", "REC-019", "REC-023", "CFG-026",
            "CFG-027", "CFG-028", "CFG-029", "CFG-030", "CFG-031", "CFG-032", "CFG-082",
            "CFG-084", "CFG-085", "CFG-088",
        ])
        for feature in windows_round20b["promoted"]:
            self.assertEqual(windows["features"][feature]["status"], "pass")
        self.assertEqual(windows_round20b["rust_workspace_release_tests"], 129)
        self.assertEqual(windows_round20b["shared_fixture_cases"], 86)
        for build, total, size, private, median, p95, fps, cpu in [
            ("standalone", 217, 1536512, 6606848, "186.2919", "196.4734", "75.668", "24.631"),
            ("linked", 268, 2247168, 6586368, "188.5562", "206.5357", "79.154", "24.736"),
        ]:
            measured = windows["round20b_measurements"][build]
            self.assertEqual((measured["self_test_passed"], measured["self_test_total"]), (total, total))
            self.assertEqual((measured["build"]["bytes"], measured["idle"]["private_bytes"]), (size, private))
            self.assertEqual(measured["idle"]["cpu_percent_of_one_core"], 0)
            self.assertEqual(measured["startup"]["ready"]["median_ms"], Fraction(median))
            self.assertEqual(measured["startup"]["ready"]["p95_ms"], Fraction(p95))
            self.assertEqual(measured["mf_encode"]["fps_including_finalize"], Fraction(fps))
            self.assertEqual(measured["mf_encode"]["process_cpu_percent_of_one_core"], Fraction(cpu))
            self.assertEqual(measured["h264_aac_4k_dropped_frames"], 0)
        e2e = scorecard.read(e2e_dir / "round20-windows-e2e-results.json")
        self.assertEqual(e2e["counts"], {"PASS": 103, "FAIL": 1, "BLOCKED": 1})
        self.assertEqual(windows_round20b["windows_e2e"], e2e["counts"])
        self.assertEqual(scorecard.read(e2e_dir / "windows-e2e-results.json"), e2e)
        menu = e2e["features"]["quick-access-each-menu-command"]
        self.assertEqual(menu["status"], "FAIL")
        self.assertIn("Windows Share did not request the file", menu["evidence"]["reason"])
        picker = e2e["features"]["color-sample-each-connected-display"]
        self.assertEqual(picker["status"], "BLOCKED")
        self.assertIn("1 connected display", picker["evidence"])
        macos = scorecard.read(scorecard.CANDIDATE_DIR / "macos-rust-linked.json")
        mac_round16 = macos["round16_m4_conformance"]
        self.assertEqual((mac_round16["old_pass_count"], mac_round16["new_pass_count"]), (285, 286))
        self.assertEqual(mac_round16["promoted"], ["OS-018"])
        self.assertEqual(macos["features"]["OS-018"]["status"], "pass")
        for config in ("swift_debug", "swift_release"):
            run = mac_round16["test_results"][config]
            self.assertEqual((run["passed"], run["skipped"], run["failures"]), (316, 16, 0))
        self.assertEqual(mac_round16["computer_use"]["counts"], {"PASS": 0, "FAIL": 0, "BLOCKED": 65})
        mac_round17 = macos["round17_m4_conformance"]
        self.assertEqual((mac_round17["old_pass_count"], mac_round17["new_pass_count"]), (286, 287))
        self.assertEqual(mac_round17["promoted"], ["OS-021"])
        self.assertEqual(macos["features"]["OS-021"]["status"], "pass")
        for config in ("swift_debug", "swift_release"):
            run = mac_round17["test_results"][config]
            self.assertEqual((run["passed"], run["skipped"], run["failures"]), (320, 18, 0))
            self.assertEqual((run["compiler_warnings"], run["appkit_layout_warnings"]), (0, 0))
        self.assertEqual(mac_round17["test_results"]["rust_release"],
                         {"passed": 127, "failed": 0, "ignored": 0, "compiler_warnings": 0})
        self.assertEqual(mac_round17["test_results"]["fixtures"], {"passed": 86, "total": 86, "files": 66})
        mac_e2e = scorecard.read(scorecard.HERE / "macos-computer-use" / "round17-m4.json")
        self.assertEqual(mac_e2e["counts"], {"PASS": 0, "FAIL": 0, "BLOCKED": 65})
        self.assertEqual(mac_round17["computer_use"]["counts"], mac_e2e["counts"])
        resources = scorecard.read(scorecard.CANDIDATE_DIR / "macos-m4-matched.json")["round_17_verification"]
        self.assertEqual(resources["tested_commit"], mac_round17["tested_commit"])
        self.assertTrue(resources["follow_up"]["bundle_gate_passed"])
        self.assertFalse(resources["follow_up"]["idle_gate_passed"])
        mac_round18 = macos["round18_m4_conformance"]
        self.assertEqual((mac_round18["old_pass_count"], mac_round18["new_pass_count"]), (287, 301))
        self.assertEqual(mac_round18["promoted"], [
            "CAP-001", "CAP-002", "CAP-004", "CAP-009", "CAP-010", "CAP-012", "CFG-026",
            "CLR-001", "OCR-009", "OS-012", "OS-017", "REC-007", "SCR-011", "SCR-014",
        ])
        for feature in mac_round18["promoted"]:
            self.assertEqual(macos["features"][feature]["status"], "pass")
        for config in ("swift_debug", "swift_release"):
            run = mac_round18["test_results"][config]
            self.assertEqual((run["executed"], run["passed"], run["skipped"], run["failed_tests"]), (359, 326, 32, 1))
            self.assertIn("testQuickAccessBothSidesSlideOutOnTheDisplayClock", run["failed"])
        self.assertEqual(mac_round18["test_results"]["round18_live"]["passed"], 12)
        self.assertEqual(mac_round18["test_results"]["rust_release"]["passed"], 127)
        mac_e2e = scorecard.read(scorecard.HERE / "macos-computer-use" / "round18-m4.json")
        self.assertEqual(mac_e2e["counts"], {"PASS": 0, "FAIL": 0, "BLOCKED": 65})
        resources = scorecard.read(scorecard.CANDIDATE_DIR / "macos-m4-matched.json")["round_18_verification"]
        self.assertEqual(resources["tested_commit"], mac_round18["tested_commit"])
        self.assertFalse(resources["round17_comparison"]["bundle_no_regression"])
        self.assertFalse(resources["round17_comparison"]["idle_no_regression"])
        mac_round19 = macos["round19_m4_conformance"]
        self.assertEqual((mac_round19["old_pass_count"], mac_round19["new_pass_count"]), (301, 334))
        self.assertEqual(mac_round19["promoted"], [
            "CAP-003", "CAP-006", "CAP-007", "CAP-011", "CAP-019", "CAP-020", "CAP-021",
            "CAP-026", "CFG-025", "CFG-027", "CFG-028", "CFG-029", "CFG-030", "CFG-031",
            "CFG-033", "CFG-080", "CFG-086", "CFG-087", "OS-001", "OS-002", "OS-006",
            "OS-009", "OS-016", "OS-019", "QAC-017", "REC-002", "REC-010", "REC-011",
            "REC-012", "REC-017", "SCR-008", "SCR-009", "SCR-010",
        ])
        for feature in mac_round19["promoted"]:
            self.assertEqual(macos["features"][feature]["status"], "pass")
        tests = mac_round19["test_results"]
        for config in ("swift_debug", "swift_release"):
            run = tests[config]
            self.assertEqual((run["executed"], run["passed"], run["skipped"], run["failed_tests"]), (502, 456, 46, 0))
            self.assertEqual((run["compiler_warnings"], run["appkit_layout_warnings"]), (0, 0))
            self.assertNotIn("testQuickAccessBothSidesSlideOutOnTheDisplayClock", run["skipped_tests"])
        live = tests["round19_live"]
        self.assertEqual((live["executed"], live["passed"], live["skipped"], live["failures"]), (13, 13, 0, 0))
        self.assertEqual(tests["rust_release"], {"passed": 127, "failed": 0, "ignored": 0, "compiler_warnings": 0})
        self.assertEqual(tests["fixtures"], {"passed": 86, "total": 86, "files": 66})
        visuals = mac_round19["visual_checks"]
        self.assertEqual((visuals["scale"], len(visuals["renders"])), (2, 20))
        mac_e2e = scorecard.read(scorecard.HERE / "macos-computer-use" / "round19-m4.json")
        self.assertEqual(mac_e2e["counts"], {"PASS": 0, "FAIL": 0, "BLOCKED": 65})
        self.assertEqual(mac_round19["computer_use"]["counts"], mac_e2e["counts"])
        self.assertEqual(mac_e2e["checkout_head"], mac_round19["tested_commit"])
        self.assertFalse(mac_e2e["preflight"]["consoleReady"])
        self.assertFalse(mac_e2e["live_app_launched"])
        resources = scorecard.read(scorecard.CANDIDATE_DIR / "macos-m4-matched.json")["round_19_verification"]
        self.assertEqual(resources["tested_commit"], mac_round19["tested_commit"])
        self.assertEqual(resources["bundle"], {
            "logical_bytes": 3296281, "allocated_bytes": 3313664, "executable_bytes": 110640, "signature": "ad hoc",
        })
        settled = resources["idle"]["seconds_60"]["idle"][-1]
        self.assertEqual((settled["window"], settled["cpu_percent_one_core"]), ("settled", 0))
        self.assertEqual(round(settled["footprint_end_mib"], 3), Fraction("10.172"))
        self.assertFalse(resources["round18_comparison"]["bundle_no_regression"])
        self.assertTrue(resources["round18_comparison"]["idle_no_regression"])
        mac_round20 = macos["round20_m4_verification"]
        self.assertEqual((mac_round20["conformance_passed"], mac_round20["conformance_total"]), (350, 380))
        self.assertEqual((mac_round20["cfg_controls_passed"], mac_round20["cfg_controls_total"]), (100, 100))
        self.assertEqual(mac_round20["newly_passing_features"], [
            "CFG-019", "CFG-020", "CFG-034", "CFG-035", "CFG-036", "CFG-037", "CFG-096",
            "CFG-097", "OS-003", "OS-013", "OS-020", "REC-006", "REC-009", "REC-020",
            "REC-021", "SET-002",
        ])
        for feature in mac_round20["newly_passing_features"]:
            self.assertEqual(macos["features"][feature]["status"], "pass")
        for config in ("swift_tests_debug", "swift_tests_release"):
            run = mac_round20[config]
            self.assertEqual((run["executed"], run["passed"], run["skipped"], run["failed"], run["warnings"]),
                             (513, 467, 46, 0, 0))
        live = mac_round20["round20_live_packaged_tests"]
        self.assertEqual((live["round20_parity_tests_with_dmg_and_bundle"]["passed"],
                          live["round20_parity_tests_with_dmg_and_bundle"]["failed"]), (11, 0))
        self.assertEqual((live["round18_packaged_tcc_screen_denial"]["passed"],
                          live["round18_packaged_tcc_screen_denial"]["failed"]), (1, 0))
        self.assertEqual(mac_round20["rust_release_tests"], {"passed": 127, "failed": 0, "warnings": 0})
        self.assertEqual(mac_round20["shared_fixtures"], {"passed": 86, "total": 86})
        self.assertEqual((mac_round20["dmg_verification"]["bytes"],
                          mac_round20["dmg_verification"]["hdiutil_verify"]), (1688709, "VALID"))
        visuals = mac_round20["visual_parity_2x"]
        self.assertEqual((visuals["proof_count"], len(visuals["proofs"])), (4, 4))
        mac_e2e = scorecard.read(scorecard.HERE / "macos-computer-use" / "round20-m4.json")
        self.assertEqual(mac_e2e["counts"], {"PASS": 0, "FAIL": 0, "BLOCKED": 65})
        self.assertEqual(mac_round20["computer_use"]["counts"], mac_e2e["counts"])
        self.assertEqual(mac_e2e["checkout_head"], mac_round20["tested_commit"])
        self.assertFalse(mac_e2e["preflight"]["consoleReady"])
        self.assertFalse(mac_e2e["live_app_launched"])
        resources = scorecard.read(scorecard.CANDIDATE_DIR / "macos-m4-matched.json")["round_20_verification"]
        self.assertEqual(resources["tested_commit"], mac_round20["tested_commit"])
        self.assertEqual(resources["bundle"], {
            "logical_bytes": 3329625, "allocated_bytes": 3350528, "executable_bytes": 110640, "signature": "ad hoc",
        })
        settled = resources["idle"]["seconds_60"]["idle"][-1]
        self.assertEqual((settled["window"], settled["cpu_percent_one_core"]), ("settled", 0))
        self.assertEqual(round(settled["footprint_end_mib"], 3), Fraction("10.172"))
        encode = resources["media"]["videotoolbox_4k60"]
        self.assertEqual((encode["dropped_frames"], encode["encoder_reported_drops"]), (0, 0))
        self.assertEqual(round(encode["throughput_fps"], 2), Fraction("60.91"))
        self.assertEqual(round(encode["process_cpu_percent"], 2), Fraction("1.68"))
        ocr = resources["media"]["vision_12_lines"]
        self.assertEqual((ocr["warm_exact_runs"], ocr["character_accuracy"]), (20, 1))
        self.assertTrue(resources["round19_comparison"]["executable_no_regression"])
        self.assertTrue(resources["round19_comparison"]["idle_no_regression"])
        for platform, passed, required in [("rust", 102, 102), ("macos", 350, 380), ("windows", 311, 380)]:
            conformance = score["conformance"][platform]
            self.assertEqual((conformance["passed"], conformance["required"]), (passed, required))
        desktop_ids = [key for key, row in self.features.items()
                       if row["category"] != "Companion browser extension"]
        for platform in ("windows", "macos"):
            features = inputs[0][platform]["features"]
            editor = [row for key, row in features.items() if key.startswith("EDT-")]
            fixtures = [row for row in features.values() if row["eval_type"] == scorecard.FIXTURE]
            with self.subTest(platform=platform):
                desktop = scorecard.feature_results(inputs[0][platform], desktop_ids)
                self.assertEqual((desktop["passed"], desktop["required"]),
                                 (score["conformance"][platform]["passed"], 350))
                self.assertEqual((sum(row["status"] == "pass" for row in editor), len(editor)), (69, 69))
                self.assertEqual(sum(row["status"] == "pass" for row in fixtures), 57)
        comparison = inputs[0]["windows-native-v8"]
        self.assertFalse(comparison.get("features"))
        self.assertEqual(observations["windows-native-v8"]["self_test_passed_rust_linked"]["value_exact"], "106")
        self.assertEqual(observations["macos-rc5"]["xctests_passed"]["value_exact"], "80")
        self.assertEqual(observations["windows-native-v7"]["self_test_passed_rust_linked"]["value_exact"], "33")
        native = observations["windows-native-v7"]
        self.assertLess(Fraction(native["entry_to_inputs_ready"]["value_exact"]),
                        Fraction(native["launch_to_inputs_ready"]["value_exact"]))
        desktop = observations["windows-desktop-v1.7.0"]
        self.assertEqual(desktop["windows_release_tests_passed"]["value_exact"], "4029")
        self.assertEqual(observations["rust-m4"]["shared_fixtures_passed"]["value_exact"], "86")
        self.assertEqual(observations["rust-m4"]["rust_release_tests_passed"]["value_exact"], "117")
        self.assertEqual(observations["rust-m4"]["rust_release_tests_total"]["value_exact"], "117")
        self.assertEqual(observations["rust-m4"]["xctests_passed"]["value_exact"], "121")
        self.assertEqual(Fraction(observations["rust-m4"]["scroll_stitch"]["value_exact"]), Fraction("0.110"))
        self.assertEqual(score["candidate_sources"]["rust-m4"], ["evals/candidates/m4-rust-core.json"])
        self.assertIn("fresh_full_1080p_median", observations["macos-m4-kernels"])
        comparisons = score["live_comparisons"]
        m4 = score["versions"]["candidate"]["macos-m4-matched"]
        self.assertEqual(len(observations["macos-m4-matched"]), 19)
        cleanshot = comparisons["cleanshot-x"]["candidate"]["metrics"]
        for metric, historical, current in [
            ("expanded_size", 31.80, 30.95), ("allocated_size", 31.84, 31.00), ("idle_footprint", 18.06, 18.08),
        ]:
            with self.subTest(peer="cleanshot-x", metric=metric):
                row = cleanshot[metric]
                self.assertEqual(row["status"], "pass")
                self.assertAlmostEqual(row["ratio"], current, places=2)
                self.assertAlmostEqual(float(Fraction(row["reference_exact"]) / round11_mac[metric]),
                                       historical, places=2)
        for peer, build, metric, ratio, status in [
            ("shottr", m4, "expanded_size", 3.47, "below-target"),
            ("shottr", m4, "executable_size", 54.12, "pass"),
            ("shottr", m4, "idle_footprint", 5.15, "below-target"),
            ("macos-apple-screenshot", m4, "full_1080p_png_median", 7.45, "below-target"),
            ("macos-apple-screenshot", m4, "full_1080p_png_p95", 7.61, "below-target"),
            ("macos-apple-screenshot", m4, "region_800x600_png_median", 6.31, "below-target"),
            ("macos-apple-screenshot", m4, "region_800x600_png_p95", 6.66, "below-target"),
        ]:
            with self.subTest(peer=peer, metric=metric):
                row = comparisons[peer][build]["metrics"][metric]
                self.assertEqual(row["status"], status)
                self.assertAlmostEqual(row["ratio"], ratio, places=2)
        self.assertEqual(comparisons["shottr"]["candidate"]["metrics"]["expanded_size"]["status"], "blocked")
        self.assertEqual(comparisons["cleanshot-x"][m4]["metrics"]["expanded_size"]["status"], "blocked")
        apple = comparisons["macos-apple-screenshot"][m4]["metrics"]
        self.assertEqual(Fraction(apple["full_1080p_png_median"]["reference_exact"]), Fraction("157.583"))
        self.assertEqual(Fraction(apple["region_800x600_png_p95"]["reference_exact"]), Fraction("93.402"))
        self.assertEqual(score["decision"], "blocked")

    def test_m4_round11_verification_preserves_accepted_observations(self):
        report = scorecard.read(scorecard.CANDIDATE_DIR / "macos-m4-matched.json")["round_11_verification"]
        verification = report["verification"]
        self.assertEqual(verification["rust_release"], {"passed": 127, "failed": 0, "ignored": 0, "warnings": 0})
        self.assertEqual(verification["fixtures"], {"passed": 86, "total": 86, "files": 66})
        for suite, passed, skipped, excluded in [
            ("swift_debug", 232, 14, 0), ("swift_release_live", 243, 1, 2), ("matched_release_xctest", 1, 0, 0),
        ]:
            with self.subTest(suite=suite):
                tests = verification[suite]
                self.assertEqual((tests["passed"], tests["skipped_by_test"], len(tests.get("excluded", [])),
                                  tests["failed"], tests["warnings"]), (passed, skipped, excluded, 0, 0))
        self.assertEqual(verification["fast_png_unit_tests_release"]["passed"], 6)
        self.assertEqual(verification["capture_lifetime_tests_release"]["passed"], 5)

        protocol = report["capture_protocol"]
        self.assertEqual(protocol["trials_per_tool_per_size_per_build"], 50)
        capture = report["capture"]["round_11"]
        for size, median, p95, encode, reduction, median_ratio, p95_ratio in [
            ("1920", 21.578, 29.072, 5.793, 29.4, 6.47, 4.99),
            ("800", 13.346, 14.355, 0.890, 39.0, 10.54, 10.02),
        ]:
            with self.subTest(size=size):
                timings = capture["measurements"][size]
                winshot = timings["winshot"]["elapsed_ms"]
                apple = timings["apple"]["elapsed_ms"]
                ratios = capture["apple_to_winshot_ratio"][size]
                self.assertAlmostEqual(float(winshot["median"]), median, places=3)
                self.assertAlmostEqual(float(winshot["p95"]), p95, places=3)
                for statistic, expected in [("median", median_ratio), ("p95", p95_ratio)]:
                    self.assertAlmostEqual(float(ratios[statistic]), expected, places=2)
                    self.assertAlmostEqual(ratios[statistic], apple[statistic] / winshot[statistic], places=6)
                prior = report["capture"]["fresh_base"]["measurements"][size]["winshot"]["encode_ms"]["median"]
                current = timings["winshot"]["encode_ms"]["median"]
                self.assertAlmostEqual(float(current), encode, places=3)
                self.assertAlmostEqual(float(100 * (1 - current / prior)), reduction, places=1)
        self.assertTrue(all(ratio >= 10 for ratio in capture["apple_to_winshot_ratio"]["800"].values()))
        self.assertFalse(report["acceptance"]["capture_10x_met"])
        self.assertFalse(report["acceptance"]["replaced_accepted_observations"])

        package = report["package"]["round_11"]
        self.assertEqual(package["bundle"], {
            "logical_bytes": 2538747, "allocated_bytes": 2547712, "executable_bytes": 91824,
        })
        self.assertEqual([row["footprint_end_bytes"] for row in package["idle_windows"]], [10781320, 10781320])
        self.assertEqual(report["package"]["fresh_base"]["idle_windows"][0]["footprint_end_bytes"] -
                         package["idle_windows"][0]["footprint_end_bytes"], 96 * 1024)
        for metric, expected in [
            ("logical_bundle", 2.86), ("executable", 64.77), ("idle_end_30s", 5.73), ("idle_end_60s", 5.73),
        ]:
            with self.subTest(metric=metric):
                self.assertAlmostEqual(float(package["shottr_to_winshot_ratio"][metric]), expected, places=2)

    def test_m4_round12_verification_preserves_accepted_observations(self):
        report = scorecard.read(scorecard.CANDIDATE_DIR / "macos-m4-matched.json")["round_12_verification"]
        verification = report["verification"]
        self.assertEqual(verification["rust_release"], {"passed": 127, "failed": 0, "ignored": 0, "warnings": 0})
        self.assertEqual(verification["fixtures"], {"passed": 86, "total": 86, "files": 66})
        for suite, passed, skipped, excluded in [
            ("swift_debug", 247, 14, 0), ("swift_release_live", 258, 1, 2),
            ("matched_release_xctest_base", 1, 0, 0), ("matched_release_xctest_candidate", 1, 0, 0),
            ("fast_png_unit_tests_release", 6, 0, 0),
        ]:
            with self.subTest(suite=suite):
                tests = verification[suite]
                self.assertEqual((tests["passed"], tests["skipped_by_test"], len(tests.get("excluded", [])),
                                  tests["failed"], tests["warnings"]), (passed, skipped, excluded, 0, 0))

        self.assertTrue(report["base_commit"].startswith("303aec41"))
        self.assertEqual((report["macos_version"], report["display"]["scale"]), ("26.3", 1))
        self.assertEqual(report["capture_protocol"]["trials_per_tool_per_size_per_build"], 50)
        base = report["capture"]["fresh_base"]
        for size, winshot_median, winshot_p95, apple_median, apple_p95, median_ratio, p95_ratio in [
            ("1920", 19.771, 24.489, 206.639, 214.236, 10.45, 8.75),
            ("800", 12.117, 19.440, 139.402, 143.530, 11.50, 7.38),
        ]:
            with self.subTest(size=size):
                timings = base["measurements"][size]
                ratios = base["apple_to_winshot_ratio"][size]
                for statistic, winshot_expected, apple_expected, ratio_expected in [
                    ("median", winshot_median, apple_median, median_ratio),
                    ("p95", winshot_p95, apple_p95, p95_ratio),
                ]:
                    winshot = timings["winshot"]["elapsed_ms"][statistic]
                    apple = timings["apple"]["elapsed_ms"][statistic]
                    self.assertAlmostEqual(float(winshot), winshot_expected, places=3)
                    self.assertAlmostEqual(float(apple), apple_expected, places=3)
                    self.assertAlmostEqual(float(ratios[statistic]), ratio_expected, places=2)
                    self.assertAlmostEqual(ratios[statistic], apple / winshot, places=6)

        self.assertEqual(report["candidate_patch"]["maximum_png_strip_count_tested"], 64)
        before = base["measurements"]["1920"]["winshot"]
        trial = report["capture"]["round_12_candidate"]["measurements"]["1920"]["winshot"]
        before_encode = float(before["encode_ms"]["median"])
        trial_encode = float(trial["encode_ms"]["median"])
        self.assertAlmostEqual(before_encode, 5.790, places=3)
        self.assertAlmostEqual(trial_encode, 5.269, places=3)
        self.assertAlmostEqual(before_encode - trial_encode, 0.520, places=3)
        self.assertAlmostEqual(float(trial["elapsed_ms"]["p95"] - before["elapsed_ms"]["p95"]), 2.505, places=3)
        self.assertFalse(report["acceptance"]["retained_candidate_code"])
        self.assertFalse(report["acceptance"]["replaced_accepted_observations"])

        package = report["package"]["fresh_base"]
        self.assertEqual(package["bundle"], {
            "logical_bytes": 2521771, "allocated_bytes": 2531328, "executable_bytes": 91824,
        })
        self.assertEqual([row["footprint_end_bytes"] for row in package["idle_windows"]], [10814088, 10830472])
        for metric, expected in [
            ("logical_bundle", 2.88), ("executable", 64.77), ("idle_end_30s", 5.72), ("idle_end_60s", 5.71),
        ]:
            with self.subTest(metric=metric):
                self.assertAlmostEqual(float(package["shottr_to_winshot_ratio"][metric]), expected, places=2)

    def test_m4_round13_verification_preserves_accepted_observations(self):
        macos = scorecard.read(scorecard.CANDIDATE_DIR / "macos-rust-linked.json")
        conformance = macos["round13_m4_conformance"]
        report = scorecard.read(scorecard.CANDIDATE_DIR / "macos-m4-matched.json")["round_13_verification"]
        self.assertEqual((conformance["old_pass_count"], conformance["new_pass_count"], conformance["required"]),
                         (249, 253, 380))
        self.assertEqual(conformance["promoted"], ["CLR-002", "OS-004", "PIN-001", "QAC-010"])
        for feature in conformance["promoted"]:
            self.assertEqual(macos["features"][feature]["status"], "pass")
        self.assertEqual(conformance["base_commit"], report["base_commit"])
        self.assertTrue(report["base_commit"].startswith("519605c7"))
        self.assertIn("Darius (UID 501) owned it", conformance["limitations"][0])

        verification = report["verification"]
        self.assertEqual(conformance["verification"], verification)
        self.assertEqual(verification["rust_release"], {"passed": 127, "failed": 0, "ignored": 0, "warnings": 0})
        self.assertEqual(verification["fixtures"], {"passed": 86, "total": 86, "files": 66})
        for suite, passed, skipped, failed, excluded in [
            ("swift_debug", 271, 16, 0, 0),
            ("swift_release", 271, 16, 0, 0),
            ("swift_release_live", 281, 3, 1, 2),
            ("matched_release_xctest_candidate", 1, 0, 0, 0),
            ("fast_png_unit_tests_release", 6, 0, 0, 0),
        ]:
            with self.subTest(suite=suite):
                tests = verification[suite]
                self.assertEqual((tests["passed"], tests["skipped_by_test"], tests["failed"], tests["warnings"],
                                  len(tests.get("excluded", []))), (passed, skipped, failed, 0, excluded))
        self.assertIn("55.372944 fps", verification["earlier_live_release_attempt"]["notes"][1])
        self.assertEqual(verification["visual_golden_2x"], {
            "passed": 1, "modes": ["loupe", "crosshair", "swatch"],
            "visual_proof_png_dimensions": [840, 720], "physical_retina": False,
        })

        self.assertEqual((report["macos_version"], report["display"]["scale"]), ("26.3", 1))
        self.assertEqual(report["capture_protocol"]["trials_per_tool_per_size_per_build"], 50)
        self.assertEqual(report["capture_protocol"]["warmups_per_tool_per_size_per_build"], 4)
        self.assertIsNone(report["capture"]["fresh_base"])
        capture = report["capture"]["round_13_candidate"]
        for size, winshot_median, winshot_p95, apple_median, apple_p95 in [
            ("1920", "21.308771", "51.6235", "210.622813", "284.72125"),
            ("800", "15.899708", "62.635917", "209.8678125", "272.577166"),
        ]:
            with self.subTest(size=size):
                timings = capture["measurements"][size]
                for statistic, winshot, apple in [
                    ("median", winshot_median, apple_median), ("p95", winshot_p95, apple_p95),
                ]:
                    self.assertEqual(Fraction(timings["winshot"]["elapsed_ms"][statistic]), Fraction(winshot))
                    self.assertEqual(Fraction(timings["apple"]["elapsed_ms"][statistic]), Fraction(apple))
                    self.assertAlmostEqual(
                        Fraction(capture["apple_to_winshot_ratio"][size][statistic]),
                        Fraction(apple) / Fraction(winshot), places=6,
                    )

        package = report["package"]["round_13_candidate"]
        self.assertEqual(package["bundle"], {
            "logical_bytes": 2720907, "allocated_bytes": 2727936, "executable_bytes": 91824,
        })
        self.assertEqual([row["footprint_end_bytes"] for row in package["idle_windows"]], [10764936, 10633864])
        for metric, expected in [
            ("logical_bundle", 2.67), ("allocated_bundle", 2.70), ("executable", 64.77),
            ("idle_end_30s", 15.24), ("idle_end_60s", 15.43),
        ]:
            with self.subTest(metric=metric):
                self.assertAlmostEqual(float(package["shottr_to_winshot_ratio"][metric]), expected, places=2)
        self.assertTrue(report["acceptance"]["retained_candidate_code"])
        self.assertFalse(report["acceptance"]["replaced_accepted_observations"])

    def test_m4_round14_verification_preserves_accepted_observations(self):
        macos = scorecard.read(scorecard.CANDIDATE_DIR / "macos-rust-linked.json")
        conformance = macos["round14_m4_conformance"]
        report = scorecard.read(scorecard.CANDIDATE_DIR / "macos-m4-matched.json")["round_14_verification"]
        self.assertEqual((conformance["old_pass_count"], conformance["new_pass_count"], conformance["required"]),
                         (253, 269, 380))
        self.assertEqual(conformance["promoted"], [
            "CAP-013", "CAP-014", "CAP-028", "CFG-057", "CFG-058", "CFG-063", "CFG-064", "CFG-077",
            "CFG-085", "HIS-009", "HIS-010", "QAC-013", "QAC-014", "QAC-015", "REC-016", "VID-009",
        ])
        for feature in conformance["promoted"]:
            self.assertEqual(macos["features"][feature]["status"], "pass")
        for key in ("base_commit", "tested_commit", "verification"):
            self.assertEqual(conformance[key], report[key])

        verification = report["verification"]
        self.assertEqual(verification["rust_release"], {"passed": 127, "failed": 0, "ignored": 0, "warnings": 0})
        self.assertEqual(verification["fixtures"], {"passed": 86, "total": 86, "files": 66})
        for suite, passed, skipped, failed, excluded in [
            ("swift_debug", 283, 19, 0, 0),
            ("swift_release", 283, 19, 0, 0),
            ("swift_release_live", 295, 3, 1, 3),
            ("matched_release_xctest", 1, 0, 0, 0),
        ]:
            with self.subTest(suite=suite):
                tests = verification[suite]
                self.assertEqual((tests["passed"], tests["skipped_by_test"], tests["failed"], tests["warnings"],
                                  len(tests.get("excluded", []))), (passed, skipped, failed, 0, excluded))
        self.assertEqual(Fraction(report["recorder_investigation"]["round_14_live_fps"]), Fraction("52.989132"))
        visual = verification["visual_golden_2x"]
        self.assertEqual(visual["test_ids"], ["CAP-013", "CAP-014", "CAP-028", "REC-016"])
        self.assertFalse(visual["physical_retina"])
        computer_use = verification["computer_use"]
        self.assertEqual(computer_use["status"], "blocked_preflight")
        self.assertEqual(computer_use["listed_cases_including_cleanup"], 65)
        self.assertFalse(computer_use["live_eval_run"])

        self.assertEqual((report["macos_version"], report["display"]["scale"]), ("26.3", 1))
        self.assertEqual(report["capture_protocol"]["trials_per_tool_per_size"], 50)
        self.assertEqual(report["capture_protocol"]["warmups_per_tool_per_size"], 4)
        capture = report["capture"]["round_14_candidate"]
        for size, winshot_median, winshot_p95, apple_median, apple_p95 in [
            ("1920", "19.901542", "51.802208", "263.24316650000003", "330.233625"),
            ("800", "14.2719165", "50.962209", "199.505521", "268.358625"),
        ]:
            with self.subTest(size=size):
                timings = capture["measurements"][size]
                for statistic, winshot, apple in [
                    ("median", winshot_median, apple_median), ("p95", winshot_p95, apple_p95),
                ]:
                    self.assertEqual(Fraction(timings["winshot"]["elapsed_ms"][statistic]), Fraction(winshot))
                    self.assertEqual(Fraction(timings["apple"]["elapsed_ms"][statistic]), Fraction(apple))
                    self.assertAlmostEqual(
                        Fraction(capture["apple_to_winshot_ratio"][size][statistic]),
                        Fraction(apple) / Fraction(winshot), places=6,
                    )

        package = report["package"]["round_14_candidate"]
        self.assertEqual(package["bundle"], {
            "logical_bytes": 2754763, "allocated_bytes": 2760704, "executable_bytes": 92064,
        })
        self.assertEqual([row["footprint_end_bytes"] for row in package["idle_windows"]], [10732168, 10601096])
        for metric, expected in [
            ("logical_bytes", 2.64), ("allocated_bytes", 2.67), ("executable_bytes", 64.60),
            ("idle_end_30s", 15.29), ("idle_end_60s", 15.48),
        ]:
            with self.subTest(metric=metric):
                self.assertAlmostEqual(float(package["shottr_to_winshot_ratio"][metric]), expected, places=2)
        self.assertFalse(report["acceptance"]["bundle_no_regression_vs_accepted"])
        self.assertTrue(report["acceptance"]["idle_end_no_regression_vs_accepted"])
        self.assertFalse(report["acceptance"]["replaced_accepted_observations"])

    def write_native_benchmark(self):
        native = self.directory / "native-baseline.json"
        native.write_text(json.dumps({
            "timestamp_utc": "2026-12-20T02:36:57Z",
            "machine": {"Model": "XPS"},
            "windows": {"version": "26H2", "build": "26300"},
            "gpu": ["Intel Arc"],
            "build": {"bytes": 375808, "runtime": "MT", "optimize": "Size"},
            "startup": {"ready": {"median_ms": 93.2122, "p95_ms": 117.5984}},
            "idle": {"private_bytes": 6266880, "working_set_bytes": 19243008, "cpu_percent_of_one_core": 0},
        }), encoding="utf-8")
        return native

    def test_raw_windows_baseline_is_discovered_without_claiming_parity(self):
        native = self.write_native_benchmark()
        with (
            patch.object(scorecard, "CANDIDATE_PATHS", ((native, "windows"),)),
            patch.object(scorecard, "CANDIDATE_DIR", self.directory / "candidates"),
        ):
            results, _, _, _, _ = self.inputs()
        report = results["windows"]
        self.assertEqual(report["sources"], [native.relative_to(scorecard.REPO).as_posix()])
        self.assertEqual(report["observations"]["executable_size"]["value_exact"], "375808")
        self.assertEqual(Fraction(report["observations"]["ready_p95"]["value_exact"]), Fraction("117.5984"))
        self.assertNotIn("features", report)
        self.assertNotIn("metrics", report)

    def test_schema_candidate_takes_precedence_over_raw_windows_baseline(self):
        native = self.write_native_benchmark()
        self.report("fixture", 10)
        with (
            patch.object(scorecard, "CANDIDATE_PATHS", ((native, "windows"),)),
            patch.object(scorecard, "CANDIDATE_DIR", self.directory / "candidates"),
        ):
            results, _, _, _, _ = self.inputs()
        self.assertEqual(results["windows"]["version"], "fixture")
        self.assertEqual(results["windows"]["sources"], [self.candidate.relative_to(scorecard.REPO).as_posix()])

    def test_bad_schema_candidate_still_raises(self):
        native = self.write_native_benchmark()
        self.candidate.write_text(json.dumps({"schema_version": 2, "platform": "windows"}), encoding="utf-8")
        with (
            patch.object(scorecard, "CANDIDATE_PATHS", ((native, "windows"),)),
            patch.object(scorecard, "CANDIDATE_DIR", self.directory / "candidates"),
        ):
            with self.assertRaisesRegex(ValueError, "expected schema_version 1"):
                self.inputs()


if __name__ == "__main__":
    unittest.main()
