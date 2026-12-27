import { seventhTileQr } from "../qr-fixture.mjs";
import { extensionWorker } from "./extension-worker.mjs";
import { test, expect } from "@playwright/test";
import puppeteer from "puppeteer";
import path from "node:path";
import { fileURLToPath } from "node:url";
import fs from "node:fs";
import os from "node:os";
import { inflateSync } from "node:zlib";
import { getDocument } from "pdfjs-dist/legacy/build/pdf.mjs";

const here = path.dirname(fileURLToPath(import.meta.url));
const extensionPath = path.resolve(here, "..", "..", "dist", "winshot-capture");

function removeOwnedDirectory(directory, prefix) {
  const resolved = path.resolve(directory);
  const temp = path.resolve(os.tmpdir());
  if (path.dirname(resolved) !== temp || !path.basename(resolved).startsWith(prefix)) {
    throw new Error(`Refusing to clean unexpected test path: ${resolved}`);
  }
  fs.rmSync(resolved, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
}

function monitorPage(page, errors) {
  page.on("console", (message) => {
    if (message.type() === "error") errors.push(`console: ${message.text()}`);
  });
  page.on("pageerror", (error) => errors.push(`pageerror: ${error.message}`));
}

async function launchExactExtension(viewport = { width: 1200, height: 1000 }) {
  const profileRoot = fs.mkdtempSync(path.join(os.tmpdir(), "winshot-unify-e2e-"));
  const errors = [];
  const browser = await puppeteer.launch({
    executablePath: await puppeteer.executablePath(),
    headless: true,
    userDataDir: profileRoot,
    enableExtensions: true,
    defaultViewport: viewport,
    ignoreDefaultArgs: ["--hide-scrollbars"],
    args: [
      `--window-size=${viewport.width},${viewport.height}`,
      ...(viewport.deviceScaleFactor && viewport.deviceScaleFactor !== 1
        ? [`--force-device-scale-factor=${viewport.deviceScaleFactor}`]
        : [])
    ]
  });
  browser.on("targetcreated", async (target) => {
    if (target.type() !== "page") return;
    const page = await target.page().catch(() => null);
    if (page) monitorPage(page, errors);
  });
  const extensionId = await browser.installExtension(extensionPath);
  const extensions = await browser.extensions();
  const extension = extensions.get(extensionId);
  if (!extension) throw new Error("The exact WinShot X MV3 extension package did not load.");
  const worker = await extensionWorker(browser, extensionId);
  worker.on("console", (message) => {
    if (message.type() === "error") errors.push(`worker console: ${message.text()}`);
  });
  return { browser, extension, worker, profileRoot, errors };
}

async function closeExactExtension(run) {
  await run.browser.close();
  removeOwnedDirectory(run.profileRoot, "winshot-unify-e2e-");
}

async function openPopup(run, fixturePage) {
  await fixturePage.bringToFront();
  const existingTargets = new Set(run.browser.targets());
  const popupTarget = run.browser.waitForTarget(
    (target) => !existingTargets.has(target) && target.type() === "page" && target.url().includes(run.extension.id) && target.url().endsWith("/src/popup.html"),
    { timeout: 10_000 }
  );
  await run.extension.triggerAction(fixturePage);
  const popup = await (await popupTarget).asPage();
  monitorPage(popup, run.errors);
  await popup.waitForSelector("main:not([inert]) [data-mode='full-page']");
  return popup;
}

function editorTarget(run) {
  const existingTargets = new Set(run.browser.targets());
  return run.browser.waitForTarget(
    (target) => !existingTargets.has(target) && target.type() === "page" && target.url().includes(run.extension.id) && target.url().includes("/src/editor.html?id="),
    { timeout: 120_000 }
  );
}

async function recordFromEditorTarget(target) {
  const editor = await target.asPage();
  await editor.waitForSelector("#state:not(:empty)");
  const captureId = new URL(editor.url()).searchParams.get("id");
  const record = await editor.evaluate(async (id) => {
    const store = await import(chrome.runtime.getURL("src/store.js"));
    return await store.getRecord(id);
  }, captureId);
  return { editor, record };
}

test("DPR-2 visible and region captures are exact with classic scrollbars", async () => {
  const run = await launchExactExtension({ width: 1200, height: 1000, deviceScaleFactor: 2 });
  try {
    const page = await run.browser.newPage();
    monitorPage(page, run.errors);
    await page.goto("http://127.0.0.1:4173/body", { waitUntil: "networkidle0" });
    expect(await page.evaluate(() => window.devicePixelRatio)).toBe(2);
    await page.addStyleTag({ content: "html { overflow: scroll } html::-webkit-scrollbar { width: 15px; height: 15px }" });
    expect(await page.evaluate(() => innerWidth - document.documentElement.clientWidth)).toBe(15);

    const waitingEditor = editorTarget(run);
    const popup = await openPopup(run, page);
    await popup.click("[data-mode='visible']");
    const { editor, record } = await recordFromEditorTarget(await waitingEditor);
    await popup.close().catch(() => {});

    expect(record, record.error).toMatchObject({ state: "complete" });
    expect(record.report.dimensionsPx.width / record.report.dimensionsCss.width).toBeCloseTo(2, 1);
    expect(record.report.dimensionsPx.height / record.report.dimensionsCss.height).toBeCloseTo(2, 1);

    const tile = await editor.evaluate(async (captureId) => {
      const store = await import(chrome.runtime.getURL("src/store.js"));
      const [first] = await store.getTiles(captureId);
      return {
        widthCss: first.widthCss,
        heightCss: first.heightCss,
        widthPx: first.widthPx,
        heightPx: first.heightPx,
        scaleX: first.scaleX,
        scaleY: first.scaleY
      };
    }, record.id);
    expect(tile.scaleX).toBe(2);
    expect(tile.scaleY).toBe(2);
    expect(tile.widthPx / tile.widthCss).toBe(2);
    expect(tile.heightPx / tile.heightCss).toBe(2);

    await page.bringToFront();
    const region = await run.worker.evaluate(async () =>
      globalThis.__winshotTest.runCapture("region", {
        rect: { left: 200, top: 150, width: 400, height: 240 }
      }, null, { openEditor: false }));
    expect(region, region.error).toMatchObject({ state: "complete" });
    const regionPixelSize = await editor.evaluate(async (id) => {
      const { getRecord, getTiles } = await import(chrome.runtime.getURL("src/store.js"));
      const { report } = await getRecord(id);
      const [tile] = await getTiles(id);
      return { ...report.dimensionsPx, scaleX: tile.scaleX, scaleY: tile.scaleY };
    }, region.captureId);
    expect(regionPixelSize).toEqual({ width: 800, height: 480, scaleX: 2, scaleY: 2 });

    const blank = await run.browser.newPage();
    await blank.goto("chrome://version/");
    const restrictedTarget = editorTarget(run);
    const restrictedPopup = await openPopup(run, blank);
    await restrictedPopup.click("[data-mode='visible']");
    const { record: restricted } = await recordFromEditorTarget(await restrictedTarget);
    expect(restricted.report.dimensionsPx.width / restricted.report.dimensionsCss.width).toBe(2);
    expect(restricted.report.warnings.join(" ")).toMatch(/restricted page/);

    await blank.bringToFront();
    const shortcut = await run.worker.evaluate(() =>
      globalThis.__winshotTest.runCapture("visible", null, null, { openEditor: false }));
    expect(shortcut.state).toBe("complete");
    const shortcutScale = await editor.evaluate(async (id) => {
      const { getTiles } = await import(chrome.runtime.getURL("src/store.js"));
      const [tile] = await getTiles(id);
      return [tile.scaleX, tile.scaleY];
    }, shortcut.captureId);
    expect(shortcutScale).toEqual([2, 2]);
    expect(run.errors).toEqual([]);
  } finally {
    await closeExactExtension(run);
  }
});

test("macOS metaKey works in element picker and popup populates dynamic platform shortcuts", async () => {
  const run = await launchExactExtension();
  try {
    const page = await run.browser.newPage();
    monitorPage(page, run.errors);
    await page.goto("http://127.0.0.1:4173/shadow", { waitUntil: "networkidle0" });

    // Verify popup dynamically populates shortcut badges without hardcoded Windows strings
    const popup = await openPopup(run, page);
    const kbdState = await popup.evaluate(() => ({
      windowKbd: document.querySelector("kbd[data-desktop-hotkey='window']")?.textContent || "",
      brand: document.querySelector("header strong")?.textContent || "",
      hasOptionsBtn: Boolean(document.querySelector("#open-options"))
    }));
    expect(kbdState.brand).toBe("WinShot X");
    expect(kbdState.hasOptionsBtn).toBe(true);
    expect(kbdState.windowKbd.length).toBeGreaterThan(0);

    // Start element picker and use Meta (Cmd) key for exact-node selection inside shadow DOM
    const waitingEditor = editorTarget(run);
    await popup.click("[data-picker='element']");
    await page.waitForSelector("[data-winshot-picker='tip']", { timeout: 10_000 });
    const point = await page.evaluate(() => {
      const item = document.querySelector("fixture-list").shadowRoot.querySelectorAll(".item")[2];
      const rect = item.getBoundingClientRect();
      return { x: rect.x + rect.width / 2, y: rect.y + rect.height / 2 };
    });
    await page.keyboard.down("Meta");
    await page.mouse.move(point.x, point.y);
    await page.mouse.click(point.x, point.y);
    await page.keyboard.up("Meta");

    const { record } = await recordFromEditorTarget(await waitingEditor);
    expect(record, record.error).toMatchObject({ state: "complete" });
    expect(record.report.target).toBe("page-element");
    expect(record.report.dimensionsCss.height).toBeCloseTo(171, 0);
    expect(run.errors).toEqual([]);
  } finally {
    await closeExactExtension(run);
  }
});

test("Survey editor: dark palette, Canvas Fill, zero-jump color picker, annotations + rotation composited into PNG, Copy checkmark & desktop handoff", async () => {
  const run = await launchExactExtension();
  try {
    const page = await run.browser.newPage();
    monitorPage(page, run.errors);
    await page.goto("http://127.0.0.1:4173/body", { waitUntil: "networkidle0" });

    const waitingEditor = editorTarget(run);
    const popup = await openPopup(run, page);
    await popup.click("[data-mode='visible']");
    const { editor, record } = await recordFromEditorTarget(await waitingEditor);
    await popup.close().catch(() => {});

    // 1. Unified WinShot X dark palette + pixel readout + zoom rail
    const uiMetrics = await editor.evaluate(() => ({
      bg: getComputedStyle(document.body).backgroundColor,
      readout: document.querySelector("#pixel-readout").textContent,
      zoomText: document.querySelector("#zoom-level").textContent
    }));
    expect(uiMetrics.bg).toBe("rgb(28, 28, 30)");
    expect(uiMetrics.readout).toBe(`${record.report.dimensionsPx.width} × ${record.report.dimensionsPx.height} px`);
    expect(uiMetrics.zoomText).toMatch(/%$/);

    // 2. Canvas Fill modes (Transparent checkerboard -> Black -> Custom)
    await editor.click("[data-fill='transparent']");
    expect(await editor.$eval("#preview", (n) => n.classList.contains("fill-transparent"))).toBe(true);
    await editor.click("[data-fill='black']");
    expect(await editor.$eval("#preview", (n) => getComputedStyle(n).backgroundColor)).toBe("rgb(0, 0, 0)");
    await editor.click("[data-fill='auto']");

    // 3. Zero-jump Preset <-> Spectrum color picker popover
    await editor.click("#color-picker-trigger");
    await editor.waitForSelector("#color-popover:not([hidden])");
    const presetBox = await editor.$eval("#color-popover", (el) => {
      const r = el.getBoundingClientRect();
      return { width: Math.round(r.width), height: Math.round(r.height) };
    });
    await editor.click("#tab-spectrum");
    const spectrumBox = await editor.$eval("#color-popover", (el) => {
      const r = el.getBoundingClientRect();
      return { width: Math.round(r.width), height: Math.round(r.height) };
    });
    expect(spectrumBox).toEqual(presetBox);
    // Close popover
    await editor.click("#color-picker-trigger");

    // 4. Draw a bright red rectangle annotation, rotate via live 60x28 degree pill, test undo/redo
    await editor.click("[data-tool='rect']");
    const canvasBox = await editor.$eval("#annotation-layer", (el) => {
      const r = el.getBoundingClientRect();
      return { x: r.x, y: r.y, width: r.width, height: r.height };
    });
    await editor.mouse.move(canvasBox.x + 80, canvasBox.y + 80);
    await editor.mouse.down();
    await editor.mouse.move(canvasBox.x + 280, canvasBox.y + 200, { steps: 5 });
    await editor.mouse.up();

    // Verify 60x28 degree pill is visible and updates rotation
    await editor.waitForSelector("#degree-pill-wrap:not([hidden])");
    const pillRect = await editor.$eval("#rotate-degrees", (el) => {
      const r = el.getBoundingClientRect();
      return { width: Math.round(r.width), height: Math.round(r.height) };
    });
    expect(pillRect).toEqual({ width: 60, height: 28 });

    await editor.$eval("#rotate-degrees", (el) => {
      el.value = "15";
      el.dispatchEvent(new Event("input", { bubbles: true }));
      el.dispatchEvent(new Event("change", { bubbles: true }));
    });
    const annoAfterRotate = await editor.evaluate(() => globalThis.__winshotEditorTest.getAnnotations());
    expect(annoAfterRotate).toHaveLength(1);
    expect(annoAfterRotate[0].rotation).toBe(15);

    // Undo and Redo
    await editor.click("#anno-undo");
    expect((await editor.evaluate(() => globalThis.__winshotEditorTest.getAnnotations()))[0].rotation).toBe(0);
    await editor.click("#anno-redo");
    expect((await editor.evaluate(() => globalThis.__winshotEditorTest.getAnnotations()))[0].rotation).toBe(15);

    // 5. Verify annotation composites into exported PNG
    const redPixels = await editor.evaluate(async (captureId) => {
      const store = await import(chrome.runtime.getURL("src/store.js"));
      const exporters = await import(chrome.runtime.getURL("src/exporters.js"));
      const rec = await store.getRecord(captureId);
      const t = await store.getTiles(captureId);
      const blob = await exporters.exportPng(rec, t, () => {}, globalThis.__winshotEditorTest.getExportOptions());
      const bmp = await createImageBitmap(blob);
      const c = new OffscreenCanvas(bmp.width, bmp.height);
      const ctx = c.getContext("2d");
      ctx.drawImage(bmp, 0, 0);
      const data = ctx.getImageData(0, 0, Math.min(450, bmp.width), Math.min(350, bmp.height)).data;
      bmp.close();
      let count = 0;
      for (let i = 0; i < data.length; i += 4) {
        if (data[i] > 235 && data[i + 1] < 90 && data[i + 2] < 80) count++;
      }
      return count;
    }, record.id);
    expect(redPixels).toBeGreaterThan(200);

    // 6. Copy checkmark feedback + Copy text + Desktop Handoff (fallback clipboard + winshot://)
    await editor.evaluate(() => {
      window.__clip = { pngWrites: 0, text: null, protocolUrls: [] };
      navigator.clipboard.write = async () => { window.__clip.pngWrites++; };
      navigator.clipboard.writeText = async (txt) => { window.__clip.text = txt; };
      const origClick = HTMLAnchorElement.prototype.click;
      HTMLAnchorElement.prototype.click = function () {
        if (this.href?.startsWith("winshot://")) {
          window.__clip.protocolUrls.push(this.href);
          return;
        }
        return origClick.call(this);
      };
    });

    await editor.click("#copy-clipboard");
    await editor.waitForSelector("#copy-clipboard.copied");
    expect(await editor.$eval("#copy-clipboard", (el) => el.textContent)).toContain("✓");
    expect(await editor.evaluate(() => window.__clip.pngWrites)).toBe(1);

    await editor.click("#copy-text");
    await editor.waitForSelector("#copy-text.copied");
    expect((await editor.evaluate(() => window.__clip.text)).length).toBeGreaterThan(5);

    await editor.click("#open-desktop");
    await expect.poll(() => editor.evaluate(() => window.__clip.protocolUrls)).toContain("winshot://load-clipboard?then=edit");

    await editor.click("#pin-desktop");
    await expect.poll(() => editor.evaluate(() => window.__clip.protocolUrls)).toContain("winshot://load-clipboard?then=pin");
    await editor.click("#quick-access");
    await expect.poll(() => editor.evaluate(() => window.__clip.protocolUrls)).toContain("winshot://load-clipboard?then=overlay");
    expect(await editor.$eval("#toast", (node) => node.textContent)).toBe("Sent to clipboard & requested WinShot X.");

    expect(run.errors).toEqual([]);
  } finally {
    await closeExactExtension(run);
  }
});

test("upgraded Color Picker: HEX/RGB/HSL/CMYK copy checkmarks, live WCAG + APCA, Set Background/Swap, persisted recent swatches", async () => {
  const run = await launchExactExtension();
  try {
    const picker = await run.browser.newPage();
    monitorPage(picker, run.errors);
    await picker.goto(`chrome-extension://${run.extension.id}/src/color.html`, { waitUntil: "domcontentloaded" });
    await picker.waitForSelector("#eyedropper");

    await picker.evaluate(() => {
      window.__copied = [];
      window.EyeDropper = class {
        async open() { return { sRGBHex: "#0a84ff" }; }
      };
      navigator.clipboard.writeText = async (val) => { window.__copied.push(val); };
    });

    await picker.click("#eyedropper");
    await picker.waitForFunction(() => document.querySelector("#hex").value === "#0A84FF");

    const fields = await picker.evaluate(() => ({
      hex: document.querySelector("#hex").value,
      rgb: document.querySelector("#rgb").value,
      hsl: document.querySelector("#hsl").value,
      cmyk: document.querySelector("#cmyk").value,
      whiteMetrics: document.querySelector("#contrast-white .contrast-metrics").textContent,
      blackMetrics: document.querySelector("#contrast-black .contrast-metrics").textContent
    }));
    expect(fields.hex).toBe("#0A84FF");
    expect(fields.rgb).toBe("rgb(10, 132, 255)");
    expect(fields.hsl).toBe("hsl(210, 100%, 52%)");
    expect(fields.cmyk).toBe("cmyk(96%, 48%, 0%, 0%)");
    expect(fields.whiteMetrics).toContain(":1");
    expect(fields.whiteMetrics).toContain("Lc");
    expect(fields.blackMetrics).toContain(":1");

    await picker.click("#copy-rgb");
    await picker.waitForSelector("#copy-rgb.copied");
    await picker.click("#copy-hsl");
    await picker.click("#copy-cmyk");
    expect(await picker.evaluate(() => window.__copied)).toEqual([
      "#0A84FF",
      "rgb(10, 132, 255)",
      "hsl(210, 100%, 52%)",
      "cmyk(96%, 48%, 0%, 0%)"
    ]);

    // Set Background and Swap
    await picker.click("#set-bg");
    expect(await picker.$eval("#custom-bg-label", (el) => el.textContent)).toBe("vs #0A84FF");
    await picker.click("#swap-fg-bg");
    expect(await picker.$eval("#hex", (el) => el.value)).toBe("#0A84FF");

    await picker.evaluate(() => {
      window.EyeDropper = class { async open() { return { sRGBHex: "#0B6FFA" }; } };
    });
    await picker.click("#eyedropper");
    await picker.waitForFunction(() => document.querySelector("#contrast-white .contrast-metrics").textContent.includes("4.49:1"));
    const grade = await picker.$eval("#contrast-white", (row) => row.textContent);
    expect(grade).toContain("AA Large");
    expect(grade).not.toContain("4.50:1");

    // Persisted recent swatches survive reload
    await picker.reload({ waitUntil: "domcontentloaded" });
    await picker.waitForSelector(".recent-swatch[data-color='#0A84FF']");
    expect(run.errors).toEqual([]);
  } finally {
    await closeExactExtension(run);
  }
});

test("Options page persists settings including JPEG/WebP quality and History inline actions work without row navigation", async () => {
  const run = await launchExactExtension();
  try {
    // 1. Options page persistence
    const options = await run.browser.newPage();
    monitorPage(options, run.errors);
    await options.goto(`chrome-extension://${run.extension.id}/src/options.html`, { waitUntil: "domcontentloaded" });
    await options.waitForSelector("#opt-quality");

    await options.$eval("#opt-quality", (el) => {
      el.value = "55";
      el.dispatchEvent(new Event("input", { bubbles: true }));
      el.dispatchEvent(new Event("change", { bubbles: true }));
    });
    await options.$eval("#opt-settle", (el) => {
      el.value = "1200";
      el.dispatchEvent(new Event("change", { bubbles: true }));
    });
    await options.click("#opt-auto-desktop");

    await options.reload({ waitUntil: "domcontentloaded" });
    await options.waitForSelector("#opt-quality");
    const persisted = await options.evaluate(() => ({
      quality: document.querySelector("#opt-quality").value,
      settle: document.querySelector("#opt-settle").value,
      autoDesktop: document.querySelector("#opt-auto-desktop").checked
    }));
    expect(persisted).toEqual({ quality: "55", settle: "1200", autoDesktop: true });

    // Disable autoOpenDesktop before running a capture for the history test
    await options.click("#opt-auto-desktop");
    await options.close();

    // 2. Capture one page and test History inline Copy, Open in WinShot X, and Delete actions
    const page = await run.browser.newPage();
    monitorPage(page, run.errors);
    await page.goto("http://127.0.0.1:4173/body", { waitUntil: "networkidle0" });
    const waitingEditor = editorTarget(run);
    const popup = await openPopup(run, page);
    await popup.click("[data-mode='visible']");
    const { editor } = await recordFromEditorTarget(await waitingEditor);
    await editor.close();
    await popup.close().catch(() => {});

    const history = await run.browser.newPage();
    monitorPage(history, run.errors);
    await history.goto(`chrome-extension://${run.extension.id}/src/history.html`, { waitUntil: "domcontentloaded" });
    await history.waitForSelector(".row .action-copy");

    await history.evaluate(() => {
      window.__hist = { copied: 0, urls: [] };
      navigator.clipboard.write = async () => { window.__hist.copied++; };
      HTMLAnchorElement.prototype.click = function () {
        if (this.href?.startsWith("winshot://")) window.__hist.urls.push(this.href);
      };
    });

    await history.click(".row .action-copy");
    await history.waitForSelector(".row .action-copy.copied");
    expect(history.url()).toContain("/src/history.html");
    expect(await history.evaluate(() => window.__hist.copied)).toBe(1);

    await history.click(".row .action-desktop");
    await expect.poll(() => history.evaluate(() => window.__hist.urls)).toContain("winshot://load-clipboard?then=edit");
    expect(history.url()).toContain("/src/history.html");

    await history.click(".row .action-delete");
    await history.waitForFunction(() => document.querySelectorAll(".row").length === 0 && !document.querySelector("#empty").hidden);
    expect(run.errors).toEqual([]);
  } finally {
    await closeExactExtension(run);
  }
});

async function syntheticEditor(run, qr = false) {
  const page = await run.browser.newPage();
  const root = `chrome-extension://${run.extension.id}`;
  await page.goto(`${root}/src/history.html`);
  await page.evaluate(async (matrix) => {
    const { putRecord, putTile } = await import(chrome.runtime.getURL("src/store.js"));
    const qr = Boolean(matrix);
    const dimensions = { width: 300, height: qr ? 980 : 260 };
    const snippets = [
      { text: "keep-visible", x: 123, y: 80, width: 20, height: 5 },
      { text: "secret-blur", x: 85, y: 110, width: 6, height: 5 },
      { text: "secret-pixel", x: 185, y: 110, width: 6, height: 5 },
      { text: "secret-crossing", x: 27, y: 100, width: 8, height: 5 },
      { text: "secret-outside", x: 5, y: 100, width: 12, height: 5 }
    ];
    await putRecord({
      id: "synthetic", state: "complete", sourceTitle: "secret-blur", sourceUrl: "https://fixture.test/secret-pixel",
      report: { dimensionsPx: dimensions, dimensionsCss: dimensions, tileCount: qr ? 7 : 1 },
      semantics: {
        text: qr ? [] : snippets.map((entry) => ({ ...entry, fontSize: 10 })),
        links: qr ? [] : snippets.map(({ text, ...entry }) => ({ ...entry, url: `https://fixture.test/${text}` }))
      }
    });
    const canvas = new OffscreenCanvas(qr ? 300 : 260, qr ? 140 : 260);
    const ctx = canvas.getContext("2d");
    ctx.fillStyle = "white";
    ctx.fillRect(0, 0, canvas.width, canvas.height);
    if (!qr) {
      ctx.fillStyle = "black";
      for (let x = 0; x < canvas.width; x += 4) ctx.fillRect(x, 0, 2, canvas.height);
    }
    const plain = await canvas.convertToBlob();
    for (let index = 0; index < (qr ? 7 : 1); index++) {
      let blob = plain;
      if (index === 6) {
        ctx.fillStyle = "black";
        matrix.forEach((row, y) => [...row].forEach((bit, x) => {
          if (bit === "1") ctx.fillRect(25 + x * 4, 25 + y * 4, 4, 4);
        }));
        blob = await canvas.convertToBlob();
      }
      await putTile({
        captureId: "synthetic", index, blob,
        destXPx: 0, destYPx: index * canvas.height, widthPx: canvas.width, heightPx: canvas.height
      });
    }
  }, qr ? seventhTileQr : null);
  await page.goto(`${root}/src/editor.html?id=synthetic`);
  await page.waitForFunction(() => document.querySelector("#tile-layer img")?.naturalWidth);
  return page;
}

async function dragMark(editor, start, end) {
  const box = await editor.$eval("#annotation-layer", (node) => {
    const rect = node.getBoundingClientRect();
    return { x: rect.left, y: rect.top, sx: rect.width / node.width, sy: rect.height / node.height };
  });
  const move = ([x, y]) => editor.mouse.move(box.x + x * box.sx, box.y + y * box.sy);
  await move(start);
  await editor.mouse.down();
  await move(end);
  await editor.mouse.up();
}

async function patchClipboardAndDownloads(editor) {
  await editor.evaluate(() => {
    window.testOutput = { text: [], downloads: [], urls: [], png: [] };
    navigator.clipboard.writeText = async (text) => window.testOutput.text.push(text);
    navigator.clipboard.write = async ([item]) => window.testOutput.png.push(await item.getType("image/png"));
    HTMLAnchorElement.prototype.click = function () {
      if (this.href.startsWith("winshot://")) window.testOutput.urls.push(this.href);
      if (this.href.startsWith("blob:")) window.testOutput.downloads.push(fetch(this.href).then((r) => r.blob()));
    };
  });
}

function pdfImageStream(bytes, colorSpace) {
  const binary = bytes.toString("latin1");
  const match = new RegExp(`/ColorSpace /${colorSpace} /Filter /FlateDecode[^>]*?/Length (\\d+) >>\nstream\n`).exec(binary);
  expect(match).not.toBeNull();
  const start = match.index + match[0].length;
  return inflateSync(bytes.subarray(start, start + Number(match[1])));
}

test("rotated masks match preview, PNG, JPEG, WebP, PDF and Quick Access and strip masked/cropped text and links", async () => {
  const run = await launchExactExtension();
  try {
    const editor = await syntheticEditor(run);
    await patchClipboardAndDownloads(editor);
    await editor.click("[data-fill='transparent']");
    await editor.click("[data-tool='redact']");
    for (const [style, x] of [["blur", 50], ["pixelate", 150]]) {
      await editor.select("#redact-style", style);
      await dragMark(editor, [x, 122], [x + 80, 142]);
      await editor.$eval("#rotate-degrees", (node) => {
        node.value = "90";
        node.dispatchEvent(new Event("input", { bubbles: true }));
        node.dispatchEvent(new Event("change", { bubbles: true }));
      });
    }
    await editor.click("[data-tool='select']");
    await editor.mouse.click(5, 5);
    await editor.evaluate(() => globalThis.__winshotEditorTest.setCrop({ x: 30, y: 4, width: 250, height: 200 }));

    await editor.click("#copy-text");
    await editor.waitForSelector("#copy-text.copied");
    expect(await editor.evaluate(() => window.testOutput.text)).toEqual(["keep-visible"]);

    for (const id of ["save-png", "save-jpeg", "save-webp", "save-pdf"]) {
      await editor.click(`#${id}`);
      await editor.waitForSelector(`#${id}:enabled`);
    }
    await editor.click("#quick-access");
    await editor.waitForFunction(() => window.testOutput.urls.includes("winshot://load-clipboard?then=overlay"));

    const read = await editor.evaluate(async () => {
      const points = [[88, 110], [188, 110], [88, 188], [112, 134], [188, 185], [220, 134], [88, 131], [88, 132]];
      const pixel = (ctx, x, y) => [...ctx.getImageData(x, y, 1, 1).data];
      const preview = document.querySelector("#annotation-layer").getContext("2d");
      const samples = [points.map(([x, y]) => pixel(preview, x, y))];
      for (const item of [...window.testOutput.downloads.slice(0, 3), ...window.testOutput.png]) {
        const bitmap = await createImageBitmap(await item);
        const canvas = new OffscreenCanvas(bitmap.width, bitmap.height);
        const ctx = canvas.getContext("2d");
        ctx.drawImage(bitmap, 0, 0);
        samples.push(points.map(([x, y]) => pixel(ctx, x - 30, y - 4)));
        bitmap.close();
      }
      return { samples, pdf: Array.from(new Uint8Array(await (await window.testOutput.downloads[3]).arrayBuffer())) };
    });
    expect(read.samples).toHaveLength(5);
    for (const pixels of read.samples) {
      for (const [index, sample] of pixels.entries()) {
        if (index < 2 || index >= 6) expect(sample[0]).toBeGreaterThan(75);
        else expect(sample[0]).toBeLessThan(35);
      }
    }
    expect(read.samples[1]).toEqual(read.samples[4]);

    const pdf = Buffer.from(read.pdf);
    expect(pdf.toString("latin1")).toContain("/SMask");
    expect(pdf.toString("latin1")).not.toMatch(/secret-(blur|pixel|crossing|outside)/);
    const alpha = pdfImageStream(pdf, "DeviceGray");
    expect(alpha[30 * 250 + 245]).toBe(0);
    expect(alpha[106 * 250 + 58]).toBe(255);
    const rgb = pdfImageStream(pdf, "DeviceRGB");
    expect(rgb[(106 * 250 + 58) * 3]).toBeGreaterThan(75);
    expect(rgb[(106 * 250 + 158) * 3]).toBeGreaterThan(75);
    expect(rgb[(130 * 250 + 82) * 3]).toBe(0);

    async function inspect(bytes) {
      const loading = getDocument({ data: new Uint8Array(bytes), verbosity: 0 });
      const document = await loading.promise;
      try {
        const page = await document.getPage(1);
        const text = (await page.getTextContent()).items.map((item) => item.str);
        const links = (await page.getAnnotations()).map((item) => item.url);
        expect(text.filter(Boolean)).toEqual(["keep-visible", "Page 1 of 1"]);
        expect(links).toEqual(["https://fixture.test/keep-visible"]);
      } finally {
        await loading.destroy();
      }
    }
    await inspect(pdf);
    await editor.click("#pdf-options summary");
    await editor.select("#pdf-layout", "single");
    await editor.click("#save-pdf");
    await editor.waitForSelector("#save-pdf:enabled");
    const single = await editor.evaluate(async () =>
      Array.from(new Uint8Array(await (await window.testOutput.downloads[4]).arrayBuffer())));
    await inspect(single);
  } finally {
    await closeExactExtension(run);
  }
});

test("Copy text scans a seventh tile with the bundled QR reader and excludes a cropped-out QR", async () => {
  const run = await launchExactExtension();
  try {
    const editor = await syntheticEditor(run, true);
    await patchClipboardAndDownloads(editor);
    await editor.evaluate(() => { window.BarcodeDetector = undefined; });
    await editor.click("#copy-text");
    await editor.waitForSelector("#copy-text.copied");
    expect(await editor.evaluate(() => window.testOutput.text)).toEqual(["QR: tile-seven"]);
    await editor.evaluate(() => globalThis.__winshotEditorTest.setCrop({ x: 0, y: 0, width: 300, height: 800 }));
    await editor.click("#copy-text");
    await editor.waitForFunction(() => document.querySelector("#toast").textContent.includes("Try OCR or QR scanning"));
    expect(await editor.evaluate(() => window.testOutput.text)).toEqual(["QR: tile-seven"]);
  } finally {
    await closeExactExtension(run);
  }
});

test("editor grip drag, Spectrum hue, mark shortcuts and live Options quality", async () => {
  const run = await launchExactExtension();
  try {
    const editor = await syntheticEditor(run);
    await patchClipboardAndDownloads(editor);
    await editor.click("[data-tool='rect']");
    await dragMark(editor, [35, 50], [49, 64]);
    await editor.click("[data-tool='select']");
    await dragMark(editor, [42, 50], [42, 30]);
    const marks = () => editor.evaluate(() => globalThis.__winshotEditorTest.getAnnotations());
    expect((await marks())[0]).toMatchObject({ x: 35, y: 30, width: 14, height: 34 });

    await editor.click("[data-tool='line']");
    await dragMark(editor, [70, 80], [140, 80]);
    await editor.click("[data-tool='select']");
    const line = (await marks())[1];
    await dragMark(editor, [line.x2 + 2, line.y2 + 2], [line.x2 + 27, line.y2 + 2]);
    const resized = (await marks())[1];
    expect(resized.y1).toBe(line.y1);
    expect(resized.y2).toBe(line.y2);
    expect(resized.x2 - line.x2).toBeCloseTo(25, 0);

    await editor.keyboard.down("Control");
    await editor.keyboard.press("c");
    await editor.keyboard.up("Control");
    await editor.keyboard.down("Meta");
    await editor.keyboard.press("v");
    await editor.keyboard.up("Meta");
    const pasted = (await marks())[2];
    expect(pasted).toMatchObject({ type: "line", x1: resized.x1 + 16, y2: resized.y2 + 16 });
    expect(pasted.id).not.toBe(resized.id);
    await editor.click("#anno-undo");
    expect(await marks()).toHaveLength(2);
    await editor.keyboard.down("Control");
    await editor.keyboard.press("c");
    await editor.keyboard.up("Control");
    await editor.waitForSelector("#copy-clipboard.copied");
    expect(await editor.evaluate(() => window.testOutput.png.length)).toBe(1);

    await editor.click("#color-picker-trigger");
    await editor.click("#tab-spectrum");
    await editor.$eval("#spectrum-hue", (node) => {
      node.value = "215";
      node.dispatchEvent(new Event("input", { bubbles: true }));
    });
    const spectrum = await editor.$eval("#spectrum-canvas", (node) => {
      const { x, y, width, height } = node.getBoundingClientRect();
      return { x, y, width, height };
    });
    await editor.mouse.move(spectrum.x + 3, spectrum.y + 3);
    await editor.mouse.down();
    await editor.mouse.move(spectrum.x - 2, spectrum.y - 2);
    expect(await editor.$eval("#popover-hex", (node) => node.value)).toBe("#FFFFFF");
    await editor.mouse.move(spectrum.x + spectrum.width + 2, spectrum.y + spectrum.height + 2);
    expect(await editor.$eval("#popover-hex", (node) => node.value)).toBe("#000000");
    await editor.mouse.move(spectrum.x + spectrum.width + 2, spectrum.y - 2);
    await editor.mouse.up();
    expect(await editor.$eval("#spectrum-hue", (node) => node.value)).toBe("215");
    expect(await editor.$eval("#popover-hex", (node) => node.value)).toBe("#006AFF");

    const options = await run.browser.newPage();
    await options.goto(`chrome-extension://${run.extension.id}/src/options.html`);
    await options.waitForFunction(() => document.querySelector("#opt-quality").value === "90");
    await options.$eval("#opt-quality", (node) => {
      node.value = "43";
      node.dispatchEvent(new Event("change", { bubbles: true }));
    });
    const getSettings = () => editor.evaluate(async () =>
      (await import(chrome.runtime.getURL("src/settings.js"))).loadSettings());
    await expect.poll(async () => (await getSettings()).imageQuality).toBe(0.43);
    await editor.bringToFront();
    await editor.click("[data-fill='transparent']");
    await expect.poll(async () => (await getSettings()).canvasFill).toBe("transparent");
    await editor.click("#pdf-options summary");
    await editor.select("#pdf-layout", "single");
    await editor.click("#save-pdf");
    await editor.waitForFunction(() => window.testOutput.downloads.length === 1);
    expect(await getSettings()).toMatchObject({ imageQuality: 0.43, canvasFill: "transparent", pdf: { layout: "single" } });
  } finally {
    await closeExactExtension(run);
  }
});

test("Browser window rejects an empty native reply and requests protocol in a child frame", async () => {
  const run = await launchExactExtension();
  try {
    const blank = await run.browser.newPage();
    await blank.goto("about:blank");
    const popup = await openPopup(run, blank);
    await popup.evaluate(() => {
      chrome.permissions.contains = async () => true;
      chrome.runtime.sendNativeMessage = (_host, _payload, callback) => callback();
      window.protocol = null;
      HTMLAnchorElement.prototype.click = function () {
        window.protocol = { url: this.href, targetsFrame: Boolean(document.querySelector(`iframe[name="${this.target}"]`)) };
      };
    });
    await popup.click("#browser-window");
    await popup.waitForFunction(() => window.protocol);
    expect(await popup.evaluate(() => window.protocol)).toEqual({ url: "winshot://capture-window", targetsFrame: true });
    expect(await popup.$eval("#status", (node) => node.textContent)).toMatch(/Asked WinShot X desktop/);
    expect(blank.isClosed()).toBe(false);
    expect(blank.url()).toBe("about:blank");
  } finally {
    await closeExactExtension(run);
  }
});
