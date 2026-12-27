// Zero-dependency SVG stroke morphing engine matching crates/winshot-core/src/morph_icon.rs:
// closed-form 2D Procrustes similarity, polar interpolation, optimal stroke matching,
// damped harmonic spring physics (k=380, c=28), and momentum-preserving mid-flight retargeting.

export const DEFAULT_SAMPLES = 24;
export const MAX_SAMPLES = 256;
export const MAX_STROKES = 64;
export const MAX_PATH_BYTES = 65_536;
export const DEFAULT_SPRING = Object.freeze({ stiffness: 380, damping: 28 });

const MAX_FLAT_POINTS = 65_536;
const MAX_COORDINATE = 1e12;
const SVG_NS = "http://www.w3.org/2000/svg";

export const MORPH_ICONS = Object.freeze({
  copy: "M9 9H19V19H9Z M5 15H4V5H14V6",
  check: "M4.5 12.75L9.5 17.75L19.5 6.25",
  text: "M4 6H20 M4 12H16 M4 18H12",
  presets: "M4 4H10V10H4Z M14 4H20V10H14Z M4 14H10V20H4Z M14 14H20V20H14Z",
  spectrum: "M4 17A8 8 0 0 1 20 17 M7.5 17A4.5 4.5 0 0 1 16.5 17 M4 20H20",
  fillAuto: "M12 3L14.5 9.5L21 12L14.5 14.5L12 21L9.5 14.5L3 12L9.5 9.5Z",
  fillTransparent: "M4 4H20V20H4Z M12 4V20 M4 12H20",
  fillWhite: "M12 3A9 9 0 1 0 12 21A9 9 0 1 0 12 3Z",
  fillBlack: "M12 3A9 9 0 1 0 12 21A9 9 0 1 0 12 3Z M7 17L17 7",
  fillCustom: "M12 3L19 11A7 7 0 1 1 5 11Z",
  plus: "M2 12H22 M12 2V22",
  close: "M4.92893219 4.92893219L19.07106781 19.07106781 M19.07106781 4.92893219L4.92893219 19.07106781"
});

const clamp = (v, lo, hi) => (v < lo ? lo : v > hi ? hi : v);
const rot = (x, y, s, c) => [x * c - y * s, x * s + y * c];

export function isSpringSettled(state, target = 1) {
  return Math.abs(target - state.position) < 0.001 && Math.abs(state.velocity) < 0.001;
}

export function stepSpring(state, target = 1, dtSeconds = 1 / 60, spring = DEFAULT_SPRING) {
  const { stiffness, damping } = spring;
  if (
    ![state.position, state.velocity, target, dtSeconds, stiffness, damping].every(Number.isFinite) ||
    dtSeconds < 0 || stiffness <= 0 || damping < 0
  ) {
    throw new RangeError("Invalid spring parameters");
  }
  if (dtSeconds > 0 && !isSpringSettled(state, target)) {
    const steps = clamp(Math.ceil(dtSeconds * 240), 1, 256);
    const dt = dtSeconds / steps;
    const force = dt * stiffness * 0.5;
    const divisor = 1 + dt * (damping + force) * 0.5;
    let x = state.position - target;
    let v = state.velocity;
    for (let i = 0; i < steps; i++) {
      const midV = (v - force * x) / divisor;
      x += dt * midV;
      v = 2 * midV - v;
    }
    const pos = x + target;
    if (!Number.isFinite(pos) || !Number.isFinite(v)) throw new RangeError("Spring overflow");
    state.position = pos;
    state.velocity = v;
  }
  const settled = isSpringSettled(state, target);
  if (settled) {
    state.position = target;
    state.velocity = 0;
  }
  return settled;
}

