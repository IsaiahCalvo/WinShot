import { deleteCapture, getTiles, listRecords } from "./store.js";
import { exportPng } from "./exporters.js";
import { HANDOFF_ACTIONS, handoffImageToDesktop } from "./desktopBridge.js";
import { SETTINGS_KEY, loadSettings, normalizeSettings } from "./settings.js";
import { createMorphIcon } from "./morphIcon.js";

const PAGE_SIZE = 50;
const list = document.querySelector("#list");
const filterInput = document.querySelector("#filter");
const selectAll = document.querySelector("#select-all");
const deleteButton = document.querySelector("#delete-selected");
const loadMore = document.querySelector("#load-more");
const empty = document.querySelector("#empty");
const toast = document.querySelector("#toast");

let records = [];
let shown = 0;
let objectUrls = [];
let morphIconsEnabled = true;
const rowMorphIcons = new Set();
const rows = new Map(); // id -> { row, checkbox }
const selected = new Set(); // record ids — spans records that are not rendered yet

function syncMorphIconsSetting(enabled) {
  morphIconsEnabled = enabled !== false;
  for (const controller of rowMorphIcons) controller.setEnabled(morphIconsEnabled);
}

chrome.storage?.onChanged?.addListener((changes, areaName) => {
  if (areaName !== "local" || !changes[SETTINGS_KEY]) return;
  syncMorphIconsSetting(normalizeSettings(changes[SETTINGS_KEY].newValue).morphIcons);
});

loadSettings().then((settings) => syncMorphIconsSetting(settings.morphIcons)).catch(() => {});

function showToast(message) {
  if (!toast) return;
  toast.textContent = message;
  toast.classList.add("show");
  clearTimeout(showToast.timer);
  showToast.timer = setTimeout(() => toast.classList.remove("show"), 3000);
}

function flashButtonCheck(button, morphIcon, text = "Copied") {
  clearTimeout(button._checkTimer);
  const labelNode = button.querySelector(".btn-label");
  const original = button.dataset.label || (labelNode ? labelNode.textContent : button.textContent);
  button.dataset.label = original;
  button.classList.add("copied");
  if (labelNode) labelNode.textContent = text;
  else button.textContent = text;
  morphIcon?.setIcon("check");
  button._checkTimer = setTimeout(() => {
    button.classList.remove("copied");
    if (labelNode) labelNode.textContent = original;
    else button.textContent = original;
    morphIcon?.setIcon("copy");
  }, 1200);
}

function releaseObjectUrls() {
  for (const url of objectUrls) URL.revokeObjectURL(url);
  objectUrls = [];
  for (const controller of rowMorphIcons) controller.destroy();
  rowMorphIcons.clear();
}

function matches(record, query) {
  if (!query) return true;
  return `${record.sourceTitle || ""} ${record.sourceUrl || ""}`.toLowerCase().includes(query);
}

function filtered() {
  const query = filterInput.value.trim().toLowerCase();
  return records.filter((record) => matches(record, query));
}

function updateDeleteButton() {
  selectAll.checked = rows.size > 0 && selected.size === rows.size;
  selectAll.indeterminate = selected.size > 0 && selected.size < rows.size;
  selectAll.disabled = rows.size === 0;
  deleteButton.textContent = `Delete selected [${selected.size}]`;
  deleteButton.disabled = selected.size === 0;
}

async function exportRecordPng(record) {
  const tiles = await getTiles(record.id);
  if (!tiles.length || !record.report?.dimensionsPx) {
    throw new Error("No verified pixels are stored for this capture.");
  }
  return await exportPng(record, tiles);
}

function makeInlineButton(label, className, disabled, onClick) {
  const button = document.createElement("button");
  button.type = "button";
  button.className = `row-btn ${className || ""}`.trim();
  button.textContent = label;
  button.disabled = Boolean(disabled);
  button.addEventListener("click", (event) => {
    event.stopPropagation();
    onClick(button);
  });
  return button;
}

