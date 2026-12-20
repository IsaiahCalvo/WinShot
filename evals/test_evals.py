"""Independent scoring and fixture consistency checks."""

from decimal import Decimal
import json
from fractions import Fraction
import struct
import unittest
import zipfile
import zlib

import fixture_vectors
import scorecard


def vectors(name):
    return json.loads((fixture_vectors.ROOT / name).read_text(encoding="utf-8"))


def png(spec):
    data = (fixture_vectors.ROOT / spec["path"]).read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    assert fixture_vectors.digest(data) == spec["png_sha256"]
    offset, packed = 8, bytearray()
    while offset < len(data):
        size, kind = struct.unpack_from(">I4s",data,offset)
        payload = data[offset+8:offset+8+size]
        assert zlib.crc32(kind+payload) == struct.unpack_from(">I",data,offset+8+size)[0]
        offset += 12+size
        if kind == b"IHDR":
            width,height,*form = struct.unpack(">IIBBBBB",payload)
            assert [width,height] == spec["size"] and form == [8,2,0,0,0]
        if kind == b"IDAT":
            packed.extend(payload)
        if kind == b"IEND":
            assert offset == len(data)
            break
    raw = zlib.decompress(packed)
    stride = 3*width+1
    assert len(raw) == stride*height and all(raw[i] == 0 for i in range(0,len(raw),stride))
    rows = [raw[i+1:i+stride] for i in range(0,len(raw),stride)]
    assert fixture_vectors.digest(b"".join(rows)) == spec["rgb_sha256"]
    return rows


