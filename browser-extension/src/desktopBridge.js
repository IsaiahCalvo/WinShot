export const NATIVE_HOST_NAME = "com.kalvoe.winshotx";

export const HANDOFF_ACTIONS = Object.freeze({
  EDIT: "edit",
  PIN: "pin",
  OVERLAY: "overlay"
});

export function normalizeHandoffAction(action) {
  const value = String(action || "edit").trim().toLowerCase();
  if (value === "pin") return HANDOFF_ACTIONS.PIN;
  if (value === "overlay" || value === "thumbnail") return HANDOFF_ACTIONS.OVERLAY;
  return HANDOFF_ACTIONS.EDIT;
}

export function buildDesktopUrl(command, options = {}) {
  const clean = String(command || "").trim().toLowerCase();
  if (clean === "capture-window") return "winshot://capture-window";
  if (clean === "load-clipboard") {
    const then = normalizeHandoffAction(options.then || options.action);
    const desktopThen = then === HANDOFF_ACTIONS.OVERLAY ? "overlay" : then;
    return `winshot://load-clipboard?then=${encodeURIComponent(desktopThen)}`;
  }
  if (clean) return `winshot://${encodeURIComponent(clean)}`;
  return "winshot://load-clipboard?then=edit";
}

export function computeVisibleScale(pixelWidth, pixelHeight, cssWidth, cssHeight, devicePixelRatio = 1) {
  const pxW = Number(pixelWidth);
  const pxH = Number(pixelHeight);
  if (!Number.isFinite(pxW) || !Number.isFinite(pxH) || pxW <= 0 || pxH <= 0) {
    throw new Error("Invalid visible screenshot dimensions.");
  }
  const cW = Number(cssWidth);
  const cH = Number(cssHeight);
  if (Number.isFinite(cW) && Number.isFinite(cH) && cW > 0 && cH > 0) {
    return {
      widthCss: cW,
      heightCss: cH,
      scaleX: pxW / cW,
      scaleY: pxH / cH
    };
  }
  const dpr = Number(devicePixelRatio);
  if (Number.isFinite(dpr) && dpr > 0) {
    return {
      widthCss: pxW / dpr,
      heightCss: pxH / dpr,
      scaleX: dpr,
      scaleY: dpr
    };
  }
  return {
    widthCss: pxW,
    heightCss: pxH,
    scaleX: 1,
    scaleY: 1
  };
}

export function computeViewportScale(pixelWidth, pixelHeight, viewport) {
  const zoom = viewport.scale || 1;
  const dpr = viewport.devicePixelRatio * zoom;
  const dimension = (pixels, layout, inner) => {
    const rendered = inner >= layout && zoom === 1 ? inner : layout;
    // Chromium may exclude a scrollbar from the bitmap. Use the reported DPR
    // when either viewport size matches to within one pixel of screenshot rounding.
    if (Number.isFinite(dpr) && dpr > 0 &&
        [layout, rendered].some((size) => Math.abs(size * dpr - pixels) <= 1)) {
      return pixels / dpr;
    }
    return rendered;
  };
  return computeVisibleScale(pixelWidth, pixelHeight,
    dimension(pixelWidth, viewport.width, viewport.innerWidth),
    dimension(pixelHeight, viewport.height, viewport.innerHeight), dpr);
}

export function isMacPlatform(os) {
  return String(os || "").toLowerCase() === "mac";
}