function renderRow(record) {
  const row = document.createElement("div");
  row.className = "row";
  row.dataset.captureId = record.id;

  const checkbox = document.createElement("input");
  checkbox.type = "checkbox";
  checkbox.checked = selected.has(record.id);
  checkbox.addEventListener("click", (event) => {
    event.stopPropagation();
    if (checkbox.checked) selected.add(record.id); else selected.delete(record.id);
    updateDeleteButton();
  });

  let visual;
  if (record.thumbnail instanceof Blob) {
    visual = document.createElement("img");
    const url = URL.createObjectURL(record.thumbnail);
    objectUrls.push(url);
    visual.src = url;
    visual.loading = "lazy";
    visual.alt = "";
  } else {
    visual = document.createElement("div");
    visual.className = "no-thumb";
    visual.textContent = record.state;
  }

  const info = document.createElement("div");
  info.className = "info";
  const title = document.createElement("div");
  title.className = "title";
  title.textContent = record.sourceTitle || "(untitled)";
  const url = document.createElement("div");
  url.className = "url";
  url.textContent = record.sourceUrl || "";

  const meta = document.createElement("div");
  meta.className = "meta";
  const pill = document.createElement("span");
  pill.className = `pill ${record.state}`;
  pill.textContent = record.state;
  const px = record.report?.dimensionsPx;
  const sizeText = document.createElement("span");
  sizeText.textContent = px ? `${px.width}×${px.height}px · ${record.report.tileCount} tile(s)` : record.mode;
  const when = document.createElement("span");
  when.textContent = new Date(record.finishedAt || record.startedAt).toLocaleString();
  meta.append(pill, sizeText, when);

  info.append(title, url, meta);

  const hasPixels = Boolean(px && (record.report?.tileCount || 0) > 0);
  const actions = document.createElement("div");
  actions.className = "row-actions";

  let copyIcon;
  const copyBtn = makeInlineButton("", "action-copy icon-btn", !hasPixels, async (btn) => {
    btn.disabled = true;
    try {
      const item = new ClipboardItem({ "image/png": exportRecordPng(record) });
      await navigator.clipboard.write([item]);
      flashButtonCheck(btn, copyIcon, "Copied");
      showToast("Copied PNG to clipboard.");
    } catch (error) {
      showToast(`Copy failed: ${error.message}`);
    } finally {
      btn.disabled = !hasPixels;
    }
  });
  const copyLabel = document.createElement("span");
  copyLabel.className = "btn-label";
  copyLabel.textContent = "Copy";
  copyBtn.append(copyLabel);
  copyIcon = createMorphIcon(copyBtn, "copy", { getEnabled: () => morphIconsEnabled });
  rowMorphIcons.add(copyIcon);

  const desktopBtn = makeInlineButton("Open in WinShot X", "action-desktop", !hasPixels, async (btn) => {
    btn.disabled = true;
    try {
      const pngBlob = await exportRecordPng(record);
      const outcome = await handoffImageToDesktop({
        pngBlob,
        action: HANDOFF_ACTIONS.EDIT,
        title: record.sourceTitle || "",
        sourceUrl: record.sourceUrl || "",
        fileName: record.fileName || "winshot-capture"
      });
      showToast(outcome.message);
    } catch (error) {
      showToast(`Desktop handoff failed: ${error.message}`);
    } finally {
      btn.disabled = !hasPixels;
    }
  });

  const saveBtn = makeInlineButton("Save PNG", "action-save", !hasPixels, async (btn) => {
    btn.disabled = true;
    try {
      const pngBlob = await exportRecordPng(record);
      const blobUrl = URL.createObjectURL(pngBlob);
      const anchor = document.createElement("a");
      anchor.href = blobUrl;
      anchor.download = `${record.fileName || "winshot-capture"}.png`;
      anchor.click();
      setTimeout(() => URL.revokeObjectURL(blobUrl), 30_000);
      showToast("PNG download started.");
    } catch (error) {
      showToast(`Save failed: ${error.message}`);
    } finally {
      btn.disabled = !hasPixels;
    }
  });

  const deleteBtn = makeInlineButton("Delete", "action-delete", false, async (btn) => {
    btn.disabled = true;
    await deleteCapture(record.id);
    selected.delete(record.id);
    await reload();
    showToast("Capture deleted.");
  });

  actions.append(copyBtn, desktopBtn, saveBtn, deleteBtn);

  row.append(checkbox, visual, info, actions);
  row.addEventListener("click", () => { location.href = `editor.html?id=${encodeURIComponent(record.id)}`; });
  rows.set(record.id, { row, checkbox });
  return row;
}

function render(reset = false) {
  if (reset) {
    releaseObjectUrls();
    list.textContent = "";
    rows.clear();
    selected.clear();
    shown = 0;
    selectAll.checked = false;
  }
  const visible = filtered();
  const next = visible.slice(shown, shown + PAGE_SIZE);
  for (const record of next) list.append(renderRow(record));
  shown += next.length;
  loadMore.hidden = shown >= visible.length;
  empty.hidden = visible.length > 0;
  updateDeleteButton();
}

async function reload() {
  records = (await listRecords()).sort((a, b) => (b.startedAt || "").localeCompare(a.startedAt || ""));
  render(true);
}

selectAll.addEventListener("change", () => {
  selected.clear();
  if (selectAll.checked) for (const id of rows.keys()) selected.add(id);
  for (const [id, entry] of rows) entry.checkbox.checked = selected.has(id);
  updateDeleteButton();
});

deleteButton.addEventListener("click", async () => {
  deleteButton.disabled = true;
  for (const id of [...selected]) await deleteCapture(id);
  await reload();
});

filterInput.addEventListener("input", () => render(true));
loadMore.addEventListener("click", () => render(false));
addEventListener("pagehide", releaseObjectUrls);

reload();
