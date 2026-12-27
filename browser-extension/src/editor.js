import { getRecord, getTiles } from "./store.js";
import { exportJpeg, exportPdf, exportPng, exportWebp, isVisibleCaptureRect, visibleCaptureSemantics } from "./exporters.js";
import { SETTINGS_KEY, loadSettings, normalizeHexColor, normalizeSettings, updateSettings } from "./settings.js";
import { HANDOFF_ACTIONS, handoffImageToDesktop } from "./desktopBridge.js";
import { hexToHsv, hsvToHex } from "./colorMath.js";
import { createMorphIcon } from "./morphIcon.js";
import {
  SURVEY_PRESET_COLORS,
  clampCropRect,
  createHistoryStack,
  drawAnnotations,
  drawSurveySelection,
  getAnnotationBounds,
  getSelectionHandles,
  hitTestAnnotation,
  hitTestSelectionHandle,
  isRedaction,
  moveAnnotation,
  normalizeDegrees,
  normalizeRect,
  resizeAnnotation,
  resolveCanvasFill,
  rotatePoint
} from "./annotations.js";

const params = new URLSearchParams(location.search);
const id = params.get("id");
const autoDesktop = params.get("autoDesktop") === "1";

const title = document.querySelector("#title");
const stateNode = document.querySelector("#state");
const reportNode = document.querySelector("#report");
const warningsNode = document.querySelector("#warnings");
const stage = document.querySelector("#stage");
const previewFrame = document.querySelector("#preview-frame");
const preview = document.querySelector("#preview");
const tileLayer = document.querySelector("#tile-layer");
const overlayCanvas = document.querySelector("#annotation-layer");
const inlineTextEditor = document.querySelector("#inline-text-editor");
const toast = document.querySelector("#toast");
const headerButtons = [...document.querySelectorAll("header button")];
const toolbarButtons = [...document.querySelectorAll(".survey-toolbar button, .zoom-rail button")];

const copyButton = document.querySelector("#copy-clipboard");
const copyTextButton = document.querySelector("#copy-text");
const openDesktopButton = document.querySelector("#open-desktop");
const pinDesktopButton = document.querySelector("#pin-desktop");
const quickAccessButton = document.querySelector("#quick-access");
const zoomLevelNode = document.querySelector("#zoom-level");
const pixelReadoutNode = document.querySelector("#pixel-readout");
const cropBadgeNode = document.querySelector("#crop-badge");

const colorTrigger = document.querySelector("#color-picker-trigger");
const activeColorDot = document.querySelector("#active-color-dot");
const colorPopover = document.querySelector("#color-popover");
const presetGrid = document.querySelector("#preset-grid");
const panePresets = document.querySelector("#pane-presets");
const paneSpectrum = document.querySelector("#pane-spectrum");
const spectrumCanvas = document.querySelector("#spectrum-canvas");
const spectrumHueInput = document.querySelector("#spectrum-hue");
const popoverHexInput = document.querySelector("#popover-hex");
const popoverPreview = document.querySelector("#popover-preview");
const strokeWidthSelect = document.querySelector("#stroke-width");
const redactStyleWrap = document.querySelector("#redact-style-wrap");
const redactStyleSelect = document.querySelector("#redact-style");
const degreePillWrap = document.querySelector("#degree-pill-wrap");
const rotateDegreesInput = document.querySelector("#rotate-degrees");
const applyCropButton = document.querySelector("#apply-crop");
const clearCropButton = document.querySelector("#clear-crop");
const undoButton = document.querySelector("#anno-undo");
const redoButton = document.querySelector("#anno-redo");
const deleteButton = document.querySelector("#anno-delete");
const clearButton = document.querySelector("#anno-clear");

const fillChips = [...document.querySelectorAll("#canvas-fill-modes .chip")];
const customFillRow = document.querySelector("#custom-fill-row");
const canvasFillColorInput = document.querySelector("#canvas-fill-color");
const canvasFillHexInput = document.querySelector("#canvas-fill-hex");

let record;
let tiles = [];
let settings = await loadSettings();
const objectUrls = [];
const previewTiles = [];
let previewBase = null;

let imageSize = { width: 0, height: 0 };
let overlayBackingScale = 1;
let zoom = 1;
let activeTool = "select";
let activeColor = "#FF453A";
let activeStrokeWidth = 4;
let activeRedactStyle = "blur";
let canvasFillMode = settings.canvasFill || "auto";
let canvasFillColor = settings.canvasFillColor || "#1C1C1E";

let annotations = [];
let selectedId = null;
let copiedMark = null;
let pasteCount = 0;
let activeCrop = null;
let pendingCrop = null;
let nextCounter = 1;
const history = createHistoryStack({ annotations: [], activeCrop: null, nextCounter: 1 });

let dragState = null; // { kind: 'draw'|'move'|'resize'|'rotate'|'crop', ... }
let spectrumHsv = hexToHsv(activeColor);

const CANVAS_FILL_ICONS = Object.freeze({
  auto: "fillAuto",
  transparent: "fillTransparent",
  white: "fillWhite",
  black: "fillBlack",
  custom: "fillCustom"
});

const morphOpts = { getEnabled: () => settings.morphIcons !== false };
const copyMorphIcon = createMorphIcon(document.querySelector("#copy-clipboard-icon"), "copy", morphOpts);
const copyTextMorphIcon = createMorphIcon(document.querySelector("#copy-text-icon"), "text", morphOpts);
const canvasFillMorphIcon = createMorphIcon(
  document.querySelector("#canvas-fill-icon"),
  CANVAS_FILL_ICONS[canvasFillMode] || "fillAuto",
  morphOpts
);
const colorModeMorphIcon = createMorphIcon(document.querySelector("#color-mode-icon"), "presets", morphOpts);
const morphControllers = [copyMorphIcon, copyTextMorphIcon, canvasFillMorphIcon, colorModeMorphIcon];

