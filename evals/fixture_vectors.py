"""Build or check the language-neutral WinShot X conformance fixtures."""

import argparse
import colorsys
import hashlib
import io
import json
from pathlib import Path
import struct
import zipfile
import zlib


ROOT = Path(__file__).resolve().parent / "fixtures"
FILES = {}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def document(path, cases, **metadata):
    data = {"schema_version": 1, **metadata, "cases": cases}
    FILES[path] = (json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode("utf-8")


def chunk(name, data):
    return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))


def image(path, width, height, pixel):
    rgb = bytes(channel for y in range(height) for x in range(width) for channel in pixel(x, y))
    stride = width * 3
    scanlines = b"".join(b"\0" + rgb[start:start + stride] for start in range(0, len(rgb), stride))
    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(scanlines, level=0)) + chunk(b"IEND", b""))
    FILES[path] = png
    return {"path": path, "size": [width, height], "png_sha256": digest(png), "rgb_sha256": digest(rgb)}


def geometry():
    cases = [
        {"id": "negative-origin-primary-join", "operation": "monitor-crop",
         "desktop_xywh": [-1600, -200, 3520, 1280],
         "desktop_crop_xywh": [-12, 24, 22, 13], "expect_bitmap_xywh": [1588, 224, 22, 13]},
        {"id": "retina-with-negative-origin", "operation": "monitor-logical-to-physical",
         "monitor_origin_px": [-2880, -180], "scale": [2, 1], "local_logical_xywh": [12, 15, 40, 20],
         "expect_desktop_px_xywh": [-2856, -150, 80, 40]},
        {"id": "windows-150-percent", "operation": "monitor-logical-to-physical",
         "monitor_origin_px": [1920, -300], "scale": [3, 2], "local_logical_xywh": [8, 14, 36, 22],
         "expect_desktop_px_xywh": [1932, -279, 54, 33]},
        {"id": "retina-downscale-ties-even", "operation": "downscale",
         "source_size": [301, 303], "scale": [2, 1], "expect_size": [150, 152], "expect_changed": True},
        {"id": "windows-150-downscale", "operation": "downscale",
         "source_size": [300, 156], "scale": [3, 2], "expect_size": [200, 104], "expect_changed": True},
        {"id": "native-scale", "operation": "downscale",
         "source_size": [301, 303], "scale": [1, 1], "expect_size": [301, 303], "expect_changed": False},
    ]
    source = [[0, 1, 2, 3], [10, 11, 12, 13], [20, 21, 22, 23]]
    for label, crop, expected in [
        ("half-open-interior", [1, 0, 2, 2], [[1, 2], [11, 12]]),
        ("last-pixel", [3, 2, 1, 1], [[23]]),
        ("full-grid", [0, 0, 4, 3], source),
    ]:
        cases.append({"id": label, "operation": "crop", "source": source, "crop_xywh": crop,
                      "expect_pixels": expected})
    for label, key, shift, control, start, expected in [
        ("one-left", "Left", False, False, [-29, 4, 20, 12], [-30, 4, 20, 12]),
        ("one-right", "Right", False, False, [-29, 4, 20, 12], [-28, 4, 20, 12]),
        ("one-up", "Up", False, False, [-29, 4, 20, 12], [-29, 3, 20, 12]),
        ("one-down", "Down", False, False, [-29, 4, 20, 12], [-29, 5, 20, 12]),
        ("shift-down", "Down", True, False, [-29, 4, 20, 12], [-29, 14, 20, 12]),
        ("ctrl-right", "Right", False, True, [-29, 4, 20, 12], [-29, 4, 21, 12]),
        ("grow-all", "]", False, False, [-29, 4, 20, 12], [-30, 3, 22, 14]),
        ("clamp-left", "Left", False, False, [-100, 4, 20, 12], [-100, 4, 20, 12]),
        ("clamp-minimum-width", "Left", False, True, [-29, 4, 1, 12], [-29, 4, 1, 12]),
    ]:
        cases.append({"id": label, "operation": "nudge", "key": key, "shift": shift, "control": control,
                      "bounds_xywh": [-100, -50, 200, 100], "region_xywh": start, "expect_xywh": expected})
    ratios = [
        ("Freeform", None, [-80, 15, 160, 100]),
        ("1:1", [1, 1], [-80, -15, 160, 160]), ("5:4", [5, 4], [-80, 1, 160, 128]),
        ("4:3", [4, 3], [-80, 5, 160, 120]), ("7:5", [7, 5], [-80, 8, 160, 114]),
        ("3:2", [3, 2], [-80, 12, 160, 107]), ("16:10", [16, 10], [-80, 15, 160, 100]),
        ("16:9", [16, 9], [-80, 20, 160, 90]), ("1.85:1", [185, 100], [-80, 22, 160, 86]),
        ("2.35:1", [235, 100], [-80, 31, 160, 68]), ("4:5", [4, 5], [-80, -40, 160, 200]),
        ("3:4", [3, 4], [-80, -53, 160, 213]), ("2:3", [2, 3], [-80, -80, 160, 240]),
        ("9:16", [9, 16], [-28, 15, 56, 100]),
    ]
    for index, (name, ratio, expected) in enumerate(ratios):
        cases.append({"id": f"aspect-{index:02}", "operation": "recording-aspect", "preset": name,
                      "ratio": ratio, "region_xywh": [-80, 15, 160, 100],
                      "bounds_xywh": [-240, -100, 480, 260], "expect_xywh": expected})
    document("geometry-vectors.json", cases, rectangle="xywh; origin included, right and bottom excluded",
             scale="physical pixels per logical unit; a ratio is [numerator, denominator]",
             coordinate_system="top-left origin and y grows downward, after native coordinate normalization")


