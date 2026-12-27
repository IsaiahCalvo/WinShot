import { loadSettings, normalizeSettings, saveSettings } from "./settings.js";
import { captureBrowserWindow, desktopWindowHotkeyLabel, getCommandShortcuts, modifierHintLabels } from "./desktopBridge.js";

const status = document.querySelector("#status");
let settings = await loadSettings().catch(() => {
  status.className = "error";
  status.textContent = "Could not read capture settings.";
  return normalizeSettings();
});

const delayNode = document.querySelector("#capture-delay");
const infiniteNode = document.querySelector("#capture-infinite");
const autoDesktopNode = document.querySelector("#auto-open-desktop");
const timeoutNode = document.querySelector("#capture-timeout");
const heightNode = document.querySelector("#capture-height");
const tilesNode = document.querySelector("#capture-tiles");
const templateNode = document.querySelector("#filename-template");
const batchModeNode = document.querySelector("#batch-mode");
const retentionNode = document.querySelector("#history-retention");
const contextMenuNode = document.querySelector("#context-menu");

function showSettings() {
  delayNode.value = String(settings.delayMs);
  infiniteNode.checked = settings.captureInfiniteGrowth;
  if (autoDesktopNode) autoDesktopNode.checked = settings.autoOpenDesktop;
  timeoutNode.value = String(settings.maxDurationMs / 60_000);
  heightNode.value = String(settings.maxHeightCss);
  tilesNode.value = String(settings.maxTiles);
  templateNode.value = settings.fileNameTemplate;
  batchModeNode.value = settings.batchMode;
  retentionNode.value = String(settings.historyRetentionDays);
  contextMenuNode.checked = settings.contextMenu;
}

async function persistSettings() {
  const saved = await saveSettings(normalizeSettings({
    ...settings,
    delayMs: Number(delayNode.value),
    captureInfiniteGrowth: infiniteNode.checked,
    autoOpenDesktop: autoDesktopNode ? autoDesktopNode.checked : settings.autoOpenDesktop,
    maxDurationMs: Number(timeoutNode.value) * 60_000,
    maxHeightCss: Number(heightNode.value),
    maxTiles: Number(tilesNode.value),
    fileNameTemplate: templateNode.value,
    batchMode: batchModeNode.value,
    historyRetentionDays: Number(retentionNode.value),
    contextMenu: contextMenuNode.checked
  }));
  settings = saved;
  return saved;
}

async function populatePlatformShortcuts() {
  const { os, shortcuts } = await getCommandShortcuts();
  const hints = modifierHintLabels(os);
  for (const node of document.querySelectorAll("kbd[data-command]")) {
    const label = shortcuts[node.dataset.command] || "";
    node.textContent = label;
    node.hidden = !label;
  }
  const windowKbd = document.querySelector("kbd[data-desktop-hotkey='window']");
  if (windowKbd) windowKbd.textContent = desktopWindowHotkeyLabel(os);
  const elementHint = document.querySelector("#element-hint");
  if (elementHint) elementHint.textContent = `${hints.primary}-hover for exact DOM node`;
  const delayHint = document.querySelector("#delay-modifier-hint");
  if (delayHint) delayHint.textContent = `Hold ${hints.secondary} while starting any capture for a one-off delayed capture.`;
}

showSettings();
populatePlatformShortcuts().catch(() => {});

for (const node of [delayNode, infiniteNode, autoDesktopNode, timeoutNode, heightNode, tilesNode, templateNode, batchModeNode, retentionNode, contextMenuNode].filter(Boolean)) {
  node.addEventListener("change", () => persistSettings().catch((error) => {
    status.className = "error";
    status.textContent = error.message;
  }));
}

// Callers set their own status text BEFORE calling (a delayed capture shows its
// countdown) — request must not stomp it with a generic message.
async function request(message) {
  status.className = "";
  const response = await chrome.runtime.sendMessage(message);
  if (response?.error) throw new Error(response.error);
  return response;
}

// Hold Alt/Option while clicking any capture button for a one-off delayed capture.
function launchSettings(saved, event) {
  const delayMs = event?.altKey ? Math.max(saved.delayMs, 5000) : saved.delayMs;
  return { ...saved, delayMs };
}

async function startMode(mode, event) {
  try {
    const launch = launchSettings(await persistSettings(), event);
    status.textContent = launch.delayMs ? `Capture starts in ${launch.delayMs / 1000} seconds...` : "Capture running. Keep this tab active...";
    const result = await request({ type: "WINSHOT_START_CAPTURE", mode, settings: launch, devicePixelRatio: window.devicePixelRatio });
    if (result?.error) throw new Error(result.error);
    status.textContent = result?.state === "complete" ? "Capture complete." : `Capture ${result?.state || "finished"}.`;
  } catch (error) {
    status.className = "error";
    status.textContent = error.message;
  }
}

