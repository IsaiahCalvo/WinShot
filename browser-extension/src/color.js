import { apcaContrast, formatColorValues, wcagContrast } from "./colorMath.js";
import { SETTINGS_KEY, loadSettings, normalizeHexColor, normalizeSettings, saveSettings } from "./settings.js";
import { createMorphIcon } from "./morphIcon.js";

const openPicker = document.querySelector("#eyedropper");
const result = document.querySelector("#color-result");
const hexInput = document.querySelector("#hex");
const rgbInput = document.querySelector("#rgb");
const hslInput = document.querySelector("#hsl");
const cmykInput = document.querySelector("#cmyk");
const swatch = document.querySelector("#swatch");
const copyHexButton = document.querySelector("#copy-hex");
const copyRgbButton = document.querySelector("#copy-rgb");
const copyHslButton = document.querySelector("#copy-hsl");
const copyCmykButton = document.querySelector("#copy-cmyk");
const setBgButton = document.querySelector("#set-bg");
const swapButton = document.querySelector("#swap-fg-bg");
const recentSwatchesNode = document.querySelector("#recent-swatches");
const recentCountNode = document.querySelector("#recent-count");
const status = document.querySelector("#status");

let currentHex = "";
let backgroundHex = "#1C1C1E";
let recentColors = [];
let morphIconsEnabled = true;

const copyIcons = new Map();
for (const btn of [copyHexButton, copyRgbButton, copyHslButton, copyCmykButton]) {
  const svg = btn?.querySelector("svg.morph-icon");
  if (svg) {
    copyIcons.set(btn, createMorphIcon(svg, "copy", { getEnabled: () => morphIconsEnabled }));
  }
}

function syncMorphIconsSetting(enabled) {
  morphIconsEnabled = enabled !== false;
  for (const controller of copyIcons.values()) controller.setEnabled(morphIconsEnabled);
}

chrome.storage?.onChanged?.addListener((changes, areaName) => {
  if (areaName !== "local" || !changes[SETTINGS_KEY]) return;
  syncMorphIconsSetting(normalizeSettings(changes[SETTINGS_KEY].newValue).morphIcons);
});

function flashCheckmark(button, label = "Copied") {
  clearTimeout(button._checkTimer);
  const labelNode = button.querySelector(".btn-label");
  const original = button.dataset.label || (labelNode ? labelNode.textContent : button.textContent);
  button.dataset.label = original;
  button.classList.add("copied");
  if (labelNode) labelNode.textContent = label;
  else button.textContent = label;
  copyIcons.get(button)?.setIcon("check");
  button._checkTimer = setTimeout(() => {
    button.classList.remove("copied");
    if (labelNode) labelNode.textContent = original;
    else button.textContent = original;
    copyIcons.get(button)?.setIcon("copy");
  }, 1200);
}

async function copyField(input, button, fallbackHint) {
  try {
    await navigator.clipboard.writeText(input.value);
    flashCheckmark(button, "Copied");
    status.textContent = `Copied ${input.value}`;
  } catch {
    input.select();
    status.textContent = fallbackHint || "Use your keyboard shortcut to copy the selected value.";
  }
}

function updateContrastRow(rowSelector, fgHex, bgHex) {
  const row = document.querySelector(rowSelector);
  if (!row) return;
  const chip = row.querySelector(".preview-chip");
  const metrics = row.querySelector(".contrast-metrics");
  chip.style.color = fgHex;
  chip.style.backgroundColor = bgHex;
  const wcag = wcagContrast(fgHex, bgHex);
  const apca = apcaContrast(fgHex, bgHex);
  if (!wcag || !apca) {
    metrics.textContent = "—";
    return;
  }
  const badgeClass = wcag.aaNormal ? "pass" : wcag.aaLarge ? "warn" : "fail";
  metrics.innerHTML = "";
  const ratioSpan = document.createElement("span");
  ratioSpan.className = "metric-val";
  ratioSpan.textContent = wcag.formatted;
  const gradeSpan = document.createElement("span");
  gradeSpan.className = `badge ${badgeClass}`;
  gradeSpan.textContent = wcag.grade;
  const apcaSpan = document.createElement("span");
  apcaSpan.className = "metric-apca";
  apcaSpan.textContent = apca.formatted;
  metrics.append(ratioSpan, gradeSpan, apcaSpan);
}