P3_TO_SRGB = (
    (1.224940176, -0.224940176, 0.0),
    (-0.042056955, 1.042056955, 0.0),
    (-0.019637555, -0.078636046, 1.098273601),
)


def linear(v):
    return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4


def encoded(v):
    v = max(0, min(1, v))
    return 12.92 * v if v <= 0.0031308 else 1.055 * v ** (1 / 2.4) - 0.055


def half_up(value):
    return int(value + 0.5)


def color():
    cases = []
    for name, space, components in [
        ("black", "srgb", [0, 0, 0]), ("white", "srgb", [1, 1, 1]),
        ("red", "srgb", [1, 0, 0]), ("green", "srgb", [0, 1, 0]), ("blue", "srgb", [0, 0, 1]),
        ("gray-128", "srgb", [128/255] * 3), ("mixed", "srgb", [51/255, 102/255, 153/255]),
        ("hue-wrap", "srgb", [1, 0, 1/255]),
        ("p3-red-clips", "display-p3", [1, 0, 0]),
        ("p3-orange-clips", "display-p3", [1, .5, 0]),
        ("p3-muted", "display-p3", [.65, .4, .25]), ("p3-neutral", "display-p3", [.5, .5, .5]),
    ]:
        converted = components
        if space == "display-p3":
            converted = [encoded(sum(coefficient * linear(v) for coefficient, v in zip(row, components)))
                         for row in P3_TO_SRGB]
        r, g, b = [half_up(v * 255) for v in converted]
        h, l, s = colorsys.rgb_to_hls(r/255, g/255, b/255)
        k = 1 - max(r, g, b)/255
        cmy = [0, 0, 0] if k == 1 else [(max(r, g, b) - channel) / max(r, g, b) for channel in [r, g, b]]
        c, m, y, k = [half_up(v * 100 + 1e-12) for v in [*cmy, k]]
        cases.append({"id": name, "input_space": space, "input_components": components,
                      "expect_preserved_input_components": components, "expect_srgb_encoded": converted,
                      "expect_rgb8": [r, g, b], "expect_hex": f"#{r:02X}{g:02X}{b:02X}",
                      "expect_rgb": f"rgb({r}, {g}, {b})",
                      "expect_hsl": f"hsl({half_up(360*h) % 360}, {half_up(100*s)}%, {half_up(100*l)}%)",
                      "expect_cmyk_percent": [c, m, y, k], "expect_cmyk": f"cmyk({c}%, {m}%, {y}%, {k}%)"})
    document("color-vectors.json", cases, srgb_encoded_tolerance=0.000002, p3_to_linear_srgb=P3_TO_SRGB,
             policy="D65; transfer-decode P3, matrix to linear sRGB, clip and encode. HEX/RGB/HSL/CMYK derive from RGB8 with half-up rounding. CMYK is device-independent arithmetic reference, not a press ICC profile.")


