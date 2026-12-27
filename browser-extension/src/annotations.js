import { normalizeHexColor } from "./settings.js";

export const SURVEY_PRESET_COLORS = Object.freeze([
  "#FF453A", "#FF9F0A", "#FFD60A", "#30D158",
  "#0A84FF", "#64D2FF", "#BF5AF2", "#FF375F",
  "#FFFFFF", "#A1A1A6", "#3A3A3C", "#000000"
]);

export const ANNOTATION_TOOLS = Object.freeze([
  "select", "arrow", "line", "rect", "ellipse", "text", "counter", "redact", "crop"
]);

export const REDACT_STYLES = Object.freeze(["blur", "pixelate", "blackout"]);

export function resolveCanvasFill(mode = "auto", customColor = "#1C1C1E", { supportsAlpha = true } = {}) {
  switch (mode) {
    case "transparent":
      return supportsAlpha
        ? { transparent: true, fillStyle: null }
        : { transparent: false, fillStyle: "#FFFFFF" };
    case "white":
      return { transparent: false, fillStyle: "#FFFFFF" };
    case "black":
      return { transparent: false, fillStyle: "#000000" };
    case "custom":
      return { transparent: false, fillStyle: normalizeHexColor(customColor, "#1C1C1E") };
    case "auto":
    default:
      return { transparent: false, fillStyle: "#FFFFFF" };
  }
}

export function normalizeDegrees(value) {
  const num = Number(value);
  if (!Number.isFinite(num)) return 0;
  let deg = num % 360;
  if (deg > 180) deg -= 360;
  if (deg <= -180) deg += 360;
  const rounded = Math.round(deg);
  return Object.is(rounded, -0) ? 0 : rounded;
}

export function normalizeRect(x1, y1, x2, y2) {
  const x = Math.min(x1, x2);
  const y = Math.min(y1, y2);
  return {
    x,
    y,
    width: Math.abs(x2 - x1),
    height: Math.abs(y2 - y1)
  };
}

export function clampCropRect(rect, maxWidth, maxHeight) {
  if (!rect) return null;
  const x = Math.max(0, Math.min(maxWidth - 1, Math.round(rect.x)));
  const y = Math.max(0, Math.min(maxHeight - 1, Math.round(rect.y)));
  const right = Math.max(x + 1, Math.min(maxWidth, Math.round(rect.x + rect.width)));
  const bottom = Math.max(y + 1, Math.min(maxHeight, Math.round(rect.y + rect.height)));
  const width = right - x;
  const height = bottom - y;
  if (width < 4 || height < 4) return null;
  return { x, y, width, height };
}

export function getAnnotationBounds(item) {
  if (!item) return { x: 0, y: 0, width: 0, height: 0, cx: 0, cy: 0 };
  if (item.type === "line" || item.type === "arrow") {
    const x = Math.min(item.x1, item.x2);
    const y = Math.min(item.y1, item.y2);
    const width = Math.max(12, Math.abs(item.x2 - item.x1));
    const height = Math.max(12, Math.abs(item.y2 - item.y1));
    return { x, y, width, height, cx: (item.x1 + item.x2) / 2, cy: (item.y1 + item.y2) / 2 };
  }
  if (item.type === "counter") {
    const size = item.size || 32;
    return { x: item.x - size / 2, y: item.y - size / 2, width: size, height: size, cx: item.x, cy: item.y };
  }
  const width = Math.max(4, item.width || 0);
  const height = Math.max(4, item.height || 0);
  return {
    x: item.x,
    y: item.y,
    width,
    height,
    cx: item.x + width / 2,
    cy: item.y + height / 2
  };
}

export function rotatePoint(px, py, cx, cy, radians) {
  const cos = Math.cos(radians);
  const sin = Math.sin(radians);
  const dx = px - cx;
  const dy = py - cy;
  return {
    x: cx + dx * cos - dy * sin,
    y: cy + dx * sin + dy * cos
  };
}

