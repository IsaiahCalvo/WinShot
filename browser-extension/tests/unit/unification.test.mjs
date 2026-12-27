import { seventhTileQr } from "../qr-fixture.mjs";
import jsQR from "../../src/vendor/jsqr.js";
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

import {
  HANDOFF_ACTIONS,
  NATIVE_HOST_NAME,
  buildDesktopUrl,
  captureBrowserWindow,
  checkDesktopBridge,
  computeVisibleScale,
  computeViewportScale,
  desktopWindowHotkeyLabel,
  formatShortcutForPlatform,
  getCommandShortcuts,
  handoffImageToDesktop,
  modifierHintLabels,
  sendNativeCommand,
  normalizeHandoffAction
} from "../../src/desktopBridge.js";
import {
  apcaContrast,
  formatColorValues,
  hexToHsv,
  hsvToHex,
  wcagContrast
} from "../../src/colorMath.js";
import {
  clampCropRect,
  createHistoryStack,
  getAnnotationBounds,
  getSelectionHandles,
  hitTestAnnotation,
  hitTestSelectionHandle,
  intersectsRedaction,
  moveAnnotation,
  normalizeDegrees,
  resizeAnnotation,
  resolveCanvasFill
} from "../../src/annotations.js";
import { visibleCaptureSemantics } from "../../src/exporters.js";
import { DEFAULT_SETTINGS, normalizeSettings, SETTINGS_KEY, updateSettings } from "../../src/settings.js";
import {
  DEFAULT_SPRING,
  MORPH_ICONS,
  MorphAnimation,
  MorphPlan,
  createMorphIcon,
  parseSvgPath,
  samplePath,
  stepSpring
} from "../../src/morphIcon.js";

const here = path.dirname(fileURLToPath(import.meta.url));
const extRoot = path.resolve(here, "..", "..");
const distRoot = path.join(extRoot, "dist", "winshot-capture");

test("computeVisibleScale derives exact DPR scale instead of hardcoding 1", () => {
  const dpr2 = computeVisibleScale(2400, 2000, 1200, 1000, 2);
  assert.deepEqual(dpr2, { widthCss: 1200, heightCss: 1000, scaleX: 2, scaleY: 2 });

  const fractional = computeVisibleScale(1500, 1250, 1200, 1000, 1.25);
  assert.deepEqual(fractional, { widthCss: 1200, heightCss: 1000, scaleX: 1.25, scaleY: 1.25 });

  const dprFallback = computeVisibleScale(2400, 2000, null, null, 2);
  assert.deepEqual(dprFallback, { widthCss: 1200, heightCss: 1000, scaleX: 2, scaleY: 2 });

  const restricted = computeVisibleScale(1200, 1000, null, null, null);
  assert.deepEqual(restricted, { widthCss: 1200, heightCss: 1000, scaleX: 1, scaleY: 1 });
});

test("desktop URL builder normalizes edit, pin, overlay, and capture-window routes", () => {
  assert.equal(normalizeHandoffAction("edit"), HANDOFF_ACTIONS.EDIT);
  assert.equal(normalizeHandoffAction("pin"), HANDOFF_ACTIONS.PIN);
  assert.equal(normalizeHandoffAction("thumbnail"), HANDOFF_ACTIONS.OVERLAY);
  assert.equal(buildDesktopUrl("capture-window"), "winshot://capture-window");
  assert.equal(buildDesktopUrl("load-clipboard", { then: "edit" }), "winshot://load-clipboard?then=edit");
  assert.equal(buildDesktopUrl("load-clipboard", { then: "pin" }), "winshot://load-clipboard?then=pin");
  assert.equal(buildDesktopUrl("load-clipboard", { then: "overlay" }), "winshot://load-clipboard?then=overlay");
});