def project():
    folder = "project-v1-sample/"
    entries = []

    def mark(kind, **properties):
        entries.append({"type": kind, "z": len(entries)+1, "tx": 0, "ty": 0, "angle": 0, **properties})

    mark("freehand", points=[[8, 13], [15, 10], [25, 17], [36, 16]], color="#FF203050", thickness=3)
    mark("highlighter", points=[[22, 28], [37, 25], [46, 31], [62, 25]], color="#80FFD020", thickness=8)
    mark("rectangle", rect=[65, 8, 25, 20], color="#FF442288", fillColor="#40776655", thickness=2)
    mark("ellipse", rect=[100, 8, 24, 20], color="#FF224488", thickness=2)
    mark("polygon", points=[[132, 8], [156, 12], [145, 29]], color="#FF882255", thickness=2)
    mark("polyline", points=[[127, 40], [145, 44], [170, 40]], color="#FFAA6622", thickness=2,
         polylineCurved=True, polylineCurveControls=[{"outX": 6, "outY": 0, "inX": 0, "inY": 0},
                                             {"outX": 6, "outY": -1, "inX": -6, "inY": 0},
                                             {"outX": 0, "outY": 0, "inX": -6, "inY": 0}])
    mark("arrow", points=[[12, 42], [63, 56]], mid=[34, 60], color="#FF124CAD", thickness=2, head="solidTriangle")
    mark("rectangle", rect=[70, 42, 42, 26], color="#FFBB2255", thickness=2,
         lineStyle="cloud", cloudIntensity=2, seed=17)
    mark("callout", points=[[20, 70], [45, 92], [58, 92]], rect=[58, 82, 56, 24],
         color="#FF112233", fillColor="#FFFFFFFF", thickness=2, fontSize=12, text="Review")
    mark("step", points=[[139, 67]], number=3, seriesId="blue", seriesStart=3, createdAt=100,
         pointerAngle=45, color="#FF2255AA", thickness=19)
    rect = [132, 84, 38, 22]
    mark("redact", rect=rect, style="BlackOut", strength=45, seed=303)
    mark("image", rect=[-27, -15, 18, 12], image=0, alpha=1, locked=False)
    FILES[folder+"annotations.json"] = (json.dumps({"version": 1, "annotations": entries}, indent=2) + "\n").encode()

    def source(x, y):
        return (20+(3*x+y)%211, 10+(2*y+x)%223, 12+(x^y)%207)

    source_image = image(folder+"source.png", 192, 128, source)
    embedded = image(folder+"images/0.png", 18, 12, lambda x, y: (8*x, 17*y, 130))
    x0, y0, w, h = rect
    flattened = image(folder+"blackout-expected.png", 192, 128,
                      lambda x, y: (0, 0, 0) if x0 <= x < x0+w and y0 <= y < y0+h else source(x, y))
    archive = io.BytesIO()
    members = ["source.png", "annotations.json", "images/0.png"]
    with zipfile.ZipFile(archive, "w") as bundle:
        for member in members:
            info = zipfile.ZipInfo(member, (2020, 1, 1, 0, 0, 0))
            info.create_system = 0
            bundle.writestr(info, FILES[folder+member])
    archive_path = folder+"annotation-suite.winshot"
    FILES[archive_path] = archive.getvalue()
    document("project-v1-vectors.json", [
        {"id":"project-load-roundtrip", "operation":"load-save-reload", "expect_annotation_types":[a["type"] for a in entries],
         "expect_z_order":[a["z"] for a in entries], "expect_image_indices":[0], "expect_json_semantics":"exact",
         "expect_editable_redact_source_sample":{"xy":[x0,y0],"rgb":source(x0,y0)}},
        {"id":"grow-then-shrink", "operation":"open-delete-last-undo-redo",
         "expect_canvas_sequence_xywh":[[-43,-31,235,159],[0,0,192,128],[-43,-31,235,159],[0,0,192,128]],
         "expect_origin_unchanged":[0,0], "annotation_margin_px":16},
        {"id":"irreversible-blackout", "operation":"flatten-source-with-only-redact-mark", "redact_z":11,
         "expect_blackout_xywh":rect, "expect_image":flattened, "expect_alpha":255,
         "expect_no_extra_payload":["layers","source bitmap","thumbnails","unmasked alternative encodings"]},
    ], archive={"path":archive_path,"sha256":digest(archive.getvalue()),"entries":members},
        annotations=folder+"annotations.json", source=source_image, embedded=[embedded],
        image_comparison="Compare dimensions and decoded row-major RGB hashes. PNG hashes verify the distributed bytes.")