function syncMorphIconSetting(enabled) {
  for (const controller of morphControllers) controller.setEnabled(enabled);
}

chrome.storage?.onChanged?.addListener((changes, areaName) => {
  if (areaName !== "local" || !changes[SETTINGS_KEY]) return;
  settings = normalizeSettings(changes[SETTINGS_KEY].newValue);
  syncMorphIconSetting(settings.morphIcons);
});

function showToast(message) {
  toast.textContent = message;
  toast.classList.add("show");
  clearTimeout(showToast.timer);
  showToast.timer = setTimeout(() => toast.classList.remove("show"), 3500);
}

function setButtonLabel(button, text, { copiedMark = false } = {}) {
  const labelNode = button.querySelector(".btn-label");
  if (!labelNode) {
    button.textContent = copiedMark ? `✓ ${text}` : text;
    return;
  }
  labelNode.textContent = "";
  if (copiedMark) {
    const sr = document.createElement("span");
    sr.className = "sr-only";
    sr.setAttribute("aria-hidden", "true");
    sr.textContent = "✓ ";
    labelNode.append(sr, document.createTextNode(text));
  } else {
    labelNode.textContent = text;
  }
}

function flashButtonCheckmark(button, morphIcon, baseIcon, label = "Copied") {
  clearTimeout(button._checkTimer);
  const labelNode = button.querySelector(".btn-label");
  const original = button.dataset.origLabel || (labelNode ? labelNode.textContent : button.textContent);
  button.dataset.origLabel = original;
  button.classList.add("copied");
  setButtonLabel(button, label, { copiedMark: true });
  morphIcon?.setIcon("check");
  button._checkTimer = setTimeout(() => {
    button.classList.remove("copied");
    setButtonLabel(button, original);
    morphIcon?.setIcon(baseIcon);
  }, 1200);
}

function addReport(label, value) {
  const dt = document.createElement("dt");
  const dd = document.createElement("dd");
  dt.textContent = label;
  dd.textContent = value;
  reportNode.append(dt, dd);
}

function currentExportOptions() {
  return {
    quality: settings.imageQuality,
    canvasFill: canvasFillMode,
    canvasFillColor,
    annotations: annotations.map((item) => ({ ...item })),
    crop: activeCrop ? { ...activeCrop } : null
  };
}

function selectedAnnotation() {
  return annotations.find((item) => item.id === selectedId) || null;
}

function commitHistory() {
  history.push({ annotations, activeCrop, nextCounter });
  syncToolbarState();
}

function restoreSnapshot(snapshot) {
  if (!snapshot) return;
  annotations = snapshot.annotations || [];
  activeCrop = snapshot.activeCrop || null;
  nextCounter = snapshot.nextCounter || 1;
  if (!annotations.some((item) => item.id === selectedId)) selectedId = null;
  pendingCrop = null;
  updatePixelReadout();
  syncToolbarState();
  renderOverlay();
}

function updatePixelReadout() {
  if (!imageSize.width || !imageSize.height) {
    pixelReadoutNode.textContent = "— × — px";
    cropBadgeNode.hidden = true;
    return;
  }
  const w = activeCrop ? activeCrop.width : imageSize.width;
  const h = activeCrop ? activeCrop.height : imageSize.height;
  pixelReadoutNode.textContent = `${w} × ${h} px`;
  cropBadgeNode.hidden = !activeCrop;
}

function applyZoom(nextZoom) {
  if (!imageSize.width || !imageSize.height) return;
  zoom = Math.max(0.1, Math.min(4, Number(nextZoom) || 1));
  preview.style.transform = `scale(${zoom})`;
  previewFrame.style.width = `${Math.ceil(imageSize.width * zoom)}px`;
  previewFrame.style.height = `${Math.ceil(imageSize.height * zoom)}px`;
  zoomLevelNode.textContent = `${Math.round(zoom * 100)}%`;
  renderOverlay();
}

function fitZoom() {
  if (!imageSize.width) return;
  const available = Math.max(320, (stage.clientWidth || innerWidth - 340) - 56);
  applyZoom(imageSize.width > available ? available / imageSize.width : 1);
}

function applyCanvasFillPreview() {
  previewBase = null;
  const resolved = resolveCanvasFill(canvasFillMode, canvasFillColor, { supportsAlpha: true });
  preview.classList.toggle("fill-transparent", resolved.transparent);
  preview.style.backgroundColor = resolved.transparent ? "" : (resolved.fillStyle || "#FFFFFF");
  for (const chip of fillChips) {
    const active = chip.dataset.fill === canvasFillMode;
    chip.classList.toggle("active", active);
    chip.setAttribute("aria-pressed", String(active));
  }
  customFillRow.hidden = canvasFillMode !== "custom";
  canvasFillColorInput.value = canvasFillColor;
  canvasFillHexInput.value = canvasFillColor;
  canvasFillMorphIcon.setIcon(CANVAS_FILL_ICONS[canvasFillMode] || "fillAuto");
  renderOverlay();
}

function setActiveTool(tool) {
  activeTool = tool;
  for (const btn of document.querySelectorAll("[data-tool]")) {
    btn.classList.toggle("active", btn.dataset.tool === tool);
  }
  overlayCanvas.style.cursor = tool === "select" ? "default" : "crosshair";
  if (tool !== "crop") pendingCrop = null;
  syncToolbarState();
  renderOverlay();
}