export function parseSvgPath(path) {
  if (typeof path !== "string") throw new TypeError("SVG path must be a string");
  if (path.length > MAX_PATH_BYTES) throw new RangeError("SVG path exceeds limit");
  let i = 0;
  const n = path.length;
  const space = () => {
    while (i < n && (path[i] === " " || path[i] === "\t" || path[i] === "\r" || path[i] === "\n")) i++;
  };
  const sep = (comma) => {
    space();
    if (comma && path[i] === ",") { i++; space(); }
  };
  const num = (comma) => {
    sep(comma);
    let neg = false;
    if (path[i] === "-" || path[i] === "+") { neg = path[i++] === "-"; }
    let digits = false;
    let frac = false;
    const start = i;
    while (i < n) {
      const c = path.charCodeAt(i);
      if (c >= 48 && c <= 57) { digits = true; i++; }
      else if (!frac && c === 46) { frac = true; i++; }
      else break;
    }
    if (!digits) throw new SyntaxError("Invalid SVG path number");
    if (path[i] === "e" || path[i] === "E") {
      i++;
      if (path[i] === "-" || path[i] === "+") i++;
      let expDigits = false;
      while (i < n && path.charCodeAt(i) >= 48 && path.charCodeAt(i) <= 57) { expDigits = true; i++; }
      if (!expDigits) throw new SyntaxError("Invalid SVG path exponent");
    }
    const v = Number(path.slice(start, i));
    if (!Number.isFinite(v) || Math.abs(v) > MAX_COORDINATE) throw new RangeError("SVG coordinate out of range");
    return v === 0 ? 0 : neg ? -v : v;
  };
  const pt = (bx, by, comma) => [bx + num(comma), by + num(true)];
  const flag = () => {
    sep(true);
    const ch = path[i];
    if (ch !== "0" && ch !== "1") throw new SyntaxError("Invalid SVG arc flag");
    i++;
    return ch === "1";
  };

  const lines = [];
  let pts = [];
  let budget = MAX_FLAT_POINTS;
  let cx = 0, cy = 0, sx = 0, sy = 0, kx = 0, ky = 0;
  let cmd = "";
  let prev = "";

  const push = (x, y) => {
    if (budget-- <= 0) throw new RangeError("SVG path complexity limit");
    pts.push([x, y]);
  };
  const begin = (x, y) => { if (!pts.length) push(x, y); };
  const finish = (closed) => {
    if (pts.length < 2) { pts = []; return; }
    if (lines.length >= MAX_STROKES) throw new RangeError("Too many SVG strokes");
    lines.push({ points: pts, closed });
    pts = [];
  };
  const cubic = (a, b, c, d, depth) => {
    const poly = Math.hypot(b[0] - a[0], b[1] - a[1]) + Math.hypot(c[0] - b[0], c[1] - b[1]) + Math.hypot(d[0] - c[0], d[1] - c[1]);
    if (depth === 8 || poly - Math.hypot(d[0] - a[0], d[1] - a[1]) <= poly * 1e-4) {
      push(d[0], d[1]);
      return;
    }
    const ab = [(a[0] + b[0]) * 0.5, (a[1] + b[1]) * 0.5];
    const bc = [(b[0] + c[0]) * 0.5, (b[1] + c[1]) * 0.5];
    const cd = [(c[0] + d[0]) * 0.5, (c[1] + d[1]) * 0.5];
    const abc = [(ab[0] + bc[0]) * 0.5, (ab[1] + bc[1]) * 0.5];
    const bcd = [(bc[0] + cd[0]) * 0.5, (bc[1] + cd[1]) * 0.5];
    const mid = [(abc[0] + bcd[0]) * 0.5, (abc[1] + bcd[1]) * 0.5];
    cubic(a, ab, abc, mid, depth + 1);
    cubic(mid, bcd, cd, d, depth + 1);
  };
  const arc = (fx, fy, tx, ty, rxIn, ryIn, deg, large, sweep) => {
    if (fx === tx && fy === ty) return;
    let rx = Math.abs(rxIn), ry = Math.abs(ryIn);
    if (rx === 0 || ry === 0) { push(tx, ty); return; }
    const rad = ((deg % 360) * Math.PI) / 180;
    const s = Math.sin(rad), c = Math.cos(rad);
    const [hx, hy] = rot((fx - tx) * 0.5, (fy - ty) * 0.5, -s, c);
    let ux = hx / rx, uy = hy / ry;
    let norm = Math.hypot(ux, uy);
    if (norm > 1) { rx *= norm; ry *= norm; ux /= norm; uy /= norm; norm = 1; }
    if (norm === 0) { push(tx, ty); return; }
    const side = large === sweep ? -1 : 1;
    const k = (side * Math.sqrt(Math.max(0, 1 - norm * norm))) / norm;
    const ox = uy * k, oy = -ux * k;
    const [rcx, rcy] = rot(rx * ox, ry * oy, s, c);
    const mx = (fx + tx) * 0.5 + rcx, my = (fy + ty) * 0.5 + rcy;
    const f1x = ux - ox, f1y = uy - oy;
    const l1x = -ux - ox, l1y = -uy - oy;
    const startAngle = Math.atan2(f1y, f1x);
    let delta = Math.atan2(f1x * l1y - f1y * l1x, f1x * l1x + f1y * l1y);
    if (sweep && delta < 0) delta += Math.PI * 2;
    else if (!sweep && delta > 0) delta -= Math.PI * 2;
    if (large && delta === 0) delta = sweep ? Math.PI * 2 : -Math.PI * 2;
    const steps = Math.ceil(Math.abs(delta) / (Math.PI / 32));
    for (let j = 1; j < steps; j++) {
      const a = startAngle + (delta * j) / steps;
      const [px, py] = rot(rx * Math.cos(a), ry * Math.sin(a), s, c);
      const gx = mx + px, gy = my + py;
      if (!Number.isFinite(gx) || !Number.isFinite(gy) || Math.hypot(gx, gy) > MAX_COORDINATE) {
        throw new RangeError("Arc point out of range");
      }
      push(gx, gy);
    }
    push(tx, ty);
  };

  while (true) {
    space();
    if (i >= n) break;
    const ch = path[i];
    const explicit = (ch >= "A" && ch <= "Z") || (ch >= "a" && ch <= "z");
    if (explicit) { cmd = ch; i++; }
    const kind = cmd.toUpperCase();
    if ((!prev && kind !== "M") || (!explicit && kind === "Z")) {
      throw new SyntaxError("Invalid SVG path command");
    }
    if (kind === "Z") {
      if (pts.length) { push(sx, sy); finish(true); }
      cx = sx; cy = sy; prev = kind;
      continue;
    }
    const rel = cmd >= "a" && cmd <= "z";
    const bx = rel ? cx : 0, by = rel ? cy : 0;
    let ex, ey;
    if (kind === "M" || kind === "L") {
      [ex, ey] = pt(bx, by, !explicit);
    } else if (kind === "H") {
      ex = bx + num(!explicit); ey = cy;
    } else if (kind === "V") {
      ex = cx; ey = by + num(!explicit);
    } else if (kind === "C" || kind === "S") {
      const c1 = kind === "C"
        ? pt(bx, by, !explicit)
        : (prev === "C" || prev === "S" ? [2 * cx - kx, 2 * cy - ky] : [cx, cy]);
      const c2 = pt(bx, by, kind === "C" || !explicit);
      [ex, ey] = pt(bx, by, true);
      kx = c2[0]; ky = c2[1];
      begin(cx, cy);
      cubic([cx, cy], c1, c2, [ex, ey], 0);
    } else if (kind === "Q" || kind === "T") {
      const ctrl = kind === "Q"
        ? pt(bx, by, !explicit)
        : (prev === "Q" || prev === "T" ? [2 * cx - kx, 2 * cy - ky] : [cx, cy]);
      [ex, ey] = pt(bx, by, kind === "Q" || !explicit);
      kx = ctrl[0]; ky = ctrl[1];
      const c1 = [cx + (kx - cx) * (2 / 3), cy + (ky - cy) * (2 / 3)];
      const c2 = [ex + (kx - ex) * (2 / 3), ey + (ky - ey) * (2 / 3)];
      begin(cx, cy);
      cubic([cx, cy], c1, c2, [ex, ey], 0);
    } else if (kind === "A") {
      const [rx, ry] = pt(0, 0, !explicit);
      const deg = num(true);
      const large = flag();
      const sweep = flag();
      [ex, ey] = pt(bx, by, true);
      begin(cx, cy);
      arc(cx, cy, ex, ey, rx, ry, deg, large, sweep);
    } else {
      throw new SyntaxError(`Unsupported SVG command: ${cmd}`);
    }
    if (kind === "M") {
      finish(false);
      sx = ex; sy = ey;
      push(ex, ey);
      cmd = cmd === "m" ? "l" : "L";
    } else if (kind === "L" || kind === "H" || kind === "V") {
      begin(cx, cy);
      push(ex, ey);
    }
    cx = ex; cy = ey; prev = kind;
  }
  finish(false);
  return lines;
}