export function hitTestAnnotation(item, px, py, tolerance = 8) {
  const bounds = getAnnotationBounds(item);
  const rad = -((item.rotation || 0) * Math.PI) / 180;
  const local = rotatePoint(px, py, bounds.cx, bounds.cy, rad);

  if (item.type === "line" || item.type === "arrow") {
    const ax = item.x1;
    const ay = item.y1;
    const bx = item.x2;
    const by = item.y2;
    const dx = bx - ax;
    const dy = by - ay;
    const lenSq = dx * dx + dy * dy || 1;
    const t = Math.max(0, Math.min(1, ((local.x - ax) * dx + (local.y - ay) * dy) / lenSq));
    const projX = ax + t * dx;
    const projY = ay + t * dy;
    const dist = Math.hypot(local.x - projX, local.y - projY);
    return dist <= Math.max(tolerance, (item.strokeWidth || 4) + 6);
  }
  return (
    local.x >= bounds.x - tolerance &&
    local.x <= bounds.x + bounds.width + tolerance &&
    local.y >= bounds.y - tolerance &&
    local.y <= bounds.y + bounds.height + tolerance
  );
}

export function getSelectionHandles(item, scale = 1) {
  const b = getAnnotationBounds(item);
  const s = scale || 1;
  const stem = 24 / s;
  if (item.type === "line" || item.type === "arrow") {
    return {
      start: { x: item.x1, y: item.y1, kind: "corner" },
      end: { x: item.x2, y: item.y2, kind: "corner" },
      rotate: { x: b.cx, y: b.cy - stem, kind: "rotate", stemBaseX: b.cx, stemBaseY: b.cy }
    };
  }
  return {
    nw: { x: b.x, y: b.y, kind: "corner" },
    ne: { x: b.x + b.width, y: b.y, kind: "corner" },
    se: { x: b.x + b.width, y: b.y + b.height, kind: "corner" },
    sw: { x: b.x, y: b.y + b.height, kind: "corner" },
    n: { x: b.cx, y: b.y, kind: "edge-h" },
    s: { x: b.cx, y: b.y + b.height, kind: "edge-h" },
    w: { x: b.x, y: b.cy, kind: "edge-v" },
    e: { x: b.x + b.width, y: b.cy, kind: "edge-v" },
    rotate: { x: b.cx, y: b.y - stem, kind: "rotate", stemBaseX: b.cx, stemBaseY: b.y }
  };
}

export function hitTestSelectionHandle(item, px, py, scale = 1) {
  if (!item) return null;
  const b = getAnnotationBounds(item);
  const rad = -((item.rotation || 0) * Math.PI) / 180;
  const local = rotatePoint(px, py, b.cx, b.cy, rad);
  const handles = getSelectionHandles(item, scale);
  const hitRadius = 14 / (scale || 1);
  if (Math.hypot(local.x - handles.rotate.x, local.y - handles.rotate.y) <= hitRadius) {
    return "rotate";
  }
  // Use nearest centers in overlaps so every grip remains reachable.
  let nearest = null;
  let distance = Infinity;
  for (const [name, handle] of Object.entries(handles)) {
    if (name === "rotate") continue;
    const dx = (local.x - handle.x) * scale;
    const dy = (local.y - handle.y) * scale;
    const d = Math.hypot(dx, dy);
    const hit = handle.kind === "edge-h"
      ? Math.hypot(Math.max(0, Math.abs(dx) - 10), dy) <= 7
      : handle.kind === "edge-v"
        ? Math.hypot(dx, Math.max(0, Math.abs(dy) - 10)) <= 7
        : d <= 10;
    if (hit && d < distance) {
      nearest = name;
      distance = d;
    }
  }
  return nearest;
}

export function moveAnnotation(item, dx, dy) {
  if (item.type === "line" || item.type === "arrow") {
    return { ...item, x1: item.x1 + dx, y1: item.y1 + dy, x2: item.x2 + dx, y2: item.y2 + dy };
  }
  return { ...item, x: item.x + dx, y: item.y + dy };
}