function syncToolbarState() {
  const sel = selectedAnnotation();
  undoButton.disabled = !history.canUndo();
  redoButton.disabled = !history.canRedo();
  deleteButton.disabled = !sel;
  clearButton.disabled = annotations.length === 0 && !activeCrop;

  const showRedact = activeTool === "redact" || sel?.type === "redact";
  redactStyleWrap.hidden = !showRedact;
  if (sel?.type === "redact") redactStyleSelect.value = sel.redactStyle || "blur";

  const showDegrees = Boolean(sel);
  degreePillWrap.hidden = !showDegrees;
  if (sel) rotateDegreesInput.value = String(normalizeDegrees(sel.rotation || 0));

  applyCropButton.hidden = !pendingCrop;
  clearCropButton.hidden = !activeCrop && !pendingCrop;
}

function setColorValue(hex, { updateSelected = true, hsv = null } = {}) {
  const clean = normalizeHexColor(hex, activeColor);
  activeColor = clean;
  spectrumHsv = hsv || hexToHsv(clean, spectrumHsv.h);
  activeColorDot.style.backgroundColor = clean;
  popoverPreview.style.backgroundColor = clean;
  popoverHexInput.value = clean;
  spectrumHueInput.value = String(Math.round(spectrumHsv.h));
  for (const btn of presetGrid.querySelectorAll(".preset-swatch")) {
    btn.classList.toggle("active", btn.dataset.color === clean);
  }
  drawSpectrumCanvas();
  if (updateSelected) {
    const sel = selectedAnnotation();
    if (sel && sel.type !== "redact") {
      sel.color = clean;
      commitHistory();
      renderOverlay();
    }
  }
}

function drawSpectrumCanvas() {
  const ctx = spectrumCanvas.getContext("2d");
  const w = spectrumCanvas.width;
  const h = spectrumCanvas.height;
  const pure = hsvToHex(spectrumHsv.h, 1, 1);
  ctx.fillStyle = pure;
  ctx.fillRect(0, 0, w, h);

  const whiteGrad = ctx.createLinearGradient(0, 0, w, 0);
  whiteGrad.addColorStop(0, "#FFFFFF");
  whiteGrad.addColorStop(1, "rgba(255,255,255,0)");
  ctx.fillStyle = whiteGrad;
  ctx.fillRect(0, 0, w, h);

  const blackGrad = ctx.createLinearGradient(0, 0, 0, h);
  blackGrad.addColorStop(0, "rgba(0,0,0,0)");
  blackGrad.addColorStop(1, "#000000");
  ctx.fillStyle = blackGrad;
  ctx.fillRect(0, 0, w, h);

  const px = spectrumHsv.s * w;
  const py = (1 - spectrumHsv.v) * h;
  ctx.beginPath();
  ctx.arc(px, py, 6, 0, Math.PI * 2);
  ctx.lineWidth = 2;
  ctx.strokeStyle = "#FFFFFF";
  ctx.stroke();
  ctx.beginPath();
  ctx.arc(px, py, 7.5, 0, Math.PI * 2);
  ctx.lineWidth = 1;
  ctx.strokeStyle = "#000000";
  ctx.stroke();
}

function initColorPopover() {
  for (const hex of SURVEY_PRESET_COLORS) {
    const swatch = document.createElement("button");
    swatch.type = "button";
    swatch.className = "preset-swatch";
    swatch.style.backgroundColor = hex;
    swatch.dataset.color = hex;
    swatch.title = hex;
    swatch.setAttribute("aria-label", `Choose color ${hex}`);
    swatch.addEventListener("click", () => setColorValue(hex));
    presetGrid.append(swatch);
  }

  for (const tabBtn of document.querySelectorAll("[data-color-tab]")) {
    tabBtn.addEventListener("click", () => {
      const target = tabBtn.dataset.colorTab;
      for (const candidate of document.querySelectorAll("[data-color-tab]")) {
        const isCurrent = candidate.dataset.colorTab === target;
        candidate.classList.toggle("active", isCurrent);
        candidate.setAttribute("aria-selected", String(isCurrent));
      }
      panePresets.hidden = target !== "presets";
      paneSpectrum.hidden = target !== "spectrum";
      colorModeMorphIcon.setIcon(target === "spectrum" ? "spectrum" : "presets");
      if (target === "spectrum") drawSpectrumCanvas();
    });
  }

  const pickSpectrum = (event) => {
    const rect = spectrumCanvas.getBoundingClientRect();
    const s = Math.max(0, Math.min(1, (event.clientX - rect.left) / rect.width));
    const v = Math.max(0, Math.min(1, 1 - (event.clientY - rect.top) / rect.height));
    spectrumHsv = { ...spectrumHsv, s, v };
    setColorValue(hsvToHex(spectrumHsv.h, s, v), { hsv: spectrumHsv });
  };

  let spectrumDragging = false;
  spectrumCanvas.addEventListener("pointerdown", (event) => {
    spectrumDragging = true;
    spectrumCanvas.setPointerCapture(event.pointerId);
    pickSpectrum(event);
  });
  spectrumCanvas.addEventListener("pointermove", (event) => {
    if (spectrumDragging) pickSpectrum(event);
  });
  spectrumCanvas.addEventListener("pointerup", () => { spectrumDragging = false; });

  spectrumHueInput.addEventListener("input", () => {
    spectrumHsv = { ...spectrumHsv, h: Number(spectrumHueInput.value) };
    setColorValue(hsvToHex(spectrumHsv.h, spectrumHsv.s, spectrumHsv.v), { hsv: spectrumHsv });
  });

  popoverHexInput.addEventListener("change", () => {
    setColorValue(popoverHexInput.value);
  });

  colorTrigger.addEventListener("click", (event) => {
    event.stopPropagation();
    const open = colorPopover.hidden;
    colorPopover.hidden = !open;
    colorTrigger.setAttribute("aria-expanded", String(open));
    if (open) drawSpectrumCanvas();
  });

  document.addEventListener("click", (event) => {
    if (!colorPopover.hidden && !colorPopover.contains(event.target) && event.target !== colorTrigger) {
      colorPopover.hidden = true;
      colorTrigger.setAttribute("aria-expanded", "false");
    }
  });

  setColorValue(activeColor, { updateSelected: false });
}