function strokeCenter(points, count) {
  let sx = 0, sy = 0;
  for (let i = 0; i < count; i++) { sx += points[i][0]; sy += points[i][1]; }
  return [sx / count, sy / count];
}

function strokeCentroid(stroke) {
  return strokeCenter(stroke.points, stroke.points.length - (stroke.closed ? 1 : 0));
}

function collapseStroke(stroke, samples) {
  const c = strokeCentroid(stroke);
  const points = Array.from({ length: samples }, () => [c[0], c[1]]);
  return { points, length: 0, closed: stroke.closed, alpha: 0 };
}

function resolveSamples(samples) {
  if (samples === 0 || samples === undefined) return DEFAULT_SAMPLES;
  if (!Number.isInteger(samples) || samples < 2 || samples > MAX_SAMPLES) {
    throw new RangeError("Invalid sample count");
  }
  return samples;
}

export function samplePath(path, samples = DEFAULT_SAMPLES) {
  const count = resolveSamples(samples);
  return parseSvgPath(path).map(({ points: raw, closed }) => {
    let length = 0;
    for (let i = 1; i < raw.length; i++) {
      length += Math.hypot(raw[i][0] - raw[i - 1][0], raw[i][1] - raw[i - 1][1]);
    }
    const sampled = [raw[0].slice()];
    let edge = 0;
    let start = 0;
    let edgeLen = Math.hypot(raw[1][0] - raw[0][0], raw[1][1] - raw[0][1]);
    for (let idx = 1; idx < count - 1; idx++) {
      const at = (length * idx) / (count - 1);
      while (at > start + edgeLen && edge + 1 < raw.length - 1) {
        start += edgeLen;
        edge++;
        edgeLen = Math.hypot(raw[edge + 1][0] - raw[edge][0], raw[edge + 1][1] - raw[edge][1]);
      }
      const f = edgeLen > 0 ? (at - start) / edgeLen : 0;
      const p0 = raw[edge], p1 = raw[edge + 1];
      sampled.push([p0[0] + (p1[0] - p0[0]) * f, p0[1] + (p1[1] - p0[1]) * f]);
    }
    sampled.push(raw[raw.length - 1].slice());
    return { points: sampled, length, closed, alpha: 1 };
  });
}