export function resizeAnnotation(item, handle, px, py) {
  if (!item) return item;
  const b = getAnnotationBounds(item);
  const rad = -((item.rotation || 0) * Math.PI) / 180;
  const local = rotatePoint(px, py, b.cx, b.cy, rad);

  if (item.type === "line" || item.type === "arrow") {
    if (handle !== "start" && handle !== "end") return item;
    // Work in screen coordinates, then rebase both endpoints to the new pivot.
    const start = handle === "start" ? { x: px, y: py } : rotatePoint(item.x1, item.y1, b.cx, b.cy, -rad);
    const end = handle === "end" ? { x: px, y: py } : rotatePoint(item.x2, item.y2, b.cx, b.cy, -rad);
    const cx = (start.x + end.x) / 2;
    const cy = (start.y + end.y) / 2;
    const a = rotatePoint(start.x, start.y, cx, cy, rad);
    const z = rotatePoint(end.x, end.y, cx, cy, rad);
    return { ...item, x1: a.x, y1: a.y, x2: z.x, y2: z.y };
  }

  if (item.type === "counter") {
    const radius = Math.max(12, Math.hypot(local.x - b.cx, local.y - b.cy));
    return { ...item, size: Math.round(radius * 2) };
  }

  let left = b.x;
  let right = b.x + b.width;
  let top = b.y;
  let bottom = b.y + b.height;

  if (handle.includes("w")) left = Math.min(right - 12, local.x);
  if (handle.includes("e")) right = Math.max(left + 12, local.x);
  if (handle.includes("n")) top = Math.min(bottom - 12, local.y);
  if (handle.includes("s")) bottom = Math.max(top + 12, local.y);

  return {
    ...item,
    x: left,
    y: top,
    width: Math.max(12, right - left),
    height: Math.max(12, bottom - top)
  };
}

export function createHistoryStack(initialState) {
  const clone = (value) => JSON.parse(JSON.stringify(value));
  const past = [];
  let present = clone(initialState);
  const future = [];
  return {
    get state() { return present; },
    canUndo() { return past.length > 0; },
    canRedo() { return future.length > 0; },
    push(nextState) {
      past.push(clone(present));
      if (past.length > 80) past.shift();
      present = clone(nextState);
      future.length = 0;
      return present;
    },
    undo() {
      if (!past.length) return null;
      future.push(clone(present));
      present = past.pop();
      return clone(present);
    },
    redo() {
      if (!future.length) return null;
      past.push(clone(present));
      present = future.pop();
      return clone(present);
    }
  };
}

export function isRedaction(item) {
  return item.type === "redact" || REDACT_STYLES.includes(item.type);
}

function redactionStyle(item) {
  return item.type === "redact" ? item.redactStyle : item.type;
}

export function redactionPadding(items = [], scale = 1) {
  return items.reduce((padding, item) => {
    if (!isRedaction(item) || redactionStyle(item) === "blackout") return padding;
    return padding + (redactionStyle(item) === "pixelate"
      ? Math.ceil(Math.SQRT2 * Math.max(4, Math.round(12 * scale))) + 2
      : 4 * Math.max(2, Math.round(10 * scale)) + 2);
  }, 0);
}

// Separating axes for a capture-aligned rectangle and a rotated mark.
export function intersectsRedaction(rect, item) {
  const b = getAnnotationBounds(item);
  const angle = (item.rotation || 0) * Math.PI / 180;
  const cos = Math.cos(angle);
  const sin = Math.sin(angle);
  const x = rect.x + rect.width / 2 - b.cx;
  const y = rect.y + rect.height / 2 - b.cy;
  const w = rect.width / 2;
  const h = rect.height / 2;
  const bw = b.width / 2;
  const bh = b.height / 2;
  const c = Math.abs(cos);
  const s = Math.abs(sin);
  const epsilon = 1e-7;
  return Math.abs(x) <= w + bw * c + bh * s + epsilon &&
    Math.abs(y) <= h + bw * s + bh * c + epsilon &&
    Math.abs(x * cos + y * sin) <= bw + w * c + h * s + epsilon &&
    Math.abs(-x * sin + y * cos) <= bh + w * s + h * c + epsilon;
}