function renderOverlay() {
  if (!imageSize.width || !imageSize.height) return;
  const ctx = overlayCanvas.getContext("2d");
  ctx.clearRect(0, 0, overlayCanvas.width, overlayCanvas.height);

  const sampled = annotations.some((item) => isRedaction(item) && item.redactStyle !== "blackout");
  tileLayer.style.visibility = sampled ? "hidden" : "";
  if (sampled) {
    if (!previewBase) {
      previewBase = new OffscreenCanvas(overlayCanvas.width, overlayCanvas.height);
      const base = previewBase.getContext("2d");
      const fill = resolveCanvasFill(canvasFillMode, canvasFillColor);
      if (!fill.transparent) {
        base.fillStyle = fill.fillStyle;
        base.fillRect(0, 0, previewBase.width, previewBase.height);
      }
      for (const { image, tile } of previewTiles) {
        if (!image.naturalWidth) continue;
        base.drawImage(image, tile.destXPx * overlayBackingScale, tile.destYPx * overlayBackingScale,
          tile.widthPx * overlayBackingScale, tile.heightPx * overlayBackingScale);
      }
    }
    ctx.drawImage(previewBase, 0, 0);
  }
  drawAnnotations(ctx, annotations, { scale: overlayBackingScale });

  ctx.save();
  ctx.scale(overlayBackingScale, overlayBackingScale);

  // Draw active or pending crop dim mask
  const cropRect = pendingCrop || activeCrop;
  if (cropRect) {
    ctx.save();
    ctx.fillStyle = "rgba(0, 0, 0, 0.55)";
    ctx.beginPath();
    ctx.rect(0, 0, imageSize.width, imageSize.height);
    ctx.rect(cropRect.x, cropRect.y, cropRect.width, cropRect.height);
    ctx.fill("evenodd");
    ctx.strokeStyle = "#0A84FF";
    ctx.lineWidth = 2 / zoom;
    ctx.setLineDash([6 / zoom, 4 / zoom]);
    ctx.strokeRect(cropRect.x, cropRect.y, cropRect.width, cropRect.height);
    ctx.setLineDash([]);
    ctx.restore();
  }

  // Draw Survey selection chrome for selected annotation
  const sel = selectedAnnotation();
  if (sel) {
    drawSurveySelection(ctx, sel, zoom);
  }
  ctx.restore();
}

function canvasPointFromEvent(event) {
  const rect = overlayCanvas.getBoundingClientRect();
  return {
    x: ((event.clientX - rect.left) / rect.width) * imageSize.width,
    y: ((event.clientY - rect.top) / rect.height) * imageSize.height
  };
}

function openInlineTextPrompt(item) {
  const b = getAnnotationBounds(item);
  inlineTextEditor.value = item.text || "Note";
  inlineTextEditor.style.left = `${Math.max(4, Math.min(imageSize.width - 140, b.x))}px`;
  inlineTextEditor.style.top = `${Math.max(4, Math.min(imageSize.height - 36, b.y))}px`;
  inlineTextEditor.hidden = false;
  inlineTextEditor.focus();
  inlineTextEditor.select();

  const finish = (save) => {
    inlineTextEditor.hidden = true;
    inlineTextEditor.onkeydown = null;
    inlineTextEditor.onblur = null;
    if (save) {
      const value = inlineTextEditor.value.trim() || "Note";
      item.text = value;
      item.width = Math.max(80, value.length * 13 + 24);
      commitHistory();
      renderOverlay();
    }
  };
  inlineTextEditor.onkeydown = (ev) => {
    if (ev.key === "Enter") { ev.preventDefault(); finish(true); }
    if (ev.key === "Escape") { ev.preventDefault(); finish(false); }
  };
  inlineTextEditor.onblur = () => finish(true);
}

overlayCanvas.addEventListener("pointerdown", (event) => {
  if (!imageSize.width || event.button !== 0) return;
  const pt = canvasPointFromEvent(event);
  overlayCanvas.setPointerCapture(event.pointerId);

  if (activeTool === "crop") {
    dragState = { kind: "crop", startX: pt.x, startY: pt.y };
    pendingCrop = { x: pt.x, y: pt.y, width: 1, height: 1 };
    renderOverlay();
    return;
  }

  if (activeTool === "select") {
    const sel = selectedAnnotation();
    if (sel) {
      const handle = hitTestSelectionHandle(sel, pt.x, pt.y, zoom);
      if (handle === "rotate") {
        const b = getAnnotationBounds(sel);
        dragState = { kind: "rotate", id: sel.id, cx: b.cx, cy: b.cy };
        return;
      }
      if (handle) {
        const b = getAnnotationBounds(sel);
        const grip = getSelectionHandles(sel, zoom)[handle];
        const point = rotatePoint(grip.x, grip.y, b.cx, b.cy, (sel.rotation || 0) * Math.PI / 180);
        dragState = {
          kind: "resize", id: sel.id, handle, original: { ...sel },
          offsetX: pt.x - point.x, offsetY: pt.y - point.y
        };
        return;
      }
    }
    const hit = [...annotations].reverse().find((item) => hitTestAnnotation(item, pt.x, pt.y, 10 / zoom));
    selectedId = hit ? hit.id : null;
    syncToolbarState();
    renderOverlay();
    if (hit) {
      dragState = { kind: "move", id: hit.id, lastX: pt.x, lastY: pt.y, moved: false };
    }
    return;
  }

  if (activeTool === "counter") {
    const item = {
      id: crypto.randomUUID(),
      type: "counter",
      x: pt.x,
      y: pt.y,
      size: 34,
      number: nextCounter++,
      color: activeColor,
      strokeWidth: activeStrokeWidth,
      rotation: 0
    };
    annotations.push(item);
    selectedId = item.id;
    commitHistory();
    renderOverlay();
    return;
  }

  if (activeTool === "text") {
    const item = {
      id: crypto.randomUUID(),
      type: "text",
      x: pt.x,
      y: pt.y,
      width: 110,
      height: 36,
      fontSize: 20,
      text: "Note",
      color: activeColor,
      strokeWidth: activeStrokeWidth,
      rotation: 0
    };
    annotations.push(item);
    selectedId = item.id;
    commitHistory();
    renderOverlay();
    openInlineTextPrompt(item);
    return;
  }

  const draft = activeTool === "line" || activeTool === "arrow"
    ? {
        id: crypto.randomUUID(),
        type: activeTool,
        x1: pt.x,
        y1: pt.y,
        x2: pt.x,
        y2: pt.y,
        color: activeColor,
        strokeWidth: activeStrokeWidth,
        rotation: 0
      }
    : {
        id: crypto.randomUUID(),
        type: activeTool,
        x: pt.x,
        y: pt.y,
        width: 1,
        height: 1,
        color: activeColor,
        strokeWidth: activeStrokeWidth,
        redactStyle: activeRedactStyle,
        rotation: 0
      };
  annotations.push(draft);
  selectedId = draft.id;
  dragState = { kind: "draw", id: draft.id, startX: pt.x, startY: pt.y };
  renderOverlay();
});

