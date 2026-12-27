export function parseHex(value) {
  const cleaned = String(value || "").trim().replace(/^#/, "");
  let full = cleaned;
  if (/^[0-9a-fA-F]{3}$/.test(cleaned)) {
    full = cleaned[0] + cleaned[0] + cleaned[1] + cleaned[1] + cleaned[2] + cleaned[2];
  }
  if (!/^[0-9a-fA-F]{6}$/.test(full)) return null;
  return {
    r: parseInt(full.slice(0, 2), 16),
    g: parseInt(full.slice(2, 4), 16),
    b: parseInt(full.slice(4, 6), 16)
  };
}

export function formatHex(r, g, b) {
  const clamp = (n) => Math.max(0, Math.min(255, Math.round(n)));
  return `#${[clamp(r), clamp(g), clamp(b)].map((n) => n.toString(16).padStart(2, "0")).join("").toUpperCase()}`;
}

export function rgbToHsl(r, g, b) {
  const rn = r / 255;
  const gn = g / 255;
  const bn = b / 255;
  const max = Math.max(rn, gn, bn);
  const min = Math.min(rn, gn, bn);
  const delta = max - min;
  const l = (max + min) / 2;
  let h = 0;
  let s = 0;
  if (delta !== 0) {
    s = delta / (1 - Math.abs(2 * l - 1));
    if (max === rn) h = ((gn - bn) / delta) % 6;
    else if (max === gn) h = (bn - rn) / delta + 2;
    else h = (rn - gn) / delta + 4;
    h *= 60;
    if (h < 0) h += 360;
  }
  return {
    h: Math.round(h) % 360,
    s: Math.round(s * 100),
    l: Math.round(l * 100)
  };
}

export function rgbToCmyk(r, g, b) {
  const rn = r / 255;
  const gn = g / 255;
  const bn = b / 255;
  const k = 1 - Math.max(rn, gn, bn);
  if (k >= 0.9999) return { c: 0, m: 0, y: 0, k: 100 };
  const denom = 1 - k;
  return {
    c: Math.round(((1 - rn - k) / denom) * 100),
    m: Math.round(((1 - gn - k) / denom) * 100),
    y: Math.round(((1 - bn - k) / denom) * 100),
    k: Math.round(k * 100)
  };
}

export function formatColorValues(hexInput) {
  const rgb = parseHex(hexInput);
  if (!rgb) return null;
  const hex = formatHex(rgb.r, rgb.g, rgb.b);
  const hsl = rgbToHsl(rgb.r, rgb.g, rgb.b);
  const cmyk = rgbToCmyk(rgb.r, rgb.g, rgb.b);
  return {
    hex,
    rgb: `rgb(${rgb.r}, ${rgb.g}, ${rgb.b})`,
    hsl: `hsl(${hsl.h}, ${hsl.s}%, ${hsl.l}%)`,
    cmyk: `cmyk(${cmyk.c}%, ${cmyk.m}%, ${cmyk.y}%, ${cmyk.k}%)`,
    channels: { rgb, hsl, cmyk }
  };
}

export function relativeLuminance(r, g, b) {
  const linear = (channel) => {
    const c = channel / 255;
    return c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
  };
  return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b);
}

export function wcagContrast(fgHex, bgHex) {
  const fg = parseHex(fgHex);
  const bg = parseHex(bgHex);
  if (!fg || !bg) return null;
  const l1 = relativeLuminance(fg.r, fg.g, fg.b);
  const l2 = relativeLuminance(bg.r, bg.g, bg.b);
  const lighter = Math.max(l1, l2);
  const darker = Math.min(l1, l2);
  const ratio = (lighter + 0.05) / (darker + 0.05);
  const displayed = Math.floor(ratio * 100) / 100;
  return {
    ratio: displayed,
    formatted: `${displayed.toFixed(2)}:1`,
    aaLarge: ratio >= 3.0,
    aaNormal: ratio >= 4.5,
    aaaLarge: ratio >= 4.5,
    aaaNormal: ratio >= 7.0,
    grade: ratio >= 7.0 ? "AAA" : ratio >= 4.5 ? "AA" : ratio >= 3.0 ? "AA Large" : "Fail"
  };
}

// APCA-W3 0.0.98G-4g contrast lightness (Lc)
export function apcaContrast(textHex, bgHex) {
  const text = parseHex(textHex);
  const bg = parseHex(bgHex);
  if (!text || !bg) return null;
  const srgbToY = ({ r, g, b }) => {
    const y = 0.2126729 * Math.pow(r / 255, 2.4)
      + 0.7151522 * Math.pow(g / 255, 2.4)
      + 0.0721750 * Math.pow(b / 255, 2.4);
    return y > 0.022 ? y : y + Math.pow(0.022 - y, 1.414);
  };
  const yText = srgbToY(text);
  const yBg = srgbToY(bg);
  let lc = 0;
  if (Math.abs(yBg - yText) >= 0.0005) {
    if (yBg > yText) {
      const sapc = (Math.pow(yBg, 0.56) - Math.pow(yText, 0.57)) * 1.14;
      lc = sapc < 0.1 ? 0 : (sapc - 0.027) * 100;
    } else {
      const sapc = (Math.pow(yBg, 0.65) - Math.pow(yText, 0.62)) * 1.14;
      lc = sapc > -0.1 ? 0 : (sapc + 0.027) * 100;
    }
  }
  const rounded = Math.round(lc * 10) / 10;
  const absLc = Math.round(Math.abs(rounded) * 10) / 10;
  const level = absLc >= 75 ? "Body" : absLc >= 60 ? "Large" : absLc >= 45 ? "Subhead" : absLc >= 30 ? "Spot" : "Fail";
  return {
    lc: rounded,
    absLc,
    formatted: `Lc ${rounded >= 0 ? "+" : ""}${rounded.toFixed(0)}`,
    level
  };
}

export function hexToHsv(hexInput, previousHue = 210) {
  const rgb = parseHex(hexInput);
  if (!rgb) return { h: previousHue, s: 1, v: 1 };
  const r = rgb.r / 255;
  const g = rgb.g / 255;
  const b = rgb.b / 255;
  const max = Math.max(r, g, b);
  const min = Math.min(r, g, b);
  const delta = max - min;
  let h = previousHue;
  if (delta !== 0) {
    if (max === r) h = ((g - b) / delta) % 6;
    else if (max === g) h = (b - r) / delta + 2;
    else h = (r - g) / delta + 4;
    h *= 60;
    if (h < 0) h += 360;
  }
  const s = max === 0 ? 0 : delta / max;
  return { h, s, v: max };
}

export function hsvToHex(h, s, v) {
  const hue = ((h % 360) + 360) % 360;
  const sat = Math.max(0, Math.min(1, s));
  const val = Math.max(0, Math.min(1, v));
  const c = val * sat;
  const x = c * (1 - Math.abs(((hue / 60) % 2) - 1));
  const m = val - c;
  let r = 0; let g = 0; let b = 0;
  if (hue < 60) [r, g, b] = [c, x, 0];
  else if (hue < 120) [r, g, b] = [x, c, 0];
  else if (hue < 180) [r, g, b] = [0, c, x];
  else if (hue < 240) [r, g, b] = [0, x, c];
  else if (hue < 300) [r, g, b] = [x, 0, c];
  else [r, g, b] = [c, 0, x];
  return formatHex((r + m) * 255, (g + m) * 255, (b + m) * 255);
}