test("captureBrowserWindow prefers Native Messaging ACK and falls back cleanly to winshot://capture-window", async () => {
  const sent = [];
  const nativeOkChrome = {
    permissions: { contains: async () => true },
    runtime: {
      getPlatformInfo: async () => ({ os: "mac" }),
      sendNativeMessage: (host, payload, cb) => {
        sent.push({ host, payload });
        cb({ ok: true, message: "Captured active Chrome window." });
      }
    }
  };
  const ack = await captureBrowserWindow({ chromeApi: nativeOkChrome, tabId: 42 });
  assert.equal(ack.ok, true);
  assert.equal(ack.transport, "native-messaging");
  assert.equal(ack.ack, true);
  assert.equal(sent[0].host, NATIVE_HOST_NAME);
  assert.equal(sent[0].payload.command, "capture-window");

  // Explicit app error from native host must NOT silently trigger fallback.
  let fallbackTriggered = false;
  const nativeErrChrome = {
    permissions: { contains: async () => true },
    runtime: {
      getPlatformInfo: async () => ({ os: "win" }),
      sendNativeMessage: (_host, _payload, cb) => cb({ ok: false, error: "Window minimized." })
    }
  };
  const errResult = await captureBrowserWindow({
    chromeApi: nativeErrChrome,
    tabId: 42,
    openUrlFn: async () => { fallbackTriggered = true; }
  });
  assert.equal(errResult.ok, false);
  assert.equal(errResult.transport, "native-messaging");
  assert.equal(fallbackTriggered, false);
  assert.match(errResult.message, /Window minimized/);

  // Missing Native Messaging permission falls back to winshot://capture-window with macOS shortcut hint.
  const openedUrls = [];
  const fallbackChrome = {
    permissions: { contains: async () => false },
    runtime: { getPlatformInfo: async () => ({ os: "mac" }) }
  };
  const fb = await captureBrowserWindow({
    chromeApi: fallbackChrome,
    tabId: 42,
    openUrlFn: async (url) => { openedUrls.push(url); }
  });
  assert.equal(fb.ok, true);
  assert.equal(fb.transport, "protocol-fallback");
  assert.deepEqual(openedUrls, ["winshot://capture-window"]);
  assert.match(fb.message, /⌃⇧8/);
});

test("handoffImageToDesktop uses Native Messaging when connected and clipboard + winshot:// fallback otherwise", async () => {
  const pngBlob = new Blob([new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10])], { type: "image/png" });
  const nativePayloads = [];
  const nativeChrome = {
    permissions: { contains: async () => true },
    runtime: {
      sendNativeMessage: (host, payload, cb) => {
        nativePayloads.push({ host, payload });
        cb({ ok: true, version: "2.0.0" });
      }
    }
  };
  const nativeOutcome = await handoffImageToDesktop({
    pngBlob,
    action: "pin",
    title: "Test page",
    chromeApi: nativeChrome
  });
  assert.equal(nativeOutcome.ok, true);
  assert.equal(nativeOutcome.transport, "native-messaging");
  assert.equal(nativePayloads[0].payload.command, "handoff-image");
  assert.equal(nativePayloads[0].payload.then, "pin");
  assert.ok(nativePayloads[0].payload.imageBase64.length > 0);

  // Fallback path: writes clipboard PNG and invokes winshot://load-clipboard?then=edit
  const written = [];
  const openedUrls = [];
  class FakeClipboardItem {
    constructor(data) { this.data = data; }
  }
  const fallbackOutcome = await handoffImageToDesktop({
    pngBlob,
    action: "edit",
    chromeApi: { permissions: { contains: async () => false }, runtime: {} },
    clipboardApi: { write: async (items) => { written.push(...items); } },
    ClipboardItemCtor: FakeClipboardItem,
    openUrlFn: async (url) => { openedUrls.push(url); }
  });
  assert.equal(fallbackOutcome.ok, true);
  assert.equal(fallbackOutcome.transport, "clipboard-protocol");
  assert.equal(fallbackOutcome.copiedToClipboard, true);
  assert.equal(written.length, 1);
  assert.equal(written[0].data["image/png"], pngBlob);
  assert.deepEqual(openedUrls, ["winshot://load-clipboard?then=edit"]);

  // Bridge ping check
  const status = await checkDesktopBridge({ chromeApi: nativeChrome });
  assert.equal(status.connected, true);
  assert.equal(status.version, "2.0.0");
});