overlayCanvas.addEventListener("pointermove", (event) => {
  if (!dragState) return;
  const pt = canvasPointFromEvent(event);
  if (dragState.kind === "crop") {
    pendingCrop = clampCropRect(normalizeRect(dragState.startX, dragState.startY, pt.x, pt.y), imageSize.width, imageSize.height);
    renderOverlay();
    return;
  }
  const index = annotations.findIndex((item) => item.id === dragState.id);
  if (index === -1) return;
  const item = annotations[index];

  if (dragState.kind === "draw") {
    if (item.type === "line" || item.type === "arrow") {
      item.x2 = pt.x;
      item.y2 = pt.y;
    } else {
      const rect = normalizeRect(dragState.startX, dragState.startY, pt.x, pt.y);
      item.x = rect.x;
      item.y = rect.y;
      item.width = Math.max(4, rect.width);
      item.height = Math.max(4, rect.height);
    }
  } else if (dragState.kind === "move") {
    const dx = pt.x - dragState.lastX;
    const dy = pt.y - dragState.lastY;
    if (Math.abs(dx) > 0.5 || Math.abs(dy) > 0.5) dragState.moved = true;
    annotations[index] = moveAnnotation(item, dx, dy);
    dragState.lastX = pt.x;
    dragState.lastY = pt.y;
  } else if (dragState.kind === "resize") {
    annotations[index] = resizeAnnotation(dragState.original, dragState.handle, pt.x - dragState.offsetX, pt.y - dragState.offsetY);
  } else if (dragState.kind === "rotate") {
    const angle = (Math.atan2(pt.y - dragState.cy, pt.x - dragState.cx) * 180) / Math.PI + 90;
    item.rotation = normalizeDegrees(angle);
    rotateDegreesInput.value = String(item.rotation);
  }
  renderOverlay();
});

overlayCanvas.addEventListener("pointerup", () => {
  if (!dragState) return;
  const finished = dragState;
  dragState = null;

  if (finished.kind === "crop") {
    syncToolbarState();
    renderOverlay();
    return;
  }
  if (finished.kind === "draw") {
    const item = annotations.find((candidate) => candidate.id === finished.id);
    if (item) {
      const tooSmall = (item.type === "line" || item.type === "arrow")
        ? Math.hypot(item.x2 - item.x1, item.y2 - item.y1) < 6
        : item.width < 6 && item.height < 6;
      if (tooSmall) {
        annotations = annotations.filter((candidate) => candidate.id !== finished.id);
        selectedId = null;
      } else {
        commitHistory();
      }
    }
    syncToolbarState();
    renderOverlay();
    return;
  }
  if (finished.kind === "move" && !finished.moved) return;
  commitHistory();
  syncToolbarState();
  renderOverlay();
});

overlayCanvas.addEventListener("dblclick", (event) => {
  const pt = canvasPointFromEvent(event);
  const hit = [...annotations].reverse().find((item) => item.type === "text" && hitTestAnnotation(item, pt.x, pt.y, 10 / zoom));
  if (hit) {
    selectedId = hit.id;
    openInlineTextPrompt(hit);
  }
});

// Toolbar wiring
for (const btn of document.querySelectorAll("[data-tool]")) {
  btn.addEventListener("click", () => setActiveTool(btn.dataset.tool));
}

strokeWidthSelect.addEventListener("change", () => {
  activeStrokeWidth = Number(strokeWidthSelect.value) || 4;
  const sel = selectedAnnotation();
  if (sel) {
    sel.strokeWidth = activeStrokeWidth;
    commitHistory();
    renderOverlay();
  }
});

redactStyleSelect.addEventListener("change", () => {
  activeRedactStyle = redactStyleSelect.value;
  const sel = selectedAnnotation();
  if (sel && sel.type === "redact") {
    sel.redactStyle = activeRedactStyle;
    commitHistory();
    renderOverlay();
  }
});

rotateDegreesInput.addEventListener("input", () => {
  const sel = selectedAnnotation();
  if (!sel) return;
  sel.rotation = normalizeDegrees(rotateDegreesInput.value);
  renderOverlay();
});
rotateDegreesInput.addEventListener("change", () => {
  const sel = selectedAnnotation();
  if (!sel) return;
  sel.rotation = normalizeDegrees(rotateDegreesInput.value);
  rotateDegreesInput.value = String(sel.rotation);
  commitHistory();
  renderOverlay();
});

