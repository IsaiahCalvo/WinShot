import { DEFAULT_SETTINGS, loadSettings, normalizeHexColor, normalizeSettings, renderFileName, saveSettings } from "./settings.js";
import { checkDesktopBridge } from "./desktopBridge.js";

const statusNode = document.querySelector("#status");
const bridgeTitle = document.querySelector("#bridge-title");
const bridgeDetail = document.querySelector("#bridge-detail");
const checkBridgeButton = document.querySelector("#check-bridge");
const grantNativeButton = document.querySelector("#grant-native");
const previewNode = document.querySelector("#filename-preview");
const qualityValueNode = document.querySelector("#quality-value");

const nodes = {
  autoOpenDesktop: document.querySelector("#opt-auto-desktop"),
  delayMs: document.querySelector("#opt-delay"),
  settleTimeoutMs: document.querySelector("#opt-settle"),
  maxDurationMin: document.querySelector("#opt-timeout"),
  maxTiles: document.querySelector("#opt-tiles"),
  maxHeightCss: document.querySelector("#opt-height"),
  batchMode: document.querySelector("#opt-batch-mode"),
  historyRetentionDays: document.querySelector("#opt-retention"),
  captureInfiniteGrowth: document.querySelector("#opt-infinite"),
  contextMenu: document.querySelector("#opt-context-menu"),
  morphIcons: document.querySelector("#opt-morph-icons"),
  fileNameTemplate: document.querySelector("#opt-filename"),
  fileNameCounter: document.querySelector("#opt-counter"),
  fileNameCounterPad: document.querySelector("#opt-counter-pad"),
  imageQuality: document.querySelector("#opt-quality"),
  canvasFill: document.querySelector("#opt-canvas-fill"),
  canvasFillColor: document.querySelector("#opt-canvas-color"),
  canvasFillHex: document.querySelector("#opt-canvas-hex"),
  pdfLayout: document.querySelector("#opt-pdf-layout"),
  pdfPageSize: document.querySelector("#opt-pdf-size"),
  pdfWidth: document.querySelector("#opt-pdf-width"),
  pdfHeight: document.querySelector("#opt-pdf-height"),
  pdfHeader: document.querySelector("#opt-pdf-header"),
  pdfFooter: document.querySelector("#opt-pdf-footer"),
  pdfWatermark: document.querySelector("#opt-pdf-watermark")
};

let settings = await loadSettings();

function showStatus(message) {
  statusNode.textContent = message;
  statusNode.classList.add("show");
  clearTimeout(showStatus.timer);
  showStatus.timer = setTimeout(() => statusNode.classList.remove("show"), 2600);
}

function updateFilenamePreview() {
  const sample = {
    sourceTitle: "WinShot X Architecture",
    sourceUrl: "https://winshot.example/docs",
    mode: "full-page"
  };
  const name = renderFileName(
    nodes.fileNameTemplate.value,
    sample,
    new Date(),
    Number(nodes.fileNameCounter.value) || 1,
    Number(nodes.fileNameCounterPad.value) || 0
  );
  previewNode.textContent = `${name}.png`;
}

function renderSettings() {
  nodes.autoOpenDesktop.checked = settings.autoOpenDesktop;
  nodes.delayMs.value = String(settings.delayMs);
  nodes.settleTimeoutMs.value = String(settings.settleTimeoutMs);
  nodes.maxDurationMin.value = String(settings.maxDurationMs / 60_000);
  nodes.maxTiles.value = String(settings.maxTiles);
  nodes.maxHeightCss.value = String(settings.maxHeightCss);
  nodes.batchMode.value = settings.batchMode;
  nodes.historyRetentionDays.value = String(settings.historyRetentionDays);
  nodes.captureInfiniteGrowth.checked = settings.captureInfiniteGrowth;
  nodes.contextMenu.checked = settings.contextMenu;
  nodes.morphIcons.checked = settings.morphIcons;
  nodes.fileNameTemplate.value = settings.fileNameTemplate;
  nodes.fileNameCounter.value = String(settings.fileNameCounter);
  nodes.fileNameCounterPad.value = String(settings.fileNameCounterPad);
  const qualityPct = Math.round(settings.imageQuality * 100);
  nodes.imageQuality.value = String(qualityPct);
  qualityValueNode.textContent = `${qualityPct}%`;
  nodes.canvasFill.value = settings.canvasFill;
  nodes.canvasFillColor.value = settings.canvasFillColor;
  nodes.canvasFillHex.value = settings.canvasFillColor;
  nodes.pdfLayout.value = settings.pdf.layout;
  nodes.pdfPageSize.value = settings.pdf.pageSize;
  nodes.pdfWidth.value = String(settings.pdf.customWidthIn);
  nodes.pdfHeight.value = String(settings.pdf.customHeightIn);
  nodes.pdfHeader.value = settings.pdf.header;
  nodes.pdfFooter.value = settings.pdf.footer;
  nodes.pdfWatermark.value = settings.pdf.watermark;
  updateFilenamePreview();
}