function pixelateImage(ctx, width, height, step) {
  const image = ctx.getImageData(0, 0, width, height);
  const { data } = image;
  for (let y = 0; y < height; y += step) {
    for (let x = 0; x < width; x += step) {
      const right = Math.min(width, x + step);
      const bottom = Math.min(height, y + step);
      let red = 0, green = 0, blue = 0, alpha = 0;
      for (let row = y; row < bottom; row++) {
        for (let col = x; col < right; col++) {
          const i = (row * width + col) * 4;
          red += data[i] * data[i + 3];
          green += data[i + 1] * data[i + 3];
          blue += data[i + 2] * data[i + 3];
          alpha += data[i + 3];
        }
      }
      const count = (right - x) * (bottom - y);
      for (let row = y; row < bottom; row++) {
        for (let col = x; col < right; col++) {
          const i = (row * width + col) * 4;
          data[i] = alpha ? red / alpha : 0;
          data[i + 1] = alpha ? green / alpha : 0;
          data[i + 2] = alpha ? blue / alpha : 0;
          data[i + 3] = alpha / count;
        }
      }
    }
  }
  ctx.putImageData(image, 0, 0);
}

function applySampledRedaction(ctx, cx, cy, width, height, angle, scale, pixelate) {
  const step = pixelate ? Math.max(4, Math.round(12 * scale)) : 1;
  const radius = Math.max(2, Math.round(10 * scale));
  const corners = [[0, 0], [ctx.canvas.width, 0], [0, ctx.canvas.height], [ctx.canvas.width, ctx.canvas.height]]
    .map(([x, y]) => rotatePoint(x, y, cx, cy, -angle));
  const originX = cx - width / 2;
  const originY = cy - height / 2;
  const left = Math.max(0, Math.floor((Math.min(...corners.map((p) => p.x)) - originX) / step) * step);
  const top = Math.max(0, Math.floor((Math.min(...corners.map((p) => p.y)) - originY) / step) * step);
  const right = Math.min(Math.ceil(width), Math.ceil((Math.max(...corners.map((p) => p.x)) - originX) / step) * step);
  const bottom = Math.min(Math.ceil(height), Math.ceil((Math.max(...corners.map((p) => p.y)) - originY) / step) * step);
  if (right <= left || bottom <= top) return;

  const padding = pixelate ? 0 : radius * 4;
  const sample = new OffscreenCanvas(right - left + padding * 2, bottom - top + padding * 2);
  const sampleCtx = sample.getContext("2d", { willReadFrequently: pixelate });
  sampleCtx.translate(width / 2 - left + padding, height / 2 - top + padding);
  sampleCtx.rotate(-angle);
  if (!pixelate) sampleCtx.filter = `blur(${radius}px)`;
  sampleCtx.drawImage(ctx.canvas, -cx, -cy);
  if (pixelate) pixelateImage(sampleCtx, sample.width, sample.height, step);

  ctx.save();
  ctx.translate(cx, cy);
  ctx.rotate(angle);
  ctx.beginPath();
  ctx.rect(-width / 2, -height / 2, width, height);
  ctx.clip();
  ctx.globalCompositeOperation = "copy";
  ctx.drawImage(sample, left - width / 2 - padding, top - height / 2 - padding);
  ctx.restore();
}