applyCropButton.addEventListener("click", () => {
  if (!pendingCrop) return;
  activeCrop = { ...pendingCrop };
  pendingCrop = null;
  commitHistory();
  updatePixelReadout();
  setActiveTool("select");
  showToast(`Crop applied (${activeCrop.width} × ${activeCrop.height} px).`);
});

clearCropButton.addEventListener("click", () => {
  activeCrop = null;
  pendingCrop = null;
  commitHistory();
  updatePixelReadout();
  renderOverlay();
  showToast("Crop cleared.");
});

undoButton.addEventListener("click", () => restoreSnapshot(history.undo()));
redoButton.addEventListener("click", () => restoreSnapshot(history.redo()));

deleteButton.addEventListener("click", () => {
  if (!selectedId) return;
  annotations = annotations.filter((item) => item.id !== selectedId);
  selectedId = null;
  commitHistory();
  renderOverlay();
});

clearButton.addEventListener("click", () => {
  annotations = [];
  selectedId = null;
  activeCrop = null;
  pendingCrop = null;
  nextCounter = 1;
  commitHistory();
  updatePixelReadout();
  renderOverlay();
});

// Canvas Fill controls
for (const chip of fillChips) {
  chip.addEventListener("click", async () => {
    canvasFillMode = chip.dataset.fill;
    applyCanvasFillPreview();
    settings = await updateSettings({ canvasFill: canvasFillMode });
  });
}

canvasFillColorInput.addEventListener("input", () => {
  canvasFillColor = normalizeHexColor(canvasFillColorInput.value, canvasFillColor);
  canvasFillHexInput.value = canvasFillColor;
  applyCanvasFillPreview();
});
canvasFillColorInput.addEventListener("change", async () => {
  settings = await updateSettings({ canvasFillColor });
});
canvasFillHexInput.addEventListener("change", async () => {
  canvasFillColor = normalizeHexColor(canvasFillHexInput.value, canvasFillColor);
  applyCanvasFillPreview();
  settings = await updateSettings({ canvasFillColor });
});

// Zoom rail controls
document.querySelector("#zoom-in").addEventListener("click", () => applyZoom(zoom * 1.25));
document.querySelector("#zoom-out").addEventListener("click", () => applyZoom(zoom / 1.25));
document.querySelector("#zoom-fit").addEventListener("click", fitZoom);
document.querySelector("#zoom-100").addEventListener("click", () => applyZoom(1));

// Export & Copy helpers
function download(blob, extension) {
  const url = URL.createObjectURL(blob);
  const anchor = document.createElement("a");
  anchor.href = url;
  anchor.download = `${record.fileName || "winshot-capture"}.${extension}`;
  anchor.click();
  setTimeout(() => URL.revokeObjectURL(url), 30_000);
}

async function runExport(button, label, extension, exporter) {
  headerButtons.forEach((item) => { item.disabled = true; });
  const original = button.textContent;
  try {
    button.textContent = `${label} 0%`;
    settings = await loadSettings();
    const blob = await exporter(
      record,
      tiles,
      (progress) => { button.textContent = `${label} ${Math.round(progress * 100)}%`; },
      currentExportOptions()
    );
    download(blob, extension);
    showToast(`${label} ready (${(blob.size / 1024 / 1024).toFixed(1)} MB).`);
  } catch (error) {
    showToast(error.message);
  } finally {
    button.textContent = original;
    headerButtons.forEach((item) => { item.disabled = false; });
  }
}

document.querySelector("#save-png").addEventListener("click", (event) => runExport(event.currentTarget, "PNG", "png", exportPng));
document.querySelector("#save-jpeg").addEventListener("click", (event) => runExport(event.currentTarget, "JPEG", "jpg", exportJpeg));
document.querySelector("#save-webp").addEventListener("click", (event) => runExport(event.currentTarget, "WebP", "webp", exportWebp));

async function copyCompositedPng() {
  const labelNode = copyButton.querySelector(".btn-label");
  const original = copyButton.dataset.origLabel || (labelNode ? labelNode.textContent : copyButton.textContent);
  copyButton.dataset.origLabel = original;
  try {
    setButtonLabel(copyButton, "Copying…");
    const item = new ClipboardItem({ "image/png": exportPng(record, tiles, () => {}, currentExportOptions()) });
    await navigator.clipboard.write([item]);
    flashButtonCheckmark(copyButton, copyMorphIcon, "copy", "Copied");
    showToast("Copied PNG to clipboard.");
  } catch (error) {
    setButtonLabel(copyButton, original);
    copyMorphIcon.setIcon("copy");
    showToast(`Copy failed: ${error.message}. Very large captures can exceed the clipboard limit — use Save PNG instead.`);
  }
}

copyButton.addEventListener("click", copyCompositedPng);