function assign(rows, cols) {
  const rLen = rows.length, cLen = cols.length;
  const u = new Float64Array(rLen + 1);
  const v = new Float64Array(cLen + 1);
  const p = new Int32Array(cLen + 1);
  const way = new Int32Array(cLen + 1);
  const minv = new Float64Array(cLen + 1);
  const used = new Uint8Array(cLen + 1);
  for (let row = 1; row <= rLen; row++) {
    minv.fill(Infinity);
    used.fill(0);
    p[0] = row;
    let col = 0;
    do {
      used[col] = 1;
      const active = p[col];
      const [rc, rl] = rows[active - 1];
      let delta = Infinity, next = 0;
      for (let j = 1; j <= cLen; j++) {
        if (used[j]) continue;
        const [cc, cl] = cols[j - 1];
        const cost = Math.hypot(rc[0] - cc[0], rc[1] - cc[1]) + Math.abs(rl - cl);
        const cur = cost - u[active] - v[j];
        if (cur < minv[j]) { minv[j] = cur; way[j] = col; }
        if (minv[j] < delta) { delta = minv[j]; next = j; }
      }
      for (let j = 0; j <= cLen; j++) {
        if (used[j]) { u[p[j]] += delta; v[j] -= delta; }
        else minv[j] -= delta;
      }
      col = next;
    } while (p[col] !== 0);
    while (col !== 0) {
      p[col] = p[way[col]];
      col = way[col];
    }
  }
  const result = new Array(rLen).fill(0);
  for (let j = 1; j <= cLen; j++) {
    if (p[j] !== 0) result[p[j] - 1] = j - 1;
  }
  return result;
}

function vertexIndex(idx, count, phase, reverse, closed) {
  if (closed) return reverse ? (phase + count - idx) % count : (phase + idx) % count;
  return reverse ? count - 1 - idx : idx;
}