export function formatShortcutForPlatform(shortcut, os = "win") {
  const raw = String(shortcut || "").trim();
  if (!raw) return "";
  const mac = isMacPlatform(os);
  // Chrome on macOS may return either glyph strings (⌃⇧S) or token strings (MacCtrl+Shift+S).
  if (mac && /[⌘⌃⌥⇧]/.test(raw)) return raw.replace(/\s+/g, "");
  const parts = raw.split("+").map((part) => part.trim()).filter(Boolean);
  if (!parts.length) return raw;
  if (mac) {
    const map = {
      command: "⌘",
      cmd: "⌘",
      meta: "⌘",
      macctrl: "⌃",
      ctrl: "⌃",
      control: "⌃",
      alt: "⌥",
      option: "⌥",
      shift: "⇧"
    };
    return parts.map((part) => map[part.toLowerCase()] || part.toUpperCase()).join("");
  }
  const map = {
    macctrl: "Ctrl",
    control: "Ctrl",
    ctrl: "Ctrl",
    command: "Ctrl",
    cmd: "Ctrl",
    option: "Alt",
    alt: "Alt",
    shift: "Shift"
  };
  return parts.map((part) => map[part.toLowerCase()] || (part.length === 1 ? part.toUpperCase() : part)).join("+");
}

export function desktopWindowHotkeyLabel(os = "win") {
  return isMacPlatform(os) ? "⌃⇧8" : "Ctrl+Shift+8";
}

export function modifierHintLabels(os = "win") {
  if (isMacPlatform(os)) {
    return {
      primary: "⌘",
      secondary: "⌥",
      windowCapture: "⌃⇧8"
    };
  }
  return {
    primary: "Ctrl",
    secondary: "Alt",
    windowCapture: "Ctrl+Shift+8"
  };
}

export async function getPlatformOs(chromeApi = globalThis.chrome) {
  try {
    if (typeof chromeApi?.runtime?.getPlatformInfo === "function") {
      const info = await chromeApi.runtime.getPlatformInfo();
      if (info?.os) return info.os;
    }
  } catch {
    // Fall back to user-agent sniffing outside extension contexts.
  }
  if (typeof navigator !== "undefined" && /Mac|iPhone|iPad|iPod/i.test(navigator.platform || navigator.userAgent || "")) {
    return "mac";
  }
  return "win";
}

export async function getCommandShortcuts(chromeApi = globalThis.chrome, osOverride = null) {
  const os = osOverride || await getPlatformOs(chromeApi);
  const shortcuts = {};
  try {
    if (typeof chromeApi?.commands?.getAll === "function") {
      const commands = await chromeApi.commands.getAll();
      for (const command of commands || []) {
        if (!command?.name) continue;
        shortcuts[command.name] = formatShortcutForPlatform(command.shortcut || "", os);
      }
    }
  } catch {
    // Keep empty map when chrome.commands is unavailable.
  }
  return { os, shortcuts };
}

export async function hasNativeMessagingPermission(chromeApi = globalThis.chrome) {
  if (typeof chromeApi?.runtime?.sendNativeMessage !== "function") return false;
  if (typeof chromeApi?.permissions?.contains !== "function") return true;
  try {
    return Boolean(await chromeApi.permissions.contains({ permissions: ["nativeMessaging"] }));
  } catch {
    return false;
  }
}

export async function sendNativeCommand(payload, { chromeApi = globalThis.chrome, timeoutMs = 4000, hostName = NATIVE_HOST_NAME } = {}) {
  const permitted = await hasNativeMessagingPermission(chromeApi);
  if (!permitted) {
    return {
      ok: false,
      transport: "native-messaging",
      ack: false,
      code: "permission-not-granted",
      error: "Native Messaging permission is not granted."
    };
  }
  const message = {
    protocolVersion: 2,
    source: "winshot-x-extension",
    ...payload
  };
  try {
    const response = await new Promise((resolve, reject) => {
      let settled = false;
      const timer = setTimeout(() => {
        if (settled) return;
        settled = true;
        reject(new Error("WinShot X desktop host did not respond in time."));
      }, timeoutMs);
      const finish = (err, value) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (err) reject(err);
        else resolve(value);
      };
      try {
        const maybePromise = chromeApi.runtime.sendNativeMessage(hostName, message, (reply) => {
          const lastError = chromeApi.runtime?.lastError;
          if (lastError) finish(new Error(lastError.message || "Native host unavailable."));
          else finish(null, reply);
        });
        if (maybePromise && typeof maybePromise.then === "function") {
          maybePromise.then((reply) => finish(null, reply), (error) => finish(error));
        }
      } catch (error) {
        finish(error);
      }
    });

    if (response && typeof response === "object" && !Array.isArray(response) && response.ok === false) {
      return {
        ok: false,
        transport: "native-messaging",
        handled: true,
        ack: false,
        code: response.code || "host-error",
        error: response.error || "WinShot X desktop rejected the command.",
        response
      };
    }
    if (!response || typeof response !== "object" || Array.isArray(response) || response.ok !== true) {
      return {
        ok: false,
        ack: false,
        transport: "native-messaging",
        code: "invalid-reply",
        error: "WinShot X desktop did not acknowledge the command."
      };
    }
    return { ok: true, ack: true, transport: "native-messaging", response };
  } catch (error) {
    return {
      ok: false,
      transport: "native-messaging",
      ack: false,
      code: "host-unavailable",
      error: error instanceof Error ? error.message : String(error || "Native host unavailable.")
    };
  }
}