def scroll():
    folder = "scroll-vectors/"
    cases = []
    for name, axis, offsets, header, sidebar, ambiguous in [
        ("vertical", "vertical", [0, 29, 58, 84], 0, 0, False),
        ("upward", "vertical", [84, 57, 27, 0], 0, 0, False),
        ("horizontal", "horizontal", [0, 32, 67, 95], 0, 0, False),
        ("sticky-header", "vertical", [0, 27, 53, 80], 9, 0, False),
        ("animated-sidebar", "vertical", [0, 31, 60, 86], 0, 12, False),
        ("lazy-load", "vertical", [0, 30, 30, 30, 56, 82], 0, 0, False),
        ("reversal", "vertical", [0, 28, 56, 28, 56, 84], 0, 0, False),
        ("horizontal-reversal", "horizontal", [0, 32, 64, 32, 64, 96], 0, 0, False),
        ("ambiguous-refusal", "vertical", [0, 21, 42], 0, 0, True),
    ]:
        width, height = 96, 72
        item = folder+name+"/"
        frames = []

        def content(x, y):
            if ambiguous:
                y %= 7
            return ((91*x+53*y)%251, (87*y+13*x*x+11*x)%253, (41*(x^y)+y*y)%255)

        def banner(x, y):
            return (240-(x%19), 19+y, 42+(x%7))

        def frame(x, y, offset, index):
            if y < header:
                return banner(x,y)
            if x >= width-sidebar:
                return ((x+23*index)%255, (y*7+31*index)%255, 120)
            return content(x+offset, y) if axis == "horizontal" else content(x, y-header+offset)

        for index, offset in enumerate(offsets):
            frames.append({**image(item+f"frame-{index:02}.png", width, height,
                                   lambda x,y: frame(x,y,offset,index)), "timestamp_ms":index*200})
        expected = None
        if not ambiguous:
            expected = image(item+"stitched.png", width-sidebar+(max(offsets) if axis=="horizontal" else 0),
                             height+(max(offsets) if axis=="vertical" else 0),
                             lambda x,y: banner(x,y) if y < header else content(x,y-header))
        cases.append({"id":name,"axis":axis,
                      "initial_direction":"reverse" if name == "upward" else "forward",
                      "frames":frames, "moving_content_rect_xywh":[0,header,width-sidebar,height-header],
                      "expect_offsets":None if ambiguous else offsets,
                      "expect_relative_displacements":None if ambiguous else [b-a for a,b in zip(offsets,offsets[1:])],
                      "expect_outcome":"refused-ambiguous" if ambiguous else "complete",
                      "expect_stitched":expected,
                      "candidate_displacements":[14,21,28] if ambiguous else None})
    document(folder+"vectors.json", cases,
             policy="Do not feed expect_* values to the matcher. The content rectangle names the controlled viewport; it excludes animated chrome. Keep the leading sticky header once. Refusal never emits a complete image.",
             comparison="Compare decoded row-major RGB SHA-256 and dimensions. PNG hashes identify fixture bytes.")