class Fixtures(unittest.TestCase):
    def test_contract_references(self):
        contract = scorecard.read(scorecard.CONTRACT)
        features = scorecard.validate_contract(contract)
        for feature in features.values():
            self.assertIn(feature["owner"],["rust-core","native-shell","hybrid"])
            for key in ("windows_status","macos_status","rust_core_status"):
                self.assertIn(feature[key],contract["status_policy"])
            self.assertTrue(feature["acceptance_criteria"])
            self.assertEqual(feature["target_metric"]["pass_percent"],100)
            for ref in feature["source_refs"]+feature.get("fixture_refs",[]):
                self.assertTrue((scorecard.REPO/ref).exists(),ref)
        for surface in ("cli_routes","shortcut_routes"):
            self.assertLessEqual(set(contract["audit"][surface].values()),features.keys())
        settings = contract["audit"]["settings"]
        self.assertEqual(set(settings["runtime_property_routes"]),set(settings["runtime_properties"]))
        for prop,key in settings["runtime_property_routes"].items():
            self.assertEqual(features[key]["settings_property"],prop)

    def test_scrolling_overlaps_and_expected_pixels(self):
        for case in vectors("scroll-vectors/vectors.json")["cases"]:
            with self.subTest(case=case["id"]):
                frames = [png(spec) for spec in case["frames"]]
                if case["expect_outcome"] == "refused-ambiguous":
                    self.assertIsNone(case["expect_stitched"])
                    for shift in case["candidate_displacements"]:
                        self.assertEqual(frames[0][shift:],frames[1][:-shift])
                    continue
                expected = png(case["expect_stitched"])
                _,header,width,height = case["moving_content_rect_xywh"]
                coordinates = {}
                for offset, frame in zip(case["expect_offsets"], frames):
                    for y,row in enumerate(frame[header:header+height],start=header):
                        for x in range(width):
                            key = (x+offset,y) if case["axis"]=="horizontal" else (x,y+offset)
                            value = row[3*x:3*x+3]
                            self.assertEqual(coordinates.setdefault(key,value),value)
                    for y in range(header):
                        self.assertEqual(frame[y][:width*3],expected[y])
                self.assertEqual(len(coordinates),len(expected)*len(expected[0])//3-header*width)
                for (x,y),value in coordinates.items():
                    self.assertEqual(value,expected[y][3*x:3*x+3])

    def test_recording_aspects_and_display_edges(self):
        rows = [row for row in vectors("geometry-vectors.json")["cases"] if row["operation"]=="recording-aspect"]
        self.assertEqual(len(rows),14)
        for row in rows:
            x,y,w,h = row["expect_xywh"]
            bx,by,bw,bh = row["bounds_xywh"]
            self.assertTrue(bx<=x<x+w<=bx+bw and by<=y<y+h<=by+bh,row["id"])
            if row["ratio"] is None:
                self.assertEqual(row["expect_xywh"],row["region_xywh"])
            else:
                aspect = Fraction(*row["ratio"])
                self.assertTrue(round(w/aspect)==h or round(h*aspect)==w,row["id"])

    def test_project_source_is_private_and_flattened_blackout_is_opaque(self):
        root = fixture_vectors.ROOT
        manifest = vectors("project-v1-vectors.json")
        archive = manifest["archive"]
        path = root/archive["path"]
        self.assertEqual(fixture_vectors.digest(path.read_bytes()),archive["sha256"])
        with zipfile.ZipFile(path) as bundle:
            self.assertIsNone(bundle.testzip())
            self.assertEqual(bundle.namelist(),archive["entries"])
            for member in bundle.namelist():
                self.assertEqual(bundle.read(member),(path.parent/member).read_bytes())
        project = json.loads((root/manifest["annotations"]).read_bytes())
        self.assertEqual(project["version"],1)
        load, growth, flatten = manifest["cases"]
        self.assertEqual([row["type"] for row in project["annotations"]],load["expect_annotation_types"])
        self.assertEqual([row["z"] for row in project["annotations"]],load["expect_z_order"])
        self.assertEqual([row["image"] for row in project["annotations"] if row["type"]=="image"],
                         load["expect_image_indices"])
        self.assertEqual(png(manifest["embedded"][0])[0][:3],b"\x00\x00\x82")
        source, flat = png(manifest["source"]), png(flatten["expect_image"])
        x,y,w,h = flatten["expect_blackout_xywh"]
        self.assertNotEqual(source[y][3*x:3*x+3],b"\x00"*3)
        for row,(before,after) in enumerate(zip(source,flat)):
            self.assertEqual(after,before[:3*x]+b"\x00"*(3*w)+before[3*(x+w):] if y<=row<y+h else before)
        self.assertEqual(growth["expect_canvas_sequence_xywh"],[[-43,-31,235,159],[0,0,192,128]]*2)

    def test_qr_rotations_and_quiet_zone(self):
        cases = vectors("qr-vectors/vectors.json")["cases"]
        reference = [row[::3] for row in png(cases[0]["image"])]
        for case in cases[:4]:
            pixels = [row[::3] for row in png(case["image"])]
            self.assertEqual(pixels,reference)
            self.assertTrue(all(pixel==255 for row in pixels[:24] for pixel in row))
            reference = [bytes(row) for row in zip(*reversed(reference))]
        self.assertTrue(all(pixel==255 for row in png(cases[-1]["image"]) for pixel in row))

    def test_timing(self):
        for case in vectors("gif-timing-vectors.json")["cases"]:
            if case["operation"]=="encode-delay":
                intervals = ([100/case["fps"]]*case["frames"] if case["fps"]
                             else [case["source_cs"][i] for i in case["order"]])
                elapsed, last, delays = 0,0,[]
                for value in intervals:
                    elapsed += max(2,min(65535,value/case["speed"]))
                    current = int(elapsed+0.5)
                    delays.append(current-last)
                    last = current
                self.assertEqual(delays,case["expect_cs"],case["id"])
                self.assertEqual(last,case["expect_total_cs"],case["id"])


class Scorecard(unittest.TestCase):
    @staticmethod
    def report(value, *, profile="matched", environment="rig", attempts=300, successes=300, corrupt=0):
        return {"version":"test","environment":environment,
                "features":{"CAP-001":{"status":"pass"}},
                "metrics":{"startup":{"profile":profile,"evidence":"trace","valid":True,
                                     "unit":"ms","statistic":"p95","value":value},
                           "scrolling_reliability":{"profile":profile,"evidence":"run","valid":True,
                                                    "unit":"failure_rate","statistic":"proportion",
                                                    "attempts":attempts,"successes":successes,"silent_corruptions":corrupt}}}

    def compare(self,left,right,metric="startup"):
        return scorecard.compare(metric,left,right,["CAP-001"],True)

    def test_exact_threshold_and_direction(self):
        exact = self.compare(self.report(Decimal("0.031")),self.report(Decimal("0.31")))
        self.assertEqual((exact["status"],exact["ratio_exact"]),("pass","10"))
        below = self.compare(self.report(Decimal("0.03100000000001")),self.report(Decimal("0.31")))
        self.assertEqual(below["status"],"fail")
        self.assertEqual(self.compare(self.report(2),self.report(1))["change"],"regressed")

    def test_missing_and_mismatched_inputs_cannot_pass(self):
        for other in (None,self.report(100,profile="other"),self.report(100,environment="other"),self.report(0)):
            self.assertEqual(self.compare(self.report(1),other)["status"],"blocked")

    def test_scroll_directions_and_failed_outputs(self):
        finite = self.compare(self.report(1,successes=297),self.report(1,successes=270),"scrolling_reliability")
        self.assertEqual(finite["ratio_exact"],"10")
        perfect = self.compare(self.report(1),self.report(1),"scrolling_reliability")
        self.assertEqual(perfect["ratio_exact"],"1")
        observed = self.compare(self.report(1),self.report(1,successes=297),"scrolling_reliability")
        self.assertEqual(observed["ratio_exact"],"infinite")
        corrupt = self.compare(self.report(1,successes=299,corrupt=1),self.report(1),"scrolling_reliability")
        self.assertEqual(corrupt["status"],"blocked")

    def test_parity_uses_same_contract_and_nonzero_peer_coverage(self):
        report = self.report(1)
        partial = self.report(1)
        partial["features"] = {"CAP-001":{"status":"unsupported"}}
        self.assertEqual(self.compare(report, partial, "feature_parity")["status"],"blocked")
        conformance = scorecard.feature_results(report,["CAP-001","CAP-002"])
        self.assertEqual((conformance["status"],conformance["passed"]),("blocked",1))

    def test_regression_rejects_feature_loss_and_slower_metric(self):
        previous,current = self.report(10),self.report(11)
        current["features"] = {}
        required = {"windows":["CAP-001"]}
        candidate = {"windows":scorecard.feature_results(current, required["windows"])}
        result = scorecard.regression({"windows":current},{"windows":previous},candidate,required)
        self.assertEqual(result["lost_features"]["windows"],["CAP-001"])
        self.assertEqual(result["metrics"]["windows"]["startup"]["status"],"fail")
        self.assertEqual(result["status"],"fail")


if __name__ == "__main__":
    unittest.main()