export async function checkDesktopBridge({ chromeApi = globalThis.chrome } = {}) {
  const permissionGranted = await hasNativeMessagingPermission(chromeApi);
  if (!permissionGranted) {
    return {
      connected: false,
      permissionGranted: false,
      hostName: NATIVE_HOST_NAME,
      mode: "protocol-fallback",
      message: "Using zero-setup clipboard + winshot:// handoff (Native Messaging optional)."
    };
  }
  const ping = await sendNativeCommand({ command: "ping" }, { chromeApi, timeoutMs: 2500 });
  if (ping.ok) {
    return {
      connected: true,
      permissionGranted: true,
      hostName: NATIVE_HOST_NAME,
      mode: "native-messaging",
      version: ping.response?.version || "2.0.0",
      platform: ping.response?.platform || null,
      message: `Connected to WinShot X desktop (${ping.response?.version || "2.0.0"}).`
    };
  }
  return {
    connected: false,
    permissionGranted: true,
    hostName: NATIVE_HOST_NAME,
    mode: "protocol-fallback",
    error: ping.error,
    message: `Native host not detected (${ping.error}). Falling back to clipboard + winshot:// handoff.`
  };
}

export async function invokeProtocolUrl(url, { openUrlFn = null, inFrame = false } = {}) {
  if (typeof openUrlFn === "function") {
    await openUrlFn(url);
    return { invoked: true, url };
  }
  if (typeof document === "undefined" || !document.body) {
    throw new Error("Open the WinShot X extension popup to request desktop window capture.");
  }
  const anchor = document.createElement("a");
  anchor.href = url;
  anchor.hidden = true;
  if (inFrame) {
    // The protocol handler may close an initial tab. Target a child frame so
    // this request cannot replace the tab that the user wants to capture.
    const frame = document.createElement("iframe");
    frame.name = `winshot-protocol-${crypto.randomUUID()}`;
    frame.hidden = true;
    document.body.append(frame);
    anchor.target = frame.name;
    setTimeout(() => frame.remove(), 30_000);
  }
  document.body.append(anchor);
  anchor.click();
  anchor.remove();
  return { invoked: true, url };
}

export async function captureBrowserWindow({ chromeApi = globalThis.chrome, tabId = null, os = null, openUrlFn = null } = {}) {
  const platform = os || await getPlatformOs(chromeApi);
  const hotkey = desktopWindowHotkeyLabel(platform);
  const nativeResult = await sendNativeCommand({ command: "capture-window", tabId }, { chromeApi });
  if (nativeResult.ok) {
    return {
      ok: true,
      transport: "native-messaging",
      ack: true,
      response: nativeResult.response,
      message: nativeResult.response?.message || "WinShot X desktop captured the browser window."
    };
  }
  if (nativeResult.handled) {
    return {
      ok: false,
      transport: "native-messaging",
      ack: false,
      error: nativeResult.error,
      message: `WinShot X desktop could not capture this window: ${nativeResult.error}`
    };
  }
  const url = buildDesktopUrl("capture-window");
  try {
    await invokeProtocolUrl(url, { openUrlFn, inFrame: true });
    return {
      ok: true,
      transport: "protocol-fallback",
      ack: false,
      url,
      fallbackReason: nativeResult.error,
      message: `Asked WinShot X desktop to capture this window. Nothing happening? Install WinShot X desktop, or press ${hotkey} in WinShot X.`
    };
  } catch (error) {
    return {
      ok: false,
      transport: "protocol-fallback",
      ack: false,
      url,
      error: error instanceof Error ? error.message : String(error),
      message: `WinShot X desktop is required for browser-window capture. You can also press ${hotkey} in WinShot X.`
    };
  }
}

