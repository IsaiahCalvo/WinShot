"""Decode recording fixtures outside the application and report measured media properties."""
import json
from fractions import Fraction
import subprocess
import sys

import numpy as np
from PIL import Image, ImageSequence


def require(ok, message):
    if not ok:
        raise ValueError(message)


def probe(path, *args):
    return json.loads(subprocess.check_output(["ffprobe", "-v", "error", *args, "-of", "json", path]))


def decode(path, *args):
    return subprocess.check_output(["ffmpeg", "-v", "error", "-xerror", "-i", path, *args, "-"])


def timestamps(path, kind):
    items = probe(path, "-select_streams", kind, "-show_entries", "frame=best_effort_timestamp_time")
    pts = np.array([float(f["best_effort_timestamp_time"]) for f in items["frames"]])
    require(len(pts) >= 8 and np.all(np.diff(pts) > 0), f"Invalid {kind} timeline {pts}")
    return pts


def verify_fixture(frames):
    # The rectangle has a green border exactly one quarter of the width/height.
    h, w = frames.shape[1:3]
    points = np.array([[4, 4], [4, w-5], [h-5, 4], [h-5, w-5]])
    corners = frames[:, points[:, 0], points[:, 1]]
    require(np.max(np.abs(corners - [46, 139, 87])) < 38, f"Crop corners differ {corners[0]}")
    blue = np.array([65, 105, 225])
    gold = np.array([255, 215, 0])
    center = frames[:, h//2, w//2]
    starts = np.max(np.abs(center-blue), axis=1) < 38
    ends = np.max(np.abs(center-gold), axis=1) < 38
    require(starts[0] and ends[-1] and (starts | ends).all(), f"Unexpected marker {center}")
    expected = np.full((h, w, 3), [46, 139, 87], dtype=np.int16)
    worst = 0
    for frame, first in zip(frames, starts):
        expected[h//4:3*h//4, w//4:3*w//4] = blue if first else gold
        # Ignore the two-pixel chroma transition at each color boundary.
        mismatch = np.max(np.abs(frame-expected), axis=2) > 38
        for a in (1, 3):
            mismatch[a*h//4-2:a*h//4+2] = False
            mismatch[:, a*w//4-2:a*w//4+2] = False
        worst = max(worst, int(mismatch.sum()))
    require(worst < 40, f"Unexpected UI or source pixels in recording ({worst})")
    return dict(blue=int(starts.sum()), gold=int(ends.sum()), maxUnexpectedPixels=worst)


def verify_audio(path):
    pts = timestamps(path, "a")
    gap = float(np.max(np.diff(pts)))
    require(gap < .05, f"Audio gap {gap}")
    pcm = np.frombuffer(decode(path, "-vn", "-ac", "1", "-ar", "48000", "-f", "f32le"), "<f4")
    blocks = pcm[:len(pcm)//4800*4800].reshape(-1, 4800)
    spectrum = abs(np.fft.rfft(blocks * np.hanning(4800))) / 1200
    active, paused = spectrum[:, 66], spectrum[:, 132]
    require(active[:len(active)//2].max() > .0002 and active[len(active)//2:].max() > .0002,
            f"Missing 660 Hz tone before or after pause {active}")
    require(paused.max() < active.max()*.1, f"Paused tone leaked {paused}")
    return dict(active660Hz=float(active.max()), paused1320Hz=float(paused.max()), maxAudioGap=gap,
                audioDuration=len(pcm)/48000)


def verify(path, mode, *options):
    streams = probe(path, "-show_streams")["streams"]
    video, = [s for s in streams if s["codec_type"] == "video"]
    codecs = [s["codec_name"] for s in streams]
    expected = ["gif"] if mode == "gif" else ["h264", "aac"] if mode == "pause" else ["h264"]
    require(sorted(codecs) == sorted(expected), f"Unexpected streams {codecs}")
    w, h = video["width"], video["height"]
    pts = timestamps(path, "v")
    result = dict(width=w, height=h, codecs=codecs, frames=len(pts), duration=float(video["duration"]),
                  fps=video["r_frame_rate"], maxGap=float(np.max(np.diff(pts))))
    if mode == "gif":
        with Image.open(path) as gif:
            require((w, h) == (480, 270) and gif.mode == "P", f"Incorrect GIF {result}")
            delays, colors = [], []
            for frame in ImageSequence.Iterator(gif):
                delays.append(frame.info["duration"])
                colors.append(len(frame.convert("RGB").getcolors(256) or range(257)))
            require(set(delays) <= {160, 170} and abs(sum(delays)-len(delays)*1000/6) < 10,
                    f"Unexpected GIF timing {delays}")
            require(2 <= min(colors) <= max(colors) <= 32, f"Palette counts {colors}")
            result.update(delaysMs=delays, colorsPerFrame=colors)
    else:
        result.update(bitrate=int(video["bit_rate"]))
        require(result["maxGap"] < .2, f"Video gap {result}")
    if mode in ("pause", "silent", "gif"):
        if mode != "gif":
            require((w, h) == (640, 360), f"Incorrect crop {result}")
        if mode == "pause":
            result.update(verify_audio(path))
            require(abs(result["duration"]-result["audioDuration"]) < .15, f"A/V drift {result}")
        low, high = {"pause": (2.35, 3.25), "silent": (1.1, 2.1), "gif": (1.35, 2.4)}[mode]
        require(low < result["duration"] < high, f"Unexpected active duration {result}")
        data = decode(path, "-an", "-fps_mode", "passthrough", "-pix_fmt", "rgb24", "-f", "rawvideo")
        result.update(verify_fixture(np.frombuffer(data, np.uint8).reshape(-1, h, w, 3)))
    elif mode == "size":
        width, height, fps = map(int, options)
        require((w, h, Fraction(result["fps"])) == (width, height, fps), f"Unexpected metadata {result}")
        decode(path, "-an", "-f", "null")
    elif mode == "overlay":
        variant, cx, cy = options[0], int(options[1]), int(options[2])
        require((w, h) == (640, 360), f"Unexpected overlay size {result}")
        data = decode(path, "-an", "-fps_mode", "passthrough", "-pix_fmt", "rgb24", "-f", "rawvideo")
        frames = np.frombuffer(data, np.uint8).reshape(-1, h, w, 3).astype(np.int16)
        cyan = (frames[:, :, :, 2] > 180) & (frames[:, :, :, 1] > 155) & (frames[:, :, :, 0] < 95)
        dark = (frames[:, :, :, 0] < 60) & (frames[:, :, :, 1] < 65) & (frames[:, :, :, 2] < 80)
        cursor_counts = cyan[:, cy-5:cy+6, cx-5:cx+6].sum(axis=(1, 2))
        ring_outer = cyan[:, cy-13:cy+14, cx-13:cx+14].sum(axis=(1, 2))
        ring_inner = cyan[:, cy-8:cy+9, cx-8:cx+9].sum(axis=(1, 2))
        ring_counts = ring_outer - ring_inner
        top_left = dark[:, 10:32, 10:202].sum(axis=(1, 2))
        bottom_right = dark[:, 328:350, 438:630].sum(axis=(1, 2))
        has_cursor = cursor_counts >= 10
        has_ring = ring_counts >= 40
        has_tl = top_left >= 1500
        has_br = bottom_right >= 1500
        if variant != "off":
            position = {"cmd": 0, "typing": 5}.get(variant)
            if position is None:
                require(variant == "anchor", f"Unknown overlay variant {variant}")
                position = int(options[3])
            # Find the entire badge, including misplaced pixels outside its expected
            # anchor. Check for contrasting glyphs as well as the dark background.
            visible = dark.sum(axis=(1, 2)) > 4000
            require(visible.sum() >= 5, f"Missing key badge at {position}")
            y, x = np.where(dark[visible].any(axis=0))
            box = [int(x.min()), int(y.min()), int(x.max()) + 1, int(y.max()) + 1]
            left, top = (6, 220, 434)[position % 3], (6, 324)[position // 3]
            expected = [left, top, left + 200, top + 30]
            require(max(abs(a-b) for a, b in zip(box, expected)) <= 2, f"Badge {box} expected {expected}")
            label = frames[visible, top:top+30, left:left+200]
            require(np.all((label > 165).all(axis=3).sum(axis=(1, 2)) > 6), "Empty key badge")
            result.update(badgeBounds=box, badgeFrames=int(visible.sum()))
        result.update(
            cursorFrames=int(has_cursor.sum()),
            ringFrames=int(has_ring.sum()),
            topLeftFrames=int(has_tl.sum()),
            bottomRightFrames=int(has_br.sum()),
            cursorHiddenDuringTopLeft=int((~has_cursor & has_tl).sum()),
            cursorVisibleDuringBottomRight=int((has_cursor & has_br).sum()),
        )
        if variant == "cmd":
            # Cursor visible -> hidden while typing -> visible again; click ring appears;
            # top-left shortcut badge appears only after typing (never during hidden-cursor typing);
            # bottom-right stays empty.
            idx = np.flatnonzero(has_cursor)
            require(len(idx) >= 10, f"Cursor missing in cmd variant {result}")
            first_vis, last_vis = int(idx[0]), int(idx[-1])
            hidden_mid = np.flatnonzero(~has_cursor[first_vis:last_vis+1]) + first_vis
            require(len(hidden_mid) >= 5, f"Cursor did not hide during typing {result}")
            require(int(has_ring.sum()) >= 3, f"Click highlight missing {result}")
            require(int(has_tl.sum()) >= 5, f"Top-left shortcut overlay missing {result}")
            require(int(has_tl[hidden_mid].sum()) == 0, f"Plain typing leaked into command-only overlay {result}")
            require(int(has_br.sum()) == 0, f"Unexpected bottom-right overlay in cmd variant {result}")
        elif variant == "typing":
            # Cursor stays visible during typing; no click ring; bottom-right typing indicator appears; top-left empty.
            require(int(has_ring.sum()) == 0, f"Click highlight appeared when disabled {result}")
            require(int(has_br.sum()) >= 5, f"Bottom-right typing indicator missing {result}")
            require(int((has_cursor & has_br).sum()) >= 5, f"Cursor hid during typing when disabled {result}")
            require(int(has_tl.sum()) == 0, f"Unexpected top-left overlay in typing variant {result}")
        elif variant == "off":
            require(int(has_cursor.sum()) == 0 and int(has_ring.sum()) == 0 and
                    int(has_tl.sum()) == 0 and int(has_br.sum()) == 0,
                    f"Overlay appeared when all overlays disabled {result}")
    return result


if __name__ == "__main__":
    try:
        print(json.dumps(verify(*sys.argv[1:])))
    except (ValueError, subprocess.CalledProcessError) as error:
        print(error)
        sys.exit(1)