async function startPicker(mode, event) {
  try {
    const launch = launchSettings(await persistSettings(), event);
    status.textContent = launch.delayMs ? `Capture starts in ${launch.delayMs / 1000} seconds...` : "Starting...";
    await request({ type: "WINSHOT_START_PICKER", mode, settings: launch });
    window.close();
  } catch (error) {
    status.className = "error";
    status.textContent = error.message;
  }
}

for (const button of document.querySelectorAll("[data-mode]")) {
  button.addEventListener("click", (event) => startMode(button.dataset.mode, event));
}

for (const button of document.querySelectorAll("[data-picker]")) {
  button.addEventListener("click", (event) => startPicker(button.dataset.picker, event));
}

const MODE_LABELS = {
  "visible": "Visible viewport",
  "full-page": "Entire page",
  "region": "Drag a selection",
  "element": "Select an element"
};
const repeatLabel = document.querySelector("#repeat-label");
repeatLabel.textContent = MODE_LABELS[settings.lastMode] || MODE_LABELS["full-page"];
document.querySelector("#repeat-last").addEventListener("click", (event) => {
  const mode = MODE_LABELS[settings.lastMode] ? settings.lastMode : "full-page";
  if (mode === "region" || mode === "element") return startPicker(mode, event);
  return startMode(mode, event);
});

document.querySelector("#browser-window").addEventListener("click", async () => {
  try {
    status.className = "";
    status.textContent = "Contacting WinShot X desktop…";
    const [tab] = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
    if (!tab?.id) throw new Error("No active browser tab was found.");
    const response = await captureBrowserWindow({ tabId: tab.id });
    if (!response?.ok) {
      status.className = "error";
      status.textContent = response?.message || response?.error || "WinShot X desktop could not capture this window.";
      return;
    }
    status.textContent = response.message;
  } catch (error) {
    status.className = "error";
    status.textContent = error?.message || "WinShot X desktop is required for browser-window capture.";
  }
});

document.querySelector("#pick-color").addEventListener("click", async () => {
  try {
    await chrome.windows.create({
      url: chrome.runtime.getURL("src/color.html"), type: "popup", width: 400, height: 560
    });
    window.close();
  } catch (error) {
    status.className = "error";
    status.textContent = error.message;
  }
});

async function launchBatch(kind, urls = [], combinePdf = false) {
  const saved = await persistSettings();
  return await request({ type: "WINSHOT_START_BATCH", kind, urls, combinePdf, settings: saved });
}

document.querySelector("#all-tabs").addEventListener("click", async () => {
  try {
    status.textContent = "Preparing batch capture...";
    await launchBatch("all-tabs");
    window.close();
  } catch (error) {
    status.className = "error";
    status.textContent = error.message;
  }
});

document.querySelector("#all-tabs-pdf").addEventListener("click", async () => {
  try {
    status.textContent = "Capturing tabs for one PDF...";
    await launchBatch("all-tabs", [], true);
    window.close();
  } catch (error) {
    status.className = "error";
    status.textContent = error.message;
  }
});

document.querySelector("#url-batch").addEventListener("click", async () => {
  try {
    const urls = document.querySelector("#batch-urls").value.split(/\r?\n/).map((value) => value.trim()).filter(Boolean);
    if (!urls.length) throw new Error("Enter at least one website URL.");
    status.textContent = "Preparing URL batch...";
    await launchBatch("urls", urls);
    window.close();
  } catch (error) {
    status.className = "error";
    status.textContent = error.message;
  }
});

document.querySelector("#cancel").addEventListener("click", async () => {
  try {
    const result = await request({ type: "WINSHOT_CANCEL_CAPTURE" });
    status.textContent = result.cancelled ? "Cancelling and restoring the page..." : "No active capture in this tab.";
  } catch (error) {
    status.className = "error";
    status.textContent = error.message;
  }
});

document.querySelector("#open-history").addEventListener("click", async (event) => {
  event.preventDefault();
  await chrome.tabs.create({ url: chrome.runtime.getURL("src/history.html") });
  window.close();
});

async function openOptionsPage(event) {
  event.preventDefault();
  if (typeof chrome.runtime.openOptionsPage === "function") {
    await chrome.runtime.openOptionsPage();
  } else {
    await chrome.tabs.create({ url: chrome.runtime.getURL("src/options.html") });
  }
  window.close();
}

document.querySelector("#open-options")?.addEventListener("click", openOptionsPage);
document.querySelector("#open-options-link")?.addEventListener("click", openOptionsPage);

chrome.runtime.onMessage.addListener((message) => {
  if (message.type !== "WINSHOT_PROGRESS") return;
  status.textContent = message.message;
});

document.querySelector("main").inert = false;