async function blobToBase64(blob) {
  const buffer = await blob.arrayBuffer();
  const bytes = new Uint8Array(buffer);
  let binary = "";
  const chunkSize = 0x8000;
  for (let i = 0; i < bytes.length; i += chunkSize) {
    binary += String.fromCharCode(...bytes.subarray(i, i + chunkSize));
  }
  return btoa(binary);
}

export async function handoffImageToDesktop({
  pngBlob,
  action = HANDOFF_ACTIONS.EDIT,
  title = "",
  sourceUrl = "",
  fileName = "",
  chromeApi = globalThis.chrome,
  clipboardApi = globalThis.navigator?.clipboard,
  ClipboardItemCtor = globalThis.ClipboardItem,
  openUrlFn = null
} = {}) {
  const normalizedAction = normalizeHandoffAction(action);
  if (!(pngBlob instanceof Blob)) throw new Error("A PNG image is required for WinShot X handoff.");

  let fallbackReason = null;
  if (await hasNativeMessagingPermission(chromeApi)) {
    // Chrome caps extension -> host native messages at 64 MB; stay well under 12 MB raw PNG.
    if (pngBlob.size <= 12 * 1024 * 1024) {
      const imageBase64 = await blobToBase64(pngBlob);
      const nativeResult = await sendNativeCommand({
        command: "handoff-image",
        then: normalizedAction,
        title,
        sourceUrl,
        fileName,
        mimeType: "image/png",
        imageBase64
      }, { chromeApi, timeoutMs: 6000 });
      if (nativeResult.ok) {
        return {
          ok: true,
          transport: "native-messaging",
          ack: true,
          action: normalizedAction,
          response: nativeResult.response,
          message: normalizedAction === HANDOFF_ACTIONS.PIN
            ? "Pinned in WinShot X desktop."
            : normalizedAction === HANDOFF_ACTIONS.OVERLAY
              ? "Sent to Quick Access in WinShot X."
              : "Opened in WinShot X desktop."
        };
      }
      if (nativeResult.handled) {
        throw new Error(nativeResult.error || "WinShot X desktop rejected the image handoff.");
      }
      fallbackReason = nativeResult.error;
    } else {
      fallbackReason = "Image exceeds Native Messaging inline payload cap; using clipboard handoff.";
    }
  } else {
    fallbackReason = "Native Messaging not configured; using clipboard + winshot:// handoff.";
  }

  if (!clipboardApi?.write || typeof ClipboardItemCtor !== "function") {
    throw new Error("Clipboard image write is unavailable in this context. Save PNG and open it in WinShot X.");
  }
  await clipboardApi.write([new ClipboardItemCtor({ "image/png": pngBlob })]);
  const url = buildDesktopUrl("load-clipboard", { then: normalizedAction });
  try {
    await invokeProtocolUrl(url, { openUrlFn });
  } catch (error) {
    return {
      ok: false, ack: false, transport: "clipboard-protocol", action: normalizedAction, url,
      copiedToClipboard: true, fallbackReason, error: error.message,
      message: "PNG copied to the clipboard. The WinShot X request could not be made."
    };
  }
  return {
    ok: true,
    ack: false,
    transport: "clipboard-protocol",
    action: normalizedAction,
    url,
    copiedToClipboard: true,
    fallbackReason,
    message: "Sent to clipboard & requested WinShot X."
  };
}