async function persist(message = "Settings saved.") {
  const customHex = normalizeHexColor(nodes.canvasFillHex.value, nodes.canvasFillColor.value);
  settings = await saveSettings(normalizeSettings({
    ...settings,
    autoOpenDesktop: nodes.autoOpenDesktop.checked,
    delayMs: Number(nodes.delayMs.value),
    settleTimeoutMs: Number(nodes.settleTimeoutMs.value),
    maxDurationMs: Number(nodes.maxDurationMin.value) * 60_000,
    maxTiles: Number(nodes.maxTiles.value),
    maxHeightCss: Number(nodes.maxHeightCss.value),
    batchMode: nodes.batchMode.value,
    historyRetentionDays: Number(nodes.historyRetentionDays.value),
    captureInfiniteGrowth: nodes.captureInfiniteGrowth.checked,
    contextMenu: nodes.contextMenu.checked,
    morphIcons: nodes.morphIcons.checked,
    fileNameTemplate: nodes.fileNameTemplate.value,
    fileNameCounter: Number(nodes.fileNameCounter.value),
    fileNameCounterPad: Number(nodes.fileNameCounterPad.value),
    imageQuality: Number(nodes.imageQuality.value) / 100,
    canvasFill: nodes.canvasFill.value,
    canvasFillColor: customHex,
    pdf: {
      layout: nodes.pdfLayout.value,
      pageSize: nodes.pdfPageSize.value,
      customWidthIn: Number(nodes.pdfWidth.value),
      customHeightIn: Number(nodes.pdfHeight.value),
      header: nodes.pdfHeader.value,
      footer: nodes.pdfFooter.value,
      watermark: nodes.pdfWatermark.value
    }
  }));
  renderSettings();
  showStatus(message);
}

async function refreshBridgeStatus() {
  bridgeTitle.textContent = "Checking WinShot X desktop bridge…";
  const result = await checkDesktopBridge();
  bridgeTitle.textContent = result.connected
    ? `Connected to WinShot X Desktop ${result.version || ""}`.trim()
    : "Zero-setup clipboard + winshot:// handoff active";
  bridgeDetail.textContent = result.message;
  grantNativeButton.hidden = Boolean(result.permissionGranted);
}

nodes.imageQuality.addEventListener("input", () => {
  qualityValueNode.textContent = `${nodes.imageQuality.value}%`;
});
nodes.canvasFillColor.addEventListener("input", () => {
  nodes.canvasFillHex.value = nodes.canvasFillColor.value.toUpperCase();
});
nodes.fileNameTemplate.addEventListener("input", updateFilenamePreview);
nodes.fileNameCounter.addEventListener("input", updateFilenamePreview);
nodes.fileNameCounterPad.addEventListener("input", updateFilenamePreview);

for (const node of Object.values(nodes)) {
  node.addEventListener("change", () => persist().catch((error) => showStatus(error.message)));
}

checkBridgeButton.addEventListener("click", () => {
  refreshBridgeStatus().then(() => showStatus("Checked WinShot X desktop bridge."));
});

grantNativeButton.addEventListener("click", async () => {
  try {
    const granted = await chrome.permissions.request({ permissions: ["nativeMessaging"] });
    showStatus(granted ? "Native Messaging permission granted." : "Permission declined; clipboard + winshot:// fallback remains active.");
    await refreshBridgeStatus();
  } catch (error) {
    showStatus(error.message);
  }
});

document.querySelector("#reset-defaults").addEventListener("click", async () => {
  settings = await saveSettings({
    ...DEFAULT_SETTINGS,
    fileNameCounter: settings.fileNameCounter,
    recentColors: settings.recentColors
  });
  renderSettings();
  showStatus("Restored WinShot X defaults.");
});

renderSettings();
refreshBridgeStatus().catch(() => {});