export function drawAnnotationItem(ctx, item, { offsetX = 0, offsetY = 0, scale = 1 } = {}) {
  const b = getAnnotationBounds(item);
  const cx = (b.cx - offsetX) * scale;
  const cy = (b.cy - offsetY) * scale;
  const rad = ((item.rotation || 0) * Math.PI) / 180;
  const strokeWidth = Math.max(1, (item.strokeWidth || 4) * scale);
  const color = item.color || "#FF453A";

  if (isRedaction(item)) {
    const width = b.width * scale;
    const height = b.height * scale;
    if (redactionStyle(item) === "blackout") {
      ctx.save();
      ctx.translate(cx, cy);
      ctx.rotate(rad);
      ctx.fillStyle = "#000000";
      ctx.fillRect(-width / 2, -height / 2, width, height);
      ctx.restore();
    } else {
      applySampledRedaction(ctx, cx, cy, width, height, rad, scale, redactionStyle(item) === "pixelate");
    }
    return;
  }

  ctx.save();
  ctx.translate(cx, cy);
  ctx.rotate(rad);
  ctx.strokeStyle = color;
  ctx.fillStyle = color;
  ctx.lineWidth = strokeWidth;
  ctx.lineCap = "round";
  ctx.lineJoin = "round";

  if (item.type === "rect") {
    const w = item.width * scale;
    const h = item.height * scale;
    const r = Math.min(8 * scale, w / 4, h / 4);
    ctx.beginPath();
    if (typeof ctx.roundRect === "function") ctx.roundRect(-w / 2, -h / 2, w, h, r);
    else ctx.rect(-w / 2, -h / 2, w, h);
    ctx.stroke();
  } else if (item.type === "ellipse") {
    const rx = (item.width * scale) / 2;
    const ry = (item.height * scale) / 2;
    ctx.beginPath();
    ctx.ellipse(0, 0, Math.max(1, rx), Math.max(1, ry), 0, 0, Math.PI * 2);
    ctx.stroke();
  } else if (item.type === "line" || item.type === "arrow") {
    const x1 = (item.x1 - b.cx) * scale;
    const y1 = (item.y1 - b.cy) * scale;
    const x2 = (item.x2 - b.cx) * scale;
    const y2 = (item.y2 - b.cy) * scale;
    ctx.beginPath();
    ctx.moveTo(x1, y1);
    ctx.lineTo(x2, y2);
    ctx.stroke();
    if (item.type === "arrow") {
      const angle = Math.atan2(y2 - y1, x2 - x1);
      const headLen = Math.max(12 * scale, strokeWidth * 3.4);
      ctx.beginPath();
      ctx.moveTo(x2, y2);
      ctx.lineTo(x2 - headLen * Math.cos(angle - Math.PI / 6), y2 - headLen * Math.sin(angle - Math.PI / 6));
      ctx.lineTo(x2 - headLen * Math.cos(angle + Math.PI / 6), y2 - headLen * Math.sin(angle + Math.PI / 6));
      ctx.closePath();
      ctx.fill();
    }
  } else if (item.type === "counter") {
    const radius = ((item.size || 32) * scale) / 2;
    ctx.beginPath();
    ctx.arc(0, 0, radius, 0, Math.PI * 2);
    ctx.fill();
    ctx.strokeStyle = "#FFFFFF";
    ctx.lineWidth = Math.max(1.5, 2 * scale);
    ctx.stroke();
    ctx.fillStyle = "#FFFFFF";
    ctx.font = `700 ${Math.max(11, Math.round(radius * 1.15))}px -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif`;
    ctx.textAlign = "center";
    ctx.textBaseline = "middle";
    ctx.fillText(String(item.number || 1), 0, 1 * scale);
  } else if (item.type === "text") {
    const fontSize = Math.max(12, Math.round((item.fontSize || 20) * scale));
    const text = String(item.text || "Note");
    const padX = 8 * scale;
    const padY = 5 * scale;
    ctx.font = `600 ${fontSize}px -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif`;
    const metrics = ctx.measureText(text);
    const w = Math.max(item.width * scale, metrics.width + padX * 2);
    const h = Math.max(item.height * scale, fontSize + padY * 2);
    ctx.fillStyle = "rgba(28, 28, 30, 0.86)";
    ctx.beginPath();
    if (typeof ctx.roundRect === "function") ctx.roundRect(-w / 2, -h / 2, w, h, 6 * scale);
    else ctx.rect(-w / 2, -h / 2, w, h);
    ctx.fill();
    ctx.strokeStyle = color;
    ctx.lineWidth = Math.max(1.5, 2 * scale);
    ctx.stroke();
    ctx.fillStyle = color;
    ctx.textAlign = "center";
    ctx.textBaseline = "middle";
    ctx.fillText(text, 0, 1 * scale);
  }
  ctx.restore();
}