test("platform shortcuts format macOS glyphs cleanly and manifest avoids Cmd+Shift+S", async () => {
  assert.equal(formatShortcutForPlatform("MacCtrl+Shift+S", "mac"), "⌃⇧S");
  assert.equal(formatShortcutForPlatform("Alt+Shift+1", "mac"), "⌥⇧1");
  assert.equal(formatShortcutForPlatform("Ctrl+Shift+8", "mac"), "⌃⇧8");
  assert.equal(formatShortcutForPlatform("Ctrl+Shift+S", "win"), "Ctrl+Shift+S");
  assert.equal(desktopWindowHotkeyLabel("mac"), "⌃⇧8");
  assert.equal(desktopWindowHotkeyLabel("win"), "Ctrl+Shift+8");
  assert.deepEqual(modifierHintLabels("mac"), { primary: "⌘", secondary: "⌥", windowCapture: "⌃⇧8" });

  const resolved = await getCommandShortcuts({
    runtime: { getPlatformInfo: async () => ({ os: "mac" }) },
    commands: {
      getAll: async () => [
        { name: "capture-full-page", shortcut: "MacCtrl+Shift+1" },
        { name: "last-used-action", shortcut: "MacCtrl+Shift+S" }
      ]
    }
  });
  assert.equal(resolved.os, "mac");
  assert.equal(resolved.shortcuts["capture-full-page"], "⌃⇧1");
  assert.equal(resolved.shortcuts["last-used-action"], "⌃⇧S");

  const manifest = JSON.parse(fs.readFileSync(path.join(extRoot, "manifest.json"), "utf8"));
  assert.equal(manifest.version, "2.0.0");
  assert.equal(manifest.options_ui?.page, "src/options.html");
  for (const [name, cmd] of Object.entries(manifest.commands)) {
    assert.ok(cmd.suggested_key?.mac, `Command ${name} must define explicit mac suggested_key`);
    assert.notEqual(cmd.suggested_key.mac.toLowerCase(), "command+shift+s");
    assert.notEqual(cmd.suggested_key.mac.toLowerCase(), "ctrl+shift+s");
  }
});

test("colorMath computes accurate HEX, RGB, HSL, CMYK, WCAG, APCA, and HSV round-trips", () => {
  const accent = formatColorValues("#0a84ff");
  assert.equal(accent.hex, "#0A84FF");
  assert.equal(accent.rgb, "rgb(10, 132, 255)");
  assert.equal(accent.hsl, "hsl(210, 100%, 52%)");
  assert.equal(accent.cmyk, "cmyk(96%, 48%, 0%, 0%)");

  const black = formatColorValues("#000000");
  assert.equal(black.cmyk, "cmyk(0%, 0%, 0%, 100%)");

  const bw = wcagContrast("#000000", "#FFFFFF");
  assert.equal(bw.ratio, 21);
  assert.equal(bw.grade, "AAA");

  const same = wcagContrast("#0A84FF", "#0A84FF");
  assert.equal(same.ratio, 1);
  assert.equal(same.grade, "Fail");

  const apcaDarkOnWhite = apcaContrast("#000000", "#FFFFFF");
  assert.ok(apcaDarkOnWhite.lc > 100);
  const apcaWhiteOnDark = apcaContrast("#FFFFFF", "#000000");
  assert.ok(apcaWhiteOnDark.lc < -100);
  assert.equal(apcaContrast("#333333", "#333333").lc, 0);

  const hsv = hexToHsv("#0A84FF");
  const roundTrip = hsvToHex(hsv.h, hsv.s, hsv.v);
  assert.equal(roundTrip, "#0A84FF");
});