function renderContrast() {
  if (!currentHex) return;
  updateContrastRow("#contrast-white", currentHex, "#FFFFFF");
  updateContrastRow("#contrast-black", currentHex, "#000000");
  const customLabel = document.querySelector("#custom-bg-label");
  if (customLabel) customLabel.textContent = `vs ${backgroundHex}`;
  updateContrastRow("#contrast-custom", currentHex, backgroundHex);
}

function renderRecentSwatches() {
  recentSwatchesNode.innerHTML = "";
  recentCountNode.textContent = `${recentColors.length} saved`;
  if (!recentColors.length) {
    const empty = document.createElement("span");
    empty.className = "recent-empty";
    empty.textContent = "Picked colors appear here.";
    recentSwatchesNode.append(empty);
    return;
  }
  for (const hex of recentColors) {
    const chip = document.createElement("button");
    chip.type = "button";
    chip.className = "recent-swatch";
    if (hex === currentHex) chip.classList.add("active");
    chip.style.backgroundColor = hex;
    chip.title = hex;
    chip.setAttribute("aria-label", `Select ${hex}`);
    chip.dataset.color = hex;
    chip.addEventListener("click", () => {
      applyColor(hex, { persist: false });
      status.textContent = `Selected ${hex}`;
    });
    recentSwatchesNode.append(chip);
  }
}

async function persistRecent(hex) {
  const clean = normalizeHexColor(hex, "");
  if (!clean) return;
  recentColors = [clean, ...recentColors.filter((item) => item !== clean)].slice(0, 12);
  renderRecentSwatches();
  try {
    const settings = await loadSettings();
    await saveSettings({ ...settings, recentColors });
  } catch {
    // Storage may be unavailable in isolated test contexts.
  }
}

function applyColor(hex, { persist = true } = {}) {
  const formatted = formatColorValues(hex);
  if (!formatted) return false;
  currentHex = formatted.hex;
  hexInput.value = formatted.hex;
  rgbInput.value = formatted.rgb;
  hslInput.value = formatted.hsl;
  cmykInput.value = formatted.cmyk;
  swatch.style.backgroundColor = formatted.hex;
  result.hidden = false;
  renderContrast();
  if (persist) persistRecent(formatted.hex);
  else renderRecentSwatches();
  return true;
}

if (typeof EyeDropper !== "function") {
  openPicker.disabled = true;
  status.textContent = "This browser does not support a screen eyedropper.";
}

openPicker.addEventListener("click", async () => {
  openPicker.disabled = true;
  try {
    const selection = await new EyeDropper().open();
    applyColor(selection.sRGBHex, { persist: true });
    await copyField(hexInput, copyHexButton, "Use your keyboard shortcut to copy the selected hex value.");
  } catch (error) {
    status.textContent = error.name === "AbortError" ? "Color pick cancelled." : "Could not open the eyedropper.";
  } finally {
    openPicker.disabled = false;
  }
});

copyHexButton.addEventListener("click", () =>
  copyField(hexInput, copyHexButton, "Use your keyboard shortcut to copy the selected hex value."));
copyRgbButton.addEventListener("click", () => copyField(rgbInput, copyRgbButton));
copyHslButton.addEventListener("click", () => copyField(hslInput, copyHslButton));
copyCmykButton.addEventListener("click", () => copyField(cmykInput, copyCmykButton));

setBgButton.addEventListener("click", () => {
  if (!currentHex) return;
  backgroundHex = currentHex;
  renderContrast();
  status.textContent = `Comparison background set to ${backgroundHex}`;
});

swapButton.addEventListener("click", () => {
  if (!currentHex) return;
  const previousBg = backgroundHex;
  backgroundHex = currentHex;
  applyColor(previousBg, { persist: false });
  status.textContent = `Swapped foreground (${currentHex}) and background (${backgroundHex})`;
});

// Load persisted recent colors and morph icon preference without auto-opening #color-result before the user picks.
loadSettings().then((settings) => {
  recentColors = settings.recentColors || [];
  syncMorphIconsSetting(settings.morphIcons);
  renderRecentSwatches();
}).catch(() => renderRecentSwatches());

addEventListener("pagehide", () => {
  for (const controller of copyIcons.values()) controller.destroy();
});