function makePair(from, toIn) {
  const to = { ...toIn, points: toIn.points.map((p) => [p[0], p[1]]) };
  const closed = from.closed && to.closed;
  const count = from.points.length - (closed ? 1 : 0);
  const first = strokeCenter(from.points, count);
  const last = strokeCenter(to.points, count);
  let angle = 0;
  if (from.alpha !== 0 && to.alpha !== 0) {
    let best = -Infinity, phase = 0, reverse = false;
    const offsets = closed ? count : 1;
    for (const rev of [false, true]) {
      for (let off = 0; off < offsets; off++) {
        let dot = 0, cross = 0;
        for (let idx = 0; idx < count; idx++) {
          const other = vertexIndex(idx, count, off, rev, closed);
          const px = from.points[idx][0] - first[0], py = from.points[idx][1] - first[1];
          const qx = to.points[other][0] - last[0], qy = to.points[other][1] - last[1];
          dot += px * qx + py * qy;
          cross += px * qy - py * qx;
        }
        const score = Math.hypot(dot, cross);
        const rotation = score === 0 ? 0 : Math.atan2(cross, dot);
        const tol = score * 1e-10;
        if (score > best + tol || (Math.abs(score - best) <= tol && Math.abs(rotation) < Math.abs(angle))) {
          best = score; angle = rotation; phase = off; reverse = rev;
        }
      }
    }
    if (closed) {
      const ring = to.points.slice(0, count);
      if (reverse) { ring.reverse(); phase = count - 1 - phase; }
      const rotated = ring.slice(phase).concat(ring.slice(0, phase));
      rotated.push([rotated[0][0], rotated[0][1]]);
      to.points = rotated;
    } else if (reverse) {
      to.points.reverse();
    }
  }
  return { from, to, first, last, angle };
}

function evalPairFrame(pair, progress) {
  const bounded = clamp(progress, 0, 1);
  const fade = bounded * bounded * (3 - 2 * bounded);
  const t = (pair.from.closed !== pair.to.closed || pair.from.alpha === 0 || pair.to.alpha === 0)
    ? bounded : progress;
  const fs = Math.sin(t * pair.angle), fc = Math.cos(t * pair.angle);
  const ts = Math.sin((t - 1) * pair.angle), tc = Math.cos((t - 1) * pair.angle);
  const cx = pair.first[0] + (pair.last[0] - pair.first[0]) * t;
  const cy = pair.first[1] + (pair.last[1] - pair.first[1]) * t;
  const closed = (pair.from.closed && (t === 0 || pair.to.closed)) || (pair.to.closed && t === 1);
  const alpha = pair.from.alpha + (pair.to.alpha - pair.from.alpha) * fade;
  const len = pair.from.points.length;
  const points = new Array(len);
  for (let i = 0; i < len; i++) {
    if (t === 0) { points[i] = [pair.from.points[i][0], pair.from.points[i][1]]; continue; }
    if (t === 1) { points[i] = [pair.to.points[i][0], pair.to.points[i][1]]; continue; }
    const [px, py] = rot(pair.from.points[i][0] - pair.first[0], pair.from.points[i][1] - pair.first[1], fs, fc);
    const [qx, qy] = rot(pair.to.points[i][0] - pair.last[0], pair.to.points[i][1] - pair.last[1], ts, tc);
    points[i] = [cx + px * (1 - t) + qx * t, cy + py * (1 - t) + qy * t];
  }
  const tangents = () => {
    const out = new Array(len);
    const dx = pair.last[0] - pair.first[0], dy = pair.last[1] - pair.first[1];
    for (let i = 0; i < len; i++) {
      const [px, py] = rot(pair.from.points[i][0] - pair.first[0], pair.from.points[i][1] - pair.first[1], fs, fc);
      const [qx, qy] = rot(pair.to.points[i][0] - pair.last[0], pair.to.points[i][1] - pair.last[1], ts, tc);
      const lx = px * (1 - t) + qx * t, ly = py * (1 - t) + qy * t;
      out[i] = [dx + qx - px - ly * pair.angle, dy + qy - py + lx * pair.angle];
    }
    return out;
  };
  return { points, closed, alpha, tangents };
}

export class MorphPlan {
  constructor(fromPath, toPath, samples = DEFAULT_SAMPLES) {
    const count = resolveSamples(samples);
    const built = MorphPlan.fromStrokes(samplePath(fromPath, count), samplePath(toPath, count), count);
    this.pairs = built.pairs;
    this.samples = built.samples;
  }