test("Canvas Fill and Survey annotation geometry, rotation, handles, crop, and undo/redo work accurately", () => {
  assert.deepEqual(resolveCanvasFill("transparent", "#1C1C1E", { supportsAlpha: true }), { transparent: true, fillStyle: null });
  assert.deepEqual(resolveCanvasFill("transparent", "#1C1C1E", { supportsAlpha: false }), { transparent: false, fillStyle: "#FFFFFF" });
  assert.deepEqual(resolveCanvasFill("black"), { transparent: false, fillStyle: "#000000" });
  assert.deepEqual(resolveCanvasFill("custom", "#123abc"), { transparent: false, fillStyle: "#123ABC" });

  assert.equal(normalizeDegrees(370), 10);
  assert.equal(normalizeDegrees(-190), 170);

  const rect = { id: "r1", type: "rect", x: 100, y: 100, width: 200, height: 100, rotation: 0 };
  const bounds = getAnnotationBounds(rect);
  assert.deepEqual(bounds, { x: 100, y: 100, width: 200, height: 100, cx: 200, cy: 150 });
  assert.equal(hitTestAnnotation(rect, 150, 140), true);
  assert.equal(hitTestAnnotation(rect, 10, 10), false);

  // Rotate 90 degrees and verify hit-testing rotates into local coordinates
  const rotated = { ...rect, rotation: 90 };
  assert.equal(hitTestAnnotation(rotated, 200, 60), true); // now taller vertically around center (200,150)

  const handles = getSelectionHandles(rect, 1);
  assert.equal(hitTestSelectionHandle(rect, handles.rotate.x, handles.rotate.y, 1), "rotate");
  assert.equal(hitTestSelectionHandle(rect, handles.nw.x, handles.nw.y, 1), "nw");
  assert.equal(hitTestSelectionHandle(rect, handles.e.x, handles.e.y, 1), "e");

  const moved = moveAnnotation(rect, 25, -10);
  assert.equal(moved.x, 125);
  assert.equal(moved.y, 90);

  const resized = resizeAnnotation(rect, "se", 350, 260);
  assert.equal(resized.width, 250);
  assert.equal(resized.height, 160);

  assert.deepEqual(clampCropRect({ x: -10, y: 20, width: 500, height: 300 }, 400, 250), { x: 0, y: 20, width: 400, height: 230 });

  const stack = createHistoryStack({ items: [] });
  stack.push({ items: [rect] });
  assert.equal(stack.canUndo(), true);
  assert.equal(stack.canRedo(), false);
  assert.deepEqual(stack.undo(), { items: [] });
  assert.equal(stack.canRedo(), true);
  assert.deepEqual(stack.redo(), { items: [rect] });

  const normSettings = normalizeSettings({ imageQuality: 0.75, autoOpenDesktop: true, canvasFill: "black", recentColors: ["#0a84ff", "#0A84FF", "bad"] });
  assert.equal(normSettings.imageQuality, 0.75);
  assert.equal(normSettings.autoOpenDesktop, true);
  assert.equal(normSettings.canvasFill, "black");
  assert.deepEqual(normSettings.recentColors, ["#0A84FF"]);
});

test("dist/winshot-capture build hygiene excludes docs/README and stays synced with src/icons/manifest", () => {
  assert.equal(fs.existsSync(distRoot), true, "dist/winshot-capture must exist");
  assert.equal(fs.existsSync(path.join(distRoot, "docs")), false, "dist must not ship docs/");
  assert.equal(fs.existsSync(path.join(distRoot, "README.md")), false, "dist must not ship README.md");
  assert.equal(fs.existsSync(path.join(distRoot, "LICENSE")), true, "dist must ship LICENSE");
  assert.equal(fs.existsSync(path.join(distRoot, "THIRD_PARTY_NOTICES.md")), true, "dist must ship THIRD_PARTY_NOTICES.md");

  const sourceFiles = [
    "manifest.json",
    "THIRD_PARTY_NOTICES.md",
    ...["icons", "src"].flatMap((dir) => fs.readdirSync(path.join(extRoot, dir), { recursive: true })
      .map((name) => path.join(dir, name))
      .filter((name) => fs.statSync(path.join(extRoot, name)).isFile()))
  ];
  assert.equal(fs.readdirSync(distRoot, { recursive: true })
    .filter((name) => fs.statSync(path.join(distRoot, name)).isFile()).length, sourceFiles.length + 1);
  for (const rel of sourceFiles) {
    assert.equal(Buffer.compare(fs.readFileSync(path.join(distRoot, rel)), fs.readFileSync(path.join(extRoot, rel))), 0,
      `dist/${rel} must match source`);
  }
  assert.equal(Buffer.compare(fs.readFileSync(path.join(distRoot, "LICENSE")),
    fs.readFileSync(path.join(extRoot, "..", "LICENSE"))), 0);

  for (const hostFile of ["com.kalvoe.winshotx.win.json", "com.kalvoe.winshotx.mac.json"]) {
    const hostManifest = JSON.parse(fs.readFileSync(path.join(extRoot, "native-host", hostFile), "utf8"));
    assert.equal(hostManifest.name, NATIVE_HOST_NAME);
    assert.equal(hostManifest.type, "stdio");
    assert.ok(Array.isArray(hostManifest.allowed_origins) && hostManifest.allowed_origins.length > 0);
  }
});

test("classic scrollbars and screenshot rounding leave effective DPR unchanged", () => {
  const viewport = { width: 1185, height: 985, innerWidth: 1200, innerHeight: 1000, devicePixelRatio: 2 };
  assert.deepEqual(computeViewportScale(2400, 2000, viewport),
    { widthCss: 1200, heightCss: 1000, scaleX: 2, scaleY: 2 });
  assert.deepEqual(computeViewportScale(2371, 1970, viewport),
    { widthCss: 1185.5, heightCss: 985, scaleX: 2, scaleY: 2 });
});

