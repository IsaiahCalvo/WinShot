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
        self.assertEqual(observations["macos"]["xctests_passed"]["value_exact"], "231")
        self.assertEqual(observations["macos"]["xctests_total"]["value_exact"], "245")
        self.assertEqual(observations["macos"]["expanded_size"]["value_exact"], "2419868")
        self.assertEqual(observations["macos"]["allocated_size"]["value_exact"], "2428928")
        self.assertEqual(observations["macos"]["shared_fixtures_passed"]["value_exact"], "86")
        self.assertEqual(observations["macos"]["rust_release_tests_passed"]["value_exact"], "127")
        self.assertEqual(observations["macos"]["rust_release_tests_total"]["value_exact"], "127")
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
        for build, passed in [("standalone", "142"), ("linked", "193")]:
            self.assertEqual(observations["windows"][f"self_test_passed_{build}_round10"]["value_exact"], passed)
            self.assertEqual(observations["windows"][f"self_test_total_{build}_round10"]["value_exact"], passed)
        rust = scorecard.read(scorecard.CANDIDATE_DIR / "rust-core.json")
        windows = scorecard.read(scorecard.CANDIDATE_DIR / "windows-native-wave4.json")
        release_tests = observations["rust"]["rust_release_tests_passed"]["value_exact"]
        self.assertEqual(int(release_tests), rust["observations"]["rust_release_tests_passed"]["value"])
        self.assertEqual(release_tests, "119")
        mapped = sum(feature["status"] == "pass" for feature in rust["features"].values())
        self.assertEqual(mapped, 102)
        self.assertEqual(rust["scorecard_validation"]["mapped_fixture_feature_ids"], mapped)
        native_mapped = sum(feature["status"] == "pass" for feature in windows["features"].values())
        self.assertEqual(native_mapped, 145)
        self.assertEqual(windows["round10_conformance"]["rust_workspace_release_tests"], 129)
        self.assertEqual(windows["round10_conformance"]["shared_fixture_cases"], 86)
        for platform, passed, required in [("rust", 102, 102), ("macos", 215, 380), ("windows", 145, 380)]:
            conformance = score["conformance"][platform]
            self.assertEqual((conformance["passed"], conformance["required"]), (passed, required))
        for platform, expected in [("windows", 57), ("macos", 57)]:
            fixtures = sum(
                row["status"] == "pass" and row["eval_type"] == scorecard.FIXTURE
                for row in inputs[0][platform]["features"].values()
            )
            self.assertEqual(fixtures, expected)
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
        m4_round = scorecard.read(scorecard.CANDIDATE_DIR / "macos-m4-matched.json")["round_10_verification"]
        live_tests = m4_round["verification"]["swift_release_live"]
        self.assertEqual((live_tests["passed"], live_tests["skipped_by_test"], len(live_tests["excluded"]),
                          live_tests["failed"]), (210, 1, 2, 0))
        self.assertFalse(m4_round["acceptance"]["replaced_accepted_observations"])
        for peer, build, metric, ratio, status in [
            ("cleanshot-x", "candidate", "expanded_size", 31.79, "pass"),
            ("cleanshot-x", "candidate", "allocated_size", 31.84, "pass"),
            ("cleanshot-x", "candidate", "idle_footprint", 18.16, "pass"),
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