  static fromStrokes(from, to, samples) {
    const mapping = new Array(from.length).fill(-1);
    if (from.length && to.length) {
      const fM = from.map((s) => [strokeCentroid(s), s.length]);
      const tM = to.map((s) => [strokeCentroid(s), s.length]);
      if (from.length <= to.length) {
        assign(fM, tM).forEach((tIdx, fIdx) => { mapping[fIdx] = tIdx; });
      } else {
        assign(tM, fM).forEach((fIdx, tIdx) => { mapping[fIdx] = tIdx; });
      }
    }
    const pairs = [];
    const remaining = to.slice();
    for (let i = 0; i < from.length; i++) {
      const m = mapping[i];
      const target = m >= 0 && remaining[m] ? remaining[m] : collapseStroke(from[i], samples);
      if (m >= 0) remaining[m] = null;
      pairs.push(makePair(from[i], target));
    }
    for (const stroke of remaining) {
      if (stroke) pairs.push(makePair(collapseStroke(stroke, samples), stroke));
    }
    const plan = Object.create(MorphPlan.prototype);
    plan.pairs = pairs;
    plan.samples = samples;
    return plan;
  }

  get strokeCount() { return this.pairs.length; }
  get samplesPerStroke() { return this.samples; }

  frame(progress) {
    if (!Number.isFinite(progress) || progress < -4 || progress > 5) {
      throw new RangeError("Progress out of range [-4, 5]");
    }
    return this.pairs.map((pair) => evalPairFrame(pair, progress));
  }
}

export class MorphAnimation {
  constructor(fromPath, toPath, options = {}) {
    const { samples = DEFAULT_SAMPLES, reducedMotion = false, spring = DEFAULT_SPRING } = options;
    this.plan = new MorphPlan(fromPath, toPath, samples);
    this.reducedMotion = Boolean(reducedMotion);
    this.spring = { ...DEFAULT_SPRING, ...spring };
    this.state = { position: this.reducedMotion ? 1 : 0, velocity: 0 };
  }

  get progress() { return this.state.position; }
  get velocity() { return this.state.velocity; }

  step(dtSeconds) {
    return stepSpring(this.state, 1, dtSeconds, this.spring);
  }

  frames() {
    return this.plan.frame(this.state.position);
  }

  retarget(targetPath, { reducedMotion } = {}) {
    if (reducedMotion !== undefined) this.reducedMotion = Boolean(reducedMotion);
    const samples = this.plan.samples;
    const target = samplePath(targetPath, samples);
    const currentFrames = this.plan.frame(this.state.position);
    const visibleOld = [];
    const fromStrokes = [];
    for (const frame of currentFrames) {
      if (frame.alpha <= 0) continue;
      visibleOld.push(frame);
      let length = 0;
      for (let i = 1; i < frame.points.length; i++) {
        length += Math.hypot(frame.points[i][0] - frame.points[i - 1][0], frame.points[i][1] - frame.points[i - 1][1]);
      }
      fromStrokes.push({ points: frame.points, length, closed: frame.closed, alpha: frame.alpha });
    }
    const nextPlan = MorphPlan.fromStrokes(fromStrokes, target, samples);
    const nextState = { position: this.reducedMotion ? 1 : 0, velocity: 0 };
    if (!this.reducedMotion && this.state.velocity !== 0) {
      const nextStart = nextPlan.frame(0);
      let dot = 0, energy = 0;
      const shared = Math.min(visibleOld.length, nextStart.length);
      for (let i = 0; i < shared; i++) {
        const a = visibleOld[i], b = nextStart[i];
        const ta = a.tangents(), tb = b.tangents();
        for (let j = 0; j < ta.length; j++) {
          dot += (ta[j][0] * tb[j][0] + ta[j][1] * tb[j][1]) * a.alpha;
          energy += (tb[j][0] * tb[j][0] + tb[j][1] * tb[j][1]) * a.alpha;
        }
      }
      if (energy > 0) {
        nextState.velocity = clamp((dot * this.state.velocity) / energy, -32, 32);
      }
    }
    this.plan = nextPlan;
    this.state = nextState;
  }
}

export function strokePointsToPath(points, closed = false) {
  if (!points.length) return "";
  const end = closed && points.length > 1 ? points.length - 1 : points.length;
  let d = `M${points[0][0].toFixed(2)} ${points[0][1].toFixed(2)}`;
  for (let i = 1; i < end; i++) {
    d += `L${points[i][0].toFixed(2)} ${points[i][1].toFixed(2)}`;
  }
  return closed ? `${d}Z` : d;
}

export function prefersReducedMotion() {
  return Boolean(globalThis.matchMedia?.("(prefers-reduced-motion: reduce)")?.matches);
}