test("native success must be explicit and malformed replies may only request fallback", async () => {
  for (const reply of [undefined, null, "", {}, [], { ok: "true" }, { ok: 1 }, { ok: false }]) {
    const chromeApi = { runtime: { sendNativeMessage: (_host, _msg, done) => done(reply) } };
    const result = await sendNativeCommand({ command: "capture-window" }, { chromeApi });
    assert.equal(result.ok, false);
    assert.equal(result.ack, false);
    const asked = [];
    const capture = await captureBrowserWindow({ chromeApi, os: "win", openUrlFn: (url) => asked.push(url) });
    assert.equal(capture.ack, false);
    assert.deepEqual(asked, reply?.ok === false ? [] : ["winshot://capture-window"]);
  }
});

test("PDF and clipboard text geometry use both scales, exact rotated masks and full crop containment", () => {
  const entries = [
    { x: 21, y: 19, width: 2, height: 2, text: "masked-by-rotation" },
    { x: 11, y: 26, width: 2, height: 2, text: "outside-rotated-mask" },
    { x: 12, y: 23, width: 2, height: 2, text: "only-in-diagonal-bounds" },
    { x: 21, y: 35, width: 2, height: 2, text: "masked-by-diagonal" },
    { x: 4, y: 26, width: 2, height: 2, text: "crosses-crop" },
    { x: 1, y: 26, width: 2, height: 2, text: "outside-crop" }
  ];
  const record = {
    report: { dimensionsCss: { width: 100, height: 100 }, dimensionsPx: { width: 200, height: 300 } },
    semantics: { text: entries, links: entries.map(({ text, ...entry }) => ({ ...entry, url: `https://example.test/${text}` })) }
  };
  const crop = { x: 10, y: 30, width: 180, height: 240 };
  for (const redactStyle of ["blur", "pixelate", "blackout"]) {
    const annotations = [
      { type: "redact", redactStyle, x: 20, y: 75, width: 48, height: 12, rotation: 90 },
      { type: "redact", redactStyle, x: 33, y: 94, width: 30, height: 10, rotation: 45 }
    ];
    const { text, links, width, height } = visibleCaptureSemantics(record, { crop, annotations });
    assert.deepEqual(text.map((entry) => entry.text), ["outside-rotated-mask", "only-in-diagonal-bounds"]);
    assert.deepEqual(links.map((entry) => entry.url.split("/").at(-1)), text.map((entry) => entry.text));
    assert.deepEqual([text[0].x, text[0].y, width, height], [6, 16, 90, 80]);
    assert.equal(intersectsRedaction({ x: 34, y: 107, width: 2, height: 2 }, annotations[1]), false);
  }
});

test("small-mark edge centers and a horizontal endpoint stay individually reachable", () => {
  const rect = { type: "rect", x: 10, y: 10, width: 12, height: 12 };
  for (const [key, point] of Object.entries(getSelectionHandles(rect))) {
    assert.equal(hitTestSelectionHandle(rect, point.x, point.y), key);
  }
  const line = { type: "line", x1: 10, y1: 20, x2: 70, y2: 20 };
  assert.equal(hitTestSelectionHandle(line, 72, 23), "end");
  assert.deepEqual(resizeAnnotation(line, "end", 95, 20), { ...line, x2: 95 });
});

test("achromatic color input keeps the previous hue and a below-AA ratio displays 4.49", () => {
  for (const color of ["#FFFFFF", "#808080", "#000000"]) {
    assert.equal(hexToHsv(color, 215).h, 215);
  }
  const ratio = wcagContrast("#0B6FFA", "#FFFFFF");
  assert.equal(ratio.formatted, "4.49:1");
  assert.equal(ratio.aaNormal, false);
});

test("settings patches serialize and preserve a newer quality value", async () => {
  const existing = globalThis.chrome;
  let stored = { imageQuality: 0.43, pdf: { footer: "kept" } };
  globalThis.chrome = { storage: { local: {
    get: async () => ({ [SETTINGS_KEY]: structuredClone(stored) }),
    set: async (value) => { stored = structuredClone(value[SETTINGS_KEY]); }
  } } };
  try {
    await Promise.all([updateSettings({ canvasFill: "transparent" }), updateSettings({ pdf: { layout: "single" } })]);
    assert.equal(stored.imageQuality, 0.43);
    assert.equal(stored.canvasFill, "transparent");
    assert.equal(stored.pdf.layout, "single");
    assert.equal(stored.pdf.footer, "kept");
  } finally {
    globalThis.chrome = existing;
  }
});