QR = """111111100101101111111
100000101101001000001
101110101100101011101
101110100101001011101
101110101000101011101
100000101001101000001
111111101010101111111
000000001111100000000
110100110110001110110
001111010110000001111
111101100000101010111
101010011101010111000
010101101010110110100
000000001101011000110
111111101010000101011
100000100011101000101
101110100011001100101
101110101000001001011
101110100000101011101
100000101001000100001
111111101101110001000""".splitlines()


def qr():
    cases = []
    matrix = QR
    modules = len(matrix)
    quiet, scale = 4, 6
    size = (modules + 2*quiet)*scale
    for angle in range(0, 360, 90):
        def pixel(x,y):
            x, y = x//scale-quiet, y//scale-quiet
            black = 0 <= x < modules and 0 <= y < modules and matrix[y][x] == "1"
            return (0, 0, 0) if black else (255, 255, 255)

        cases.append({"id":f"rotation-{angle}","clockwise_degrees":angle,"expect_text":"WINSHOT-X-QR-01",
                      "image":image(f"qr-vectors/qr-{angle:03}.png", size, size, pixel)})
        matrix = ["".join(column) for column in zip(*reversed(matrix))]
    cases.append({"id":"blank","expect_text":None,
                  "image":image("qr-vectors/blank.png",size,size,lambda x,y:(255,255,255))})
    document("qr-vectors/vectors.json", cases, quiet_zone_modules=quiet, pixels_per_module=scale)


def gif():
    cases = [
        {"id":"single", "operation":"ping-pong", "first":4,"last":4,"expect_order":[4]},
        {"id":"two", "operation":"ping-pong","first":2,"last":3,"expect_order":[2,3]},
        {"id":"three", "operation":"ping-pong","first":1,"last":3,"expect_order":[1,2,3,2]},
        {"id":"five", "operation":"ping-pong","first":4,"last":8,"expect_order":[4,5,6,7,8,7,6,5]},
        {"id":"inclusive-trim","operation":"trim","first":3,"last":6,"expect_order":[3,4,5,6]},
        {"id":"odd-centered-crop","operation":"crop-scale","source_size":[203,101],"ratio":[1,1],
         "scale":0.5,"expect_crop_xywh":[51,0,101,101],"expect_size":[50,50]},
        {"id":"loop-off","operation":"loop","loop":False,"repeats":0,"expect_netscape_data":None},
        {"id":"loop-forever","operation":"loop","loop":True,"repeats":0,"expect_netscape_data":[1,0,0]},
        {"id":"loop-three","operation":"loop","loop":True,"repeats":3,"expect_netscape_data":[1,3,0]},
        {"id":"loop-u16","operation":"loop","loop":True,"repeats":513,"expect_netscape_data":[1,1,2]},
        {"id":"fps-30","operation":"encode-delay","fps":30,"speed":1,"frames":12,
         "expect_cs":[3,4,3,3,4,3,3,4,3,3,4,3],"expect_total_cs":40},
        {"id":"fps-60","operation":"encode-delay","fps":60,"speed":1,"frames":12,
         "expect_cs":[2]*12,"expect_total_cs":24},
        {"id":"fps-30-half-speed","operation":"encode-delay","fps":30,"speed":0.5,"frames":6,
         "expect_cs":[7,6,7,7,6,7],"expect_total_cs":40},
        {"id":"variable-ping-pong","operation":"encode-delay","fps":0,"speed":2,"frames":4,
         "source_cs":[5,11,23],"order":[0,1,2,1],"expect_cs":[3,5,12,5],"expect_total_cs":25},
        {"id":"maximum-delay","operation":"encode-delay","fps":0,"speed":0.5,"frames":2,
         "source_cs":[65535,65535],"order":[0,1],"expect_cs":[65535,65535],"expect_total_cs":131070},
    ]
    for case in cases:
        if "expect_order" in case:
            case["expect_count"] = len(case["expect_order"])
    document("gif-timing-vectors.json", cases,
             policy="Trim is inclusive. For ping-pong N>1 use 2N-2. Both edit and encoder clamp interval to [2,65535] cs. Round cumulative timeline away from zero then subtract prior rounded time. 60 FPS requests therefore encode as 2 cs per frame.")