async function detectQrCodes(options) {
  let detector;
  try {
    if (typeof BarcodeDetector === "function") detector = new BarcodeDetector({ formats: ["qr_code"] });
  } catch {
    // The browser may expose BarcodeDetector without supporting QR.
  }
  const found = new Set();
  const add = (value, points, tile, bitmap) => {
    if (!value || !points?.length) return;
    const xs = points.map(({ x }) => tile.destXPx + x * tile.widthPx / bitmap.width);
    const ys = points.map(({ y }) => tile.destYPx + y * tile.heightPx / bitmap.height);
    const x = Math.min(...xs);
    const y = Math.min(...ys);
    if (isVisibleCaptureRect(record, { x, y, width: Math.max(...xs) - x, height: Math.max(...ys) - y }, options)) {
      found.add(value);
    }
  };
  for (const tile of tiles) {
    const bitmap = await createImageBitmap(tile.blob);
    try {
      let codes = [];
      try {
        if (detector) codes = await detector.detect(bitmap);
      } catch {
        // Try the bundled decoder on a failed native scan.
      }
      if (codes.length) {
        for (const code of codes) add(code.rawValue, code.cornerPoints, tile, bitmap);
        continue;
      }
      const { default: jsQR } = await import("./vendor/jsqr.js");
      const canvas = new OffscreenCanvas(bitmap.width, bitmap.height);
      const ctx = canvas.getContext("2d", { willReadFrequently: true });
      ctx.fillStyle = "#FFFFFF";
      ctx.fillRect(0, 0, bitmap.width, bitmap.height);
      ctx.drawImage(bitmap, 0, 0);
      const pixels = ctx.getImageData(0, 0, bitmap.width, bitmap.height);
      const code = jsQR(pixels.data, bitmap.width, bitmap.height);
      if (code) {
        const { topLeftCorner, topRightCorner, bottomRightCorner, bottomLeftCorner } = code.location;
        add(code.data, [topLeftCorner, topRightCorner, bottomRightCorner, bottomLeftCorner], tile, bitmap);
      }
    } finally {
      bitmap.close();
    }
  }
  return [...found];
}

copyTextButton.addEventListener("click", async () => {
  try {
    const options = currentExportOptions();
    const textEntries = visibleCaptureSemantics(record, options).text.map((entry) => entry.text).filter(Boolean);
    const qrValues = await detectQrCodes(options).catch(() => []);
    const parts = [];
    if (qrValues.length) parts.push(`QR: ${qrValues.join("\n")}`);
    if (textEntries.length) parts.push(textEntries.join("\n"));
    const combined = parts.join("\n\n").trim();
    if (!combined) {
      showToast("No readable text or QR codes in the visible capture. Try OCR or QR scanning in WinShot X.");
      return;
    }
    await navigator.clipboard.writeText(combined);
    flashButtonCheckmark(copyTextButton, copyTextMorphIcon, "text", "Copied");
    showToast(qrValues.length
      ? `Copied text and ${qrValues.length} QR value(s) to clipboard.`
      : `Copied ${textEntries.length} text snippet(s) to clipboard.`);
  } catch (error) {
    showToast(`Copy text failed: ${error.message}`);
  }
});

async function runDesktopHandoff(button, action) {
  const original = button.textContent;
  button.disabled = true;
  try {
    button.textContent = action === HANDOFF_ACTIONS.PIN ? "Pinning…" : "Opening…";
    const pngBlob = await exportPng(record, tiles, () => {}, currentExportOptions());
    const outcome = await handoffImageToDesktop({
      pngBlob,
      action,
      title: record.sourceTitle || "",
      sourceUrl: record.sourceUrl || "",
      fileName: record.fileName || "winshot-capture"
    });
    showToast(outcome.message);
  } catch (error) {
    showToast(`WinShot X handoff failed: ${error.message}`);
  } finally {
    button.textContent = original;
    button.disabled = false;
  }
}

openDesktopButton.addEventListener("click", () => runDesktopHandoff(openDesktopButton, HANDOFF_ACTIONS.EDIT));
pinDesktopButton.addEventListener("click", () => runDesktopHandoff(pinDesktopButton, HANDOFF_ACTIONS.PIN));
quickAccessButton.addEventListener("click", () => runDesktopHandoff(quickAccessButton, HANDOFF_ACTIONS.OVERLAY));

document.querySelector("#print-capture").addEventListener("click", async (event) => {
  const button = event.currentTarget;
  const original = button.textContent;
  try {
    button.textContent = "Preparing…";
    const blob = await exportPng(record, tiles, (progress) => { button.textContent = `Preparing ${Math.round(progress * 100)}%`; }, currentExportOptions());
    const url = URL.createObjectURL(blob);
    objectUrls.push(url);
    let image = document.querySelector("#print-image");
    if (!image) {
      image = document.createElement("img");
      image.id = "print-image";
      document.body.append(image);
    }
    image.src = url;
    await new Promise((resolve, reject) => { image.onload = resolve; image.onerror = () => reject(new Error("The print image failed to load.")); });
    window.print();
  } catch (error) {
    showToast(`Print failed: ${error.message}`);
  } finally {
    button.textContent = original;
  }
});

// Keyboard shortcuts for annotations and image clipboard.
document.addEventListener("keydown", (event) => {
  const tag = event.target?.tagName;
  if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") return;
  const mod = event.ctrlKey || event.metaKey;
  if (mod && event.key.toLowerCase() === "c" && !getSelection()?.toString()) {
    const selected = selectedAnnotation();
    if (selected) {
      event.preventDefault();
      copiedMark = structuredClone(selected);
      pasteCount = 0;
      showToast("Copied annotation.");
    } else if (!copyButton.disabled) {
      event.preventDefault();
      copyCompositedPng();
    }
    return;
  }
  if (mod && event.key.toLowerCase() === "v" && copiedMark && imageSize.width) {
    event.preventDefault();
    const offset = 16 * ++pasteCount;
    const item = { ...moveAnnotation(copiedMark, offset, offset), id: crypto.randomUUID() };
    annotations.push(item);
    selectedId = item.id;
    setActiveTool("select");
    commitHistory();
    renderOverlay();
    return;
  }
  if (mod && event.key.toLowerCase() === "z") {
    event.preventDefault();
    if (event.shiftKey) restoreSnapshot(history.redo());
    else restoreSnapshot(history.undo());
    return;
  }
  if (mod && event.key.toLowerCase() === "y") {
    event.preventDefault();
    restoreSnapshot(history.redo());
    return;
  }
  if ((event.key === "Delete" || event.key === "Backspace") && selectedId) {
    event.preventDefault();
    deleteButton.click();
  }
});