test("wrapped and legacy fragments cannot expose the same masked text or link from another fragment", () => {
  const report = { dimensionsPx: { width: 100, height: 100 } };
  const first = { x: 10, y: 10, width: 30, height: 8 };
  const second = { x: 10, y: 20, width: 15, height: 8 };
  const sourceBounds = { ...first, height: 18 };
  const annotations = [{ type: "redact", redactStyle: "blackout", x: 12, y: 10, width: 8, height: 8 }];
  for (const footprint of [{ sourceBounds }, {}]) {
    const fragments = [first, second].map((rect) => ({ ...rect, ...footprint }));
    const semantics = {
      text: fragments.map((rect) => ({ ...rect, text: "wrapped secret" })),
      links: fragments.map((rect) => ({ ...rect, url: "https://example.test/wrapped-secret" }))
    };
    assert.deepEqual(visibleCaptureSemantics({ report, semantics }, { annotations }).text, []);
    assert.deepEqual(visibleCaptureSemantics({ report, semantics }, { annotations }).links, []);
  }
});

test("bundled QR decoding recognizes a QR without browser APIs", () => {
  const width = 116;
  const pixels = new Uint8ClampedArray(width * width * 4).fill(255);
  for (const [row, bits] of seventhTileQr.entries()) {
    for (const [column, bit] of [...bits].entries()) {
      if (bit !== "1") continue;
      for (let dy = 0; dy < 4; dy++) {
        for (let dx = 0; dx < 4; dx++) {
          const i = ((16 + row * 4 + dy) * width + 16 + column * 4 + dx) * 4;
          pixels.fill(0, i, i + 3);
        }
      }
    }
  }
  assert.equal(jsQR(pixels, width, width)?.data, "tile-seven");
});

test("morphIcon parses SVG commands (M/L/H/V/C/S/Q/T/A/Z), resamples uniformly, and aligns closed winding", () => {
  const lines = parseSvgPath("M1e0,+2 3-4h5v.5l-2.5.5z m2,3H10V20 L4 14");
  assert.equal(lines.length, 2);
  assert.equal(lines[0].closed, true);
  assert.deepEqual(lines[0].points, [
    [1, 2], [3, -4], [8, -4], [8, -3.5], [5.5, -3], [1, 2]
  ]);
  assert.equal(lines[1].closed, false);
  assert.deepEqual(lines[1].points, [[3, 5], [10, 5], [10, 20], [4, 14]]);

  // Shorthand cubic/quadratic reflection and elliptical arcs
  const explicit = parseSvgPath("M0 0 C0 4 4 4 4 0 C4-4 8-4 8 0 Q9 4 10 0 Q11-4 12 0");
  const shorthand = parseSvgPath("M0 0 c0 4 4 4 4 0 s4-4 4 0 q1 4 2 0 t2 0");
  assert.deepEqual(shorthand[0].points, explicit[0].points);

  const arcs = parseSvgPath("M0 0 a5 5 0 0110 0 A5 5 0 0 0 0 0");
  assert.equal(arcs[0].points.length, 65);
  assert.ok(Math.abs(arcs[0].points[16][0] - 5) < 1e-4);
  assert.ok(Math.abs(arcs[0].points[16][1] + 5) < 1e-4);

  // Uniform arc-length resampling
  const sampled = samplePath("M0 0H3V5 M0 0H2V2H0Z", 5);
  assert.deepEqual(sampled[0].points, [[0, 0], [2, 0], [3, 1], [3, 3], [3, 5]]);
  assert.deepEqual(sampled[1].points, [[0, 0], [2, 0], [2, 2], [0, 2], [0, 0]]);

  // Closed stroke phase/winding alignment produces zero rotation on identical geometry
  const aligned = new MorphPlan("M0 0H8V2H0Z", "M8 2V0H0V2Z", 11);
  assert.ok(Math.abs(aligned.pairs[0].angle) < 1e-4);
  const mid = aligned.frame(0.75)[0];
  assert.equal(mid.closed, true);
  assert.deepEqual(mid.points, aligned.pairs[0].from.points);

  // Rejects invalid SVG path tokens
  for (const bad of ["L0 0", "M,0 0", "M0,,0", "M0 0Z3", "M0 0 A4 4 0 2 1 4 4"]) {
    assert.throws(() => parseSvgPath(bad));
  }
});