export function resolveIconPath(iconOrPath) {
  return MORPH_ICONS[iconOrPath] ?? String(iconOrPath || "");
}

export function createMorphIcon(target, initialIcon, options = {}) {
  const {
    samples = DEFAULT_SAMPLES,
    strokeWidth = 2,
    viewBox = "0 0 24 24",
    className = "morph-icon",
    getEnabled = () => true,
    spring = DEFAULT_SPRING
  } = options;

  let svg;
  if (target?.tagName?.toLowerCase() === "svg") {
    svg = target;
  } else {
    svg = document.createElementNS(SVG_NS, "svg");
    svg.setAttribute("viewBox", viewBox);
    svg.setAttribute("aria-hidden", "true");
    svg.setAttribute("focusable", "false");
    if (className) svg.setAttribute("class", className);
    target?.prepend(svg);
  }
  if (!svg.getAttribute("viewBox")) svg.setAttribute("viewBox", viewBox);

  let enabledOverride = null;
  let currentName = initialIcon;
  let currentPath = resolveIconPath(initialIcon);
  let rafId = 0;
  let lastTs = 0;
  let destroyed = false;
  const pathNodes = [];

  const isReduced = () => {
    const enabled = enabledOverride === null ? getEnabled() !== false : enabledOverride;
    return !enabled || prefersReducedMotion();
  };

  const animation = new MorphAnimation(currentPath, currentPath, {
    samples,
    reducedMotion: true,
    spring
  });

  const renderFrames = (frames) => {
    while (pathNodes.length < frames.length) {
      const node = document.createElementNS(SVG_NS, "path");
      node.setAttribute("fill", "none");
      node.setAttribute("stroke", "currentColor");
      node.setAttribute("stroke-width", String(strokeWidth));
      node.setAttribute("stroke-linecap", "round");
      node.setAttribute("stroke-linejoin", "round");
      svg.appendChild(node);
      pathNodes.push(node);
    }
    for (let i = 0; i < pathNodes.length; i++) {
      const node = pathNodes[i];
      if (i < frames.length && frames[i].alpha > 0.001) {
        node.setAttribute("d", strokePointsToPath(frames[i].points, frames[i].closed));
        node.setAttribute("opacity", frames[i].alpha.toFixed(3));
      } else {
        node.removeAttribute("d");
        node.setAttribute("opacity", "0");
      }
    }
  };

  const stop = () => {
    if (rafId) {
      cancelAnimationFrame(rafId);
      rafId = 0;
    }
    lastTs = 0;
  };

  const tick = (ts) => {
    rafId = 0;
    if (destroyed || (svg.ownerDocument && !svg.isConnected)) {
      stop();
      return;
    }
    const dt = lastTs ? Math.min(0.1, Math.max(0, (ts - lastTs) / 1000)) : 1 / 60;
    lastTs = ts;
    const settled = animation.step(dt);
    renderFrames(animation.frames());
    if (!settled) {
      rafId = requestAnimationFrame(tick);
    } else {
      lastTs = 0;
    }
  };

  renderFrames(animation.frames());
  svg.dataset.morphState = String(initialIcon);

  return {
    svg,
    getIcon: () => currentName,
    isAnimating: () => rafId !== 0,
    setEnabled(enabled) {
      enabledOverride = Boolean(enabled);
      if (!enabledOverride && rafId) {
        stop();
        animation.state.position = 1;
        animation.state.velocity = 0;
        renderFrames(animation.frames());
      }
    },
    setIcon(nextIcon, { instant = false } = {}) {
      if (destroyed) return;
      const nextPath = resolveIconPath(nextIcon);
      if (nextPath === currentPath) {
        currentName = nextIcon;
        svg.dataset.morphState = String(nextIcon);
        if (instant && rafId) {
          stop();
          animation.state.position = 1;
          animation.state.velocity = 0;
          renderFrames(animation.frames());
        }
        return;
      }
      currentName = nextIcon;
      currentPath = nextPath;
      svg.dataset.morphState = String(nextIcon);
      const snap = Boolean(instant) || isReduced() || typeof requestAnimationFrame !== "function";
      animation.retarget(nextPath, { reducedMotion: snap });
      renderFrames(animation.frames());
      if (snap) {
        stop();
      } else if (!rafId) {
        lastTs = 0;
        rafId = requestAnimationFrame(tick);
      }
    },
    destroy() {
      destroyed = true;
      stop();
    }
  };
}