def filename():
    document("filename-template-vectors.json", [
        {"id":"default","operation":"template","template":"", "extension":".png","counter":1,
         "expect_name":"WinShot 2026-12-19 at 14.03.22.png","expect_counter":1},
        {"id":"tokens","operation":"template","template":"{DATE} {time} [{n}-{N}] {app} - {title}",
         "extension":"jpg","counter":7,"app":"Browser","title":"Report: East/West?",
         "expect_name":"2026-12-19 14.03.22 [7-7] Browser - Report- East-West-.jpg","expect_counter":8},
        {"id":"punctuation","operation":"template","template":"...  ", "extension":"png","counter":9,
         "expect_name":"WinShot 2026-12-19 at 14.03.22.png","expect_counter":9},
        {"id":"unknown-token","operation":"template","template":"Shot-{other}", "extension":"png","counter":9,
         "expect_name":"Shot-{other}.png","expect_counter":9},
        {"id":"foreground-empty","operation":"template","template":"{app} - {title}", "extension":"webp","counter":9,
         "app":"","title":"","expect_name":"Desktop - Desktop.webp","expect_counter":9},
        {"id":"truncate-and-trim","operation":"template","template":"{title}", "extension":"png","counter":9,
         "app":"Viewer","title":"A"*59+". tail","expect_name":"A"*59+".png","expect_counter":9},
        {"id":"invalid-characters","operation":"template","template":" A<>:\"/\\|?*\tB... ", "extension":"png",
         "counter":2,"expect_name":"A----------B.png","expect_counter":2},
        {"id":"auto-collision","operation":"templated-unique","template":"Shot {n}","extension":"png","counter":2,
         "existing":["Shot 2.png","Shot 2 2.png","Shot 2 3.png"],"expect_name":"Shot 2 4.png","expect_counter":3},
        {"id":"prompt-collision","operation":"explicit-unique","base_name":"Shot","extension":".png",
         "existing":["Shot.png","Shot (2).png"],"expect_name":"Shot (3).png"},
        {"id":"prompt-no-collision","operation":"explicit-unique","base_name":"Shot","extension":"png",
         "existing":["Other.png"],"expect_name":"Shot.png"},
    ], local_time="2026-12-19T14:03:22", path_policy="Use WinShot's Windows-compatible filename character set on both OSes.",
        foreground_policy="Sanitize and truncate app and title to 60 UTF-16 units first, with Desktop/app fallback. Use a virtual directory populated with exactly the named existing files.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Verify committed bytes without writing")
    args = parser.parse_args()
    for generate in [geometry, color, project, scroll, qr, gif, filename]:
        generate()
    mismatches = []
    for name, data in FILES.items():
        dest = ROOT / name
        if args.check:
            if not dest.is_file() or dest.read_bytes() != data:
                mismatches.append(name)
        else:
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)
    if args.check:
        mismatches.extend(sorted(str(p.relative_to(ROOT).as_posix()) for p in ROOT.rglob("*")
                                 if p.is_file() and p.relative_to(ROOT).as_posix() not in FILES))
    if mismatches:
        parser.exit(1, "Missing, unexpected or changed fixtures: " + ", ".join(mismatches) + "\n")
    count = sum(len(json.loads(data)["cases"]) for name,data in FILES.items() if name.endswith(".json")
                and not name.endswith("/annotations.json"))
    print(f"{count} fixture cases in {len(FILES)} files")


if __name__ == "__main__":
    main()