test("morphIcon Procrustes emergent rotation: Plus to X rotates cleanly without collapsing through center", () => {
  const plan = new MorphPlan(
    "M2 12h20 M12 2v20",
    "M19.07106781 19.07106781L4.92893219 4.92893219 M19.07106781 4.92893219L4.92893219 19.07106781",
    0
  );
  assert.equal(plan.samplesPerStroke, 24);
  assert.equal(plan.strokeCount, 2);
  const midFrames = plan.frame(0.5);
  for (let i = 0; i < plan.pairs.length; i++) {
    assert.ok(Math.abs(Math.abs(plan.pairs[i].angle) - Math.PI / 4) < 1e-4, "must recover +-45 deg rotation");
    const pts = midFrames[i].points;
    for (const endpoint of [pts[0], pts[pts.length - 1]]) {
      const radius = Math.hypot(endpoint[0] - 12, endpoint[1] - 12);
      assert.ok(Math.abs(radius - 10) < 1e-3, `endpoint collapsed toward center: radius=${radius}`);
    }
  }
});

test("morphIcon unmatched strokes fade smoothly and collapse in both directions", () => {
  const one = "M0 0h2";
  const three = "M0 0h2 M4 0h2 M8 0h2";
  for (const [from, to, startAlpha, endAlpha, hiddenProgress] of [
    [one, three, 0, 1, -0.1],
    [three, one, 1, 0, 1.1]
  ]) {
    const plan = new MorphPlan(from, to, 3);
    assert.equal(plan.strokeCount, 3);
    assert.ok(plan.frame(0).slice(1).every((f) => f.alpha === startAlpha));
    assert.ok(plan.frame(0.5).slice(1).every((f) => Math.abs(f.alpha - 0.5) < 1e-6));
    assert.ok(plan.frame(1).slice(1).every((f) => f.alpha === endAlpha));
    const hidden = plan.frame(hiddenProgress)[1];
    assert.equal(hidden.alpha, 0);
    assert.deepEqual(hidden.points, [[5, 0], [5, 0], [5, 0]]);
  }
  // Built-in Copy (2 strokes) <-> Check (1 stroke) matches cleanly
  const copyToCheck = new MorphPlan(MORPH_ICONS.copy, MORPH_ICONS.check);
  assert.equal(copyToCheck.strokeCount, 2);
  assert.equal(copyToCheck.frame(0).every((f) => f.alpha === 1), true);
  assert.deepEqual(copyToCheck.frame(1).map((f) => f.alpha).sort(), [0, 1]);
});

test("morphIcon spring converges with small overshoot at 60/120/240 Hz and stays stable on long frames", () => {
  assert.deepEqual(DEFAULT_SPRING, { stiffness: 380, damping: 28 });
  for (const hz of [60, 120, 240]) {
    const state = { position: 0, velocity: 0 };
    let peak = 0;
    let settled = false;
    for (let step = 0; step < hz * 2; step++) {
      settled = stepSpring(state, 1, 1 / hz);
      peak = Math.max(peak, state.position);
      if (settled) break;
    }
    assert.ok(peak >= 1.03 && peak <= 1.05, `unexpected peak ${peak} at ${hz} Hz`);
    assert.equal(settled, true);
    assert.equal(state.position, 1);
    assert.equal(state.velocity, 0);
  }
  // Long-frame implicit midpoint stability with zero damping
  const undamped = { position: 0, velocity: 0 };
  for (let i = 0; i < 10; i++) {
    stepSpring(undamped, 1, 20, { stiffness: 1e6, damping: 0 });
    assert.ok(Math.abs(undamped.position - 1) <= 1.0001);
  }
  assert.throws(() => stepSpring(undamped, 1, -0.5));
});