const pdfNodes = {
  layout: document.querySelector("#pdf-layout"),
  pageSize: document.querySelector("#pdf-page-size"),
  customWidthIn: document.querySelector("#pdf-width"),
  customHeightIn: document.querySelector("#pdf-height"),
  header: document.querySelector("#pdf-header"),
  footer: document.querySelector("#pdf-footer"),
  watermark: document.querySelector("#pdf-watermark")
};

function showPdfSettings() {
  for (const [key, node] of Object.entries(pdfNodes)) node.value = settings.pdf[key];
}

showPdfSettings();
let pendingPdfSettings = Promise.resolve();
for (const [key, node] of Object.entries(pdfNodes)) {
  node.addEventListener("change", () => {
    const value = node.type === "number" ? Number(node.value) : node.value;
    pendingPdfSettings = updateSettings({ pdf: { [key]: value } }).then((saved) => {
      settings = saved;
      if (node.value === String(value)) node.value = saved.pdf[key];
    }).catch((error) => showToast(error.message));
  });
}

document.querySelector("#save-pdf").addEventListener("click", async (event) => {
  const button = event.currentTarget;
  await pendingPdfSettings;
  await runExport(button, "PDF", "pdf", (capture, captureTiles, onProgress, exportOpts) =>
    exportPdf(capture, captureTiles, onProgress, settings.pdf, exportOpts));
});

function renderRecord() {
  title.textContent = record.sourceTitle || "WinShot X capture";
  stateNode.textContent = record.state;
  stateNode.className = `pill ${record.state}`;
  const css = record.report.dimensionsCss;
  const px = record.report.dimensionsPx;
  addReport("Mode", record.report.mode);
  addReport("Target", record.report.target);
  if (css) addReport("CSS size", `${Math.round(css.width)} × ${Math.round(css.height)}`);
  if (px) addReport("Pixel size", `${px.width} × ${px.height}`);
  addReport("Tiles", String(record.report.tileCount));
  if (record.report.seamConfidence) {
    addReport("Seam confidence", `${Math.round(record.report.seamConfidence.minimum * 100)}% minimum`);
  }
  if (record.report.coverage) addReport("Coverage", `${(record.report.coverage.ratio * 100).toFixed(2)}%`);
  addReport("Page restored", record.report.restoration);
  if (record.report.fallbackUsed) addReport("Fallback", record.report.fallbackUsed);

  const items = [...(record.report.warnings || [])];
  if (record.error && !items.includes(record.error)) items.push(record.error);
  if (items.length) {
    warningsNode.hidden = false;
    const list = warningsNode.querySelector("ul");
    for (const item of [...new Set(items)]) {
      const li = document.createElement("li");
      li.textContent = item;
      list.append(li);
    }
  }

  if (!px || !tiles.length) {
    headerButtons.forEach((button) => { button.disabled = true; });
    toolbarButtons.forEach((button) => { button.disabled = true; });
    preview.textContent = "No verified pixels are available for export.";
    preview.style.padding = "30px";
    updatePixelReadout();
    return;
  }

  imageSize = { width: px.width, height: px.height };
  preview.style.width = `${px.width}px`;
  preview.style.height = `${px.height}px`;
  overlayBackingScale = Math.min(1, 8192 / Math.max(px.width, px.height));
  overlayCanvas.width = Math.max(1, Math.round(px.width * overlayBackingScale));
  overlayCanvas.height = Math.max(1, Math.round(px.height * overlayBackingScale));

  for (const tile of [...tiles].sort((a, b) => a.index - b.index)) {
    const image = document.createElement("img");
    const url = URL.createObjectURL(tile.blob);
    objectUrls.push(url);
    previewTiles.push({ image, tile });
    image.addEventListener("load", () => {
      previewBase = null;
      if (annotations.some(isRedaction)) renderOverlay();
    });
    image.src = url;
    image.alt = "";
    image.style.left = `${tile.destXPx}px`;
    image.style.top = `${tile.destYPx}px`;
    image.style.width = `${tile.widthPx}px`;
    image.style.height = `${tile.heightPx}px`;
    tileLayer.append(image);
  }

  applyCanvasFillPreview();
  updatePixelReadout();
  fitZoom();
  syncToolbarState();
  renderOverlay();

  if (autoDesktop && record.state === "complete") {
    runDesktopHandoff(openDesktopButton, HANDOFF_ACTIONS.EDIT).catch(() => {});
  }
}

initColorPopover();
applyCanvasFillPreview();

// Expose clean editor state hook for automated E2E verification.
globalThis.__winshotEditorTest = Object.freeze({
  getAnnotations: () => annotations,
  getSelectedId: () => selectedId,
  getCanvasFill: () => ({ mode: canvasFillMode, color: canvasFillColor }),
  getZoom: () => zoom,
  getExportOptions: () => currentExportOptions(),
  setCrop: (rect) => {
    activeCrop = clampCropRect(rect, imageSize.width, imageSize.height);
    commitHistory();
    updatePixelReadout();
    renderOverlay();
  }
});

addEventListener("unload", () => {
  for (const controller of morphControllers) controller.destroy();
  objectUrls.forEach((url) => URL.revokeObjectURL(url));
});

try {
  if (!id) throw new Error("Missing capture ID.");
  record = await getRecord(id);
  if (!record) throw new Error("Capture not found. It may have been removed from browser storage.");
  tiles = await getTiles(id);
  renderRecord();
} catch (error) {
  title.textContent = "Could not load capture";
  stateNode.textContent = "failed";
  stateNode.className = "pill failed";
  addReport("Error", error.message);
  headerButtons.forEach((button) => { button.disabled = true; });
  toolbarButtons.forEach((button) => { button.disabled = true; });
}