export function drawAnnotations(ctx, items = [], options = {}) {
  if (!Array.isArray(items) || !items.length) return;
  for (const item of items) {
    drawAnnotationItem(ctx, item, options);
  }
}

// Draws Survey's selection chrome: 8-handle white corner circles + 28x8 white pill edge grips
// + 20px white/blue rotate handle with stem!
export function drawSurveySelection(ctx, item, viewScale = 1) {
  if (!item) return;
  const b = getAnnotationBounds(item);
  const s = viewScale || 1;
  const rad = ((item.rotation || 0) * Math.PI) / 180;
  const inv = 1 / s;

  ctx.save();
  ctx.translate(b.cx, b.cy);
  ctx.rotate(rad);

  const line = item.type === "line" || item.type === "arrow";
  const handles = getSelectionHandles(item, s);
  ctx.strokeStyle = "#0A84FF";
  ctx.lineWidth = 1.5 * inv;
  if (!line) ctx.strokeRect(-b.width / 2, -b.height / 2, b.width, b.height);

  const stemY = handles.rotate.stemBaseY - b.cy;
  const rotateY = handles.rotate.y - b.cy;
  ctx.beginPath();
  ctx.moveTo(0, stemY);
  ctx.lineTo(0, rotateY);
  ctx.stroke();

  const rotRadius = 10 * inv; // 20px diameter
  ctx.beginPath();
  ctx.arc(0, rotateY, rotRadius, 0, Math.PI * 2);
  ctx.fillStyle = "#FFFFFF";
  ctx.fill();
  ctx.lineWidth = 2 * inv;
  ctx.strokeStyle = "#0A84FF";
  ctx.stroke();

  // Inner rotate arc glyph
  ctx.beginPath();
  ctx.arc(0, rotateY, 4.5 * inv, -Math.PI * 0.75, Math.PI * 0.5);
  ctx.lineWidth = 1.6 * inv;
  ctx.strokeStyle = "#0A84FF";
  ctx.stroke();

  // 4 edge 28x8 white pill grips
  const pillW = 28 * inv;
  const pillH = 8 * inv;
  const drawPill = (cx, cy, vertical) => {
    const w = vertical ? pillH : pillW;
    const h = vertical ? pillW : pillH;
    const r = Math.min(w, h) / 2;
    ctx.beginPath();
    if (typeof ctx.roundRect === "function") ctx.roundRect(cx - w / 2, cy - h / 2, w, h, r);
    else ctx.rect(cx - w / 2, cy - h / 2, w, h);
    ctx.fillStyle = "#FFFFFF";
    ctx.fill();
    ctx.lineWidth = 1.5 * inv;
    ctx.strokeStyle = "#0A84FF";
    ctx.stroke();
  };
  const cornerR = 5.5 * inv;
  for (const handle of Object.values(handles)) {
    const x = handle.x - b.cx;
    const y = handle.y - b.cy;
    if (handle.kind.startsWith("edge")) {
      drawPill(x, y, handle.kind === "edge-v");
      continue;
    }
    if (handle.kind !== "corner") continue;
    ctx.beginPath();
    ctx.arc(x, y, cornerR, 0, Math.PI * 2);
    ctx.fillStyle = "#FFFFFF";
    ctx.fill();
    ctx.lineWidth = 1.5 * inv;
    ctx.strokeStyle = "#0A84FF";
    ctx.stroke();
  }

  ctx.restore();
}