test("morphIcon mid-flight retarget preserves visible geometry, opacity, and projected momentum", () => {
  const anim = new MorphAnimation("M0 0H2", "M10 0H12 M8 4h2", { samples: 5, reducedMotion: false });
  for (let i = 0; i < 4; i++) anim.step(1 / 120);
  const snapshot = () => anim.frames()
    .filter((f) => f.alpha > 0)
    .map((f) => ({ points: f.points, alpha: f.alpha, closed: f.closed }));

  const before = snapshot();
  anim.retarget("M0 0H2");
  assert.equal(anim.progress, 0);
  assert.deepEqual(snapshot(), before);
  assert.ok(anim.velocity < 0, "reversal must preserve momentum in prior direction");
  anim.step(1 / 240);
  assert.ok(snapshot()[0].points[0][0] > before[0].points[0][0], "initial substep carries forward momentum before reversing");

  // Invalid retarget leaves existing animation intact
  const intact = snapshot();
  assert.throws(() => anim.retarget("bad"));
  assert.deepEqual(snapshot(), intact);
});

test("morphIcon respects morphIcons: false setting and prefers-reduced-motion with immediate snap", () => {
  assert.equal(DEFAULT_SETTINGS.morphIcons, true);
  assert.equal(normalizeSettings({}).morphIcons, true);
  assert.equal(normalizeSettings({ morphIcons: false }).morphIcons, false);

  // Reduced-motion MorphAnimation snaps immediately on construction and retarget
  const reduced = new MorphAnimation("M0 0h2", "M10 0h2", { samples: 3, reducedMotion: true });
  assert.equal(reduced.step(0), true);
  assert.equal(reduced.progress, 1);
  reduced.retarget("M12 0h2 M14 0h2");
  assert.equal(reduced.progress, 1);
  assert.deepEqual(
    reduced.frames().map((f) => [f.alpha, f.points[0]]),
    [[1, [12, 0]], [1, [14, 0]]]
  );

  // Minimal fake DOM + RAF harness to verify createMorphIcon gating and zero leaked RAFs
  const makeEl = (tag) => {
    const attrs = new Map();
    const el = {
      tagName: tag,
      dataset: {},
      children: [],
      isConnected: true,
      ownerDocument: {},
      setAttribute: (k, v) => attrs.set(k, String(v)),
      getAttribute: (k) => attrs.get(k) ?? null,
      removeAttribute: (k) => attrs.delete(k),
      appendChild: (c) => { el.children.push(c); return c; },
      prepend: (c) => { el.children.unshift(c); return c; }
    };
    return el;
  };
  const origDoc = globalThis.document;
  const origRaf = globalThis.requestAnimationFrame;
  const origCancel = globalThis.cancelAnimationFrame;
  const origMatchMedia = globalThis.matchMedia;
  let rafCalls = 0;
  let cancelCalls = 0;
  const pending = new Map();
  let nextId = 1;
  let reducedPref = false;
  globalThis.document = { createElementNS: (_ns, tag) => makeEl(tag) };
  globalThis.requestAnimationFrame = (cb) => { rafCalls++; const id = nextId++; pending.set(id, cb); return id; };
  globalThis.cancelAnimationFrame = (id) => { if (pending.delete(id)) cancelCalls++; };
  globalThis.matchMedia = () => ({ matches: reducedPref });

  try {
    let settingEnabled = false;
    const svgA = makeEl("svg");
    const ctrlA = createMorphIcon(svgA, "copy", { getEnabled: () => settingEnabled });
    ctrlA.setIcon("check");
    assert.equal(rafCalls, 0, "morphIcons: false must snap immediately without scheduling RAF");
    assert.equal(ctrlA.isAnimating(), false);
    assert.equal(svgA.dataset.morphState, "check");

    // Enabling setting + reduced motion still snaps immediately
    settingEnabled = true;
    reducedPref = true;
    ctrlA.setIcon("copy");
    assert.equal(rafCalls, 0, "prefers-reduced-motion: reduce must snap immediately");
    assert.equal(ctrlA.isAnimating(), false);

    // Enabled + motion allowed schedules RAF and destroy() cancels cleanly
    reducedPref = false;
    ctrlA.setIcon("check");
    assert.equal(rafCalls, 1);
    assert.equal(ctrlA.isAnimating(), true);
    ctrlA.destroy();
    assert.equal(cancelCalls, 1);
    assert.equal(ctrlA.isAnimating(), false);
  } finally {
    globalThis.document = origDoc;
    globalThis.requestAnimationFrame = origRaf;
    globalThis.cancelAnimationFrame = origCancel;
    globalThis.matchMedia = origMatchMedia;
  }
});
