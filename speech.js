/* Pronunciation scoring that runs on the device. No audio leaves the browser.
   Sounds: mel cepstra aligned with DTW against the model recordings, judged against how far the other words are.
   Tone: pitch contour compared along the same alignment. */
(function (root) {
const SR = 16000, HOP = 160, WIN = 400, N = 512, NM = 26, NC = 13;
function resample(x, from) {
  if (from === SR) return Float32Array.from(x);
  const k = from / SR, n = Math.floor(x.length / k), y = new Float32Array(n), h = Math.max(1, k);
  for (let i = 0; i < n; i++) { const c = i * k, a = Math.max(0, Math.ceil(c - h)), b = Math.min(x.length - 1, Math.floor(c + h)); let s = 0, w = 0; for (let j = a; j <= b; j++) { const v = 1 - Math.abs(j - c) / (h + 1e-6); s += x[j] * v; w += v } y[i] = w ? s / w : 0 }
  return y;
}
const hann = Float32Array.from({ length: WIN }, (_, i) => .5 - .5 * Math.cos(2 * Math.PI * i / (WIN - 1)));
function fft(re, im) {
  for (let i = 1, j = 0; i < N; i++) { let b = N >> 1; for (; j & b; b >>= 1) j ^= b; j ^= b; if (i < j) { [re[i], re[j]] = [re[j], re[i]] } }
  for (let l = 2; l <= N; l <<= 1) { const a = -2 * Math.PI / l, h = l >> 1; for (let k = 0; k < h; k++) { const c = Math.cos(a * k), s = Math.sin(a * k); for (let i = k; i < N; i += l) { const r = re[i + h] * c - im[i + h] * s, q = re[i + h] * s + im[i + h] * c; re[i + h] = re[i] - r; im[i + h] = im[i] - q; re[i] += r; im[i] += q } } }
}
const mel = f => 2595 * Math.log10(1 + f / 700), imel = m => 700 * (10 ** (m / 2595) - 1), banks = {};
function bank(w) { return banks[w] || (banks[w] = (() => { const lo = mel(90), hi = mel(6800), p = Array.from({ length: NM + 2 }, (_, i) => Math.min(N / 2, imel(lo + (hi - lo) * i / (NM + 1)) * w * N / SR)); return Array.from({ length: NM }, (_, m) => { const r = []; for (let k = Math.ceil(p[m]); k <= p[m + 2] && k <= N / 2; k++) r.push([k, k <= p[m + 1] ? (k - p[m]) / (p[m + 1] - p[m] + 1e-6) : (p[m + 2] - k) / (p[m + 2] - p[m + 1] + 1e-6)]); return r }) })()) }
function trim(x) {
  const n = Math.floor(x.length / HOP), e = []; for (let i = 0; i < n; i++) { let s = 0; for (let j = 0; j < HOP; j++) s += x[i * HOP + j] ** 2; e.push(10 * Math.log10(s / HOP + 1e-9)) }
  const so = [...e].sort((a, b) => a - b), top = so[Math.floor(n * .97)] || -90, fl = so[Math.floor(n * .1)] || -90, th = Math.max(top - 32, Math.min(fl + 9, top - 12));
  let best = null, a = -1, gap = 0; const seg = [];
  for (let i = 0; i <= n; i++) { if (i < n && e[i] > th) { if (a < 0) a = i; gap = 0; } else if (a >= 0 && (++gap > 28 || i === n)) { seg.push([a, i - gap + 1]); a = -1; gap = 0 } }
  for (const s of seg) { let p = 0; for (let i = s[0]; i < s[1]; i++) p += Math.max(0, e[i] - th); if (!best || p > best[2]) best = [s[0], s[1], p] }
  if (!best || best[1] - best[0] < 12) return null;
  return { x: x.subarray(Math.max(0, best[0] - 3) * HOP, Math.min(n, best[1] + 4) * HOP), loud: top, snr: top - fl };
}
function spec(x) { const n = Math.max(0, Math.floor((x.length - WIN) / HOP) + 1), o = []; let pr = 0; const y = new Float32Array(x.length); for (let i = 0; i < x.length; i++) { y[i] = x[i] - .97 * pr; pr = x[i] } for (let i = 0; i < n; i++) { const re = new Float64Array(N), im = new Float64Array(N); for (let j = 0; j < WIN; j++) re[j] = y[i * HOP + j] * hann[j]; fft(re, im); const p = new Float32Array(N / 2 + 1); for (let k = 0; k <= N / 2; k++) p[k] = re[k] ** 2 + im[k] ** 2; o.push(p) } return o }
function ceps(sp, w, cmn) {
  const B = bank(w), C = sp.map(p => { const l = B.map(b => { let s = 1e-7; for (const [k, v] of b) s += p[k] * v; return Math.log(s) }); const c = new Float32Array(NC * 2); for (let q = 0; q < NC; q++) { let s = 0; for (let m = 0; m < NM; m++) s += l[m] * Math.cos(Math.PI * q * (m + .5) / NM); c[q] = s / NM * (q ? 1 + 6 * Math.sin(Math.PI * q / 22) : .55) } return c });
  const n = C.length, mu = new Float32Array(NC); for (const c of C) for (let q = 0; q < NC; q++) mu[q] += c[q] / n;
  for (const c of C) for (let q = 0; q < NC; q++) c[q] -= mu[q] * (q ? cmn : 1);
  for (let i = 0; i < n; i++) { const a = C[Math.max(0, i - 2)], b = C[Math.min(n - 1, i + 2)]; for (let q = 0; q < NC; q++) C[i][NC + q] = (b[q] - a[q]) * .7 }
  return C;
}
function pitch(x) {
  const n = Math.max(0, Math.floor((x.length - WIN) / HOP) + 1), f = []; const W = 640; let pk = 0; for (const v of x) pk = Math.max(pk, Math.abs(v));
  for (let i = 0; i < n; i++) { const s = Math.max(0, i * HOP + WIN / 2 - W / 2); let e = 0; for (let j = 0; j < W; j++) e += (x[s + j] || 0) ** 2; if (Math.sqrt(e / W) < pk * .045) { f.push(0); continue }
    const R = []; let b = 0, bl = 0; for (let l = 36; l <= 230; l++) { let c = 0, a = 0, d = 0; for (let j = 0; j < W - l; j += 2) { const u = x[s + j] || 0, v = x[s + j + l] || 0; c += u * v; a += u * u; d += v * v } const r = c / Math.sqrt(a * d + 1e-9); R[l] = r; if (r > b) { b = r; bl = l } }
    for (let l = 37; l < bl * .6; l++) if (R[l] > b * .9 && R[l] >= R[l - 1] && R[l] >= R[l + 1]) { bl = l; break }
    f.push(b > .55 ? 12 * Math.log2(SR / bl / 100) : 0) }
  const v = f.filter(Boolean).sort((a, b) => a - b), md = v[v.length >> 1];
  let g = f.map(q => !q ? 0 : q - md > 9 ? q - 12 : md - q > 9 ? q + 12 : q);
  return g.map((q, i) => { const w = g.slice(Math.max(0, i - 2), i + 3).filter(Boolean).sort((a, b) => a - b); return q && w.length > 2 ? w[w.length >> 1] : 0 });
}
function dtw(A, B, path) {
  const n = A.length, m = B.length, D = new Float32Array((n + 1) * (m + 1)).fill(1e9), P = path && new Uint8Array((n + 1) * (m + 1)), w = m + 1; D[0] = 0;
  const r = Math.max(14, Math.abs(n - m) + 10);
  for (let i = 1; i <= n; i++) { const c = i * m / n; for (let j = Math.max(1, Math.floor(c - r)); j <= Math.min(m, c + r); j++) { let s = 0; const a = A[i - 1], b = B[j - 1]; for (let q = 0; q < a.length; q++) { const d = a[q] - b[q]; s += d * d } s = Math.sqrt(s); const x = D[(i - 1) * w + j - 1] + 2 * s, y = D[(i - 1) * w + j] + 1.15 * s, z = D[i * w + j - 1] + 1.15 * s; let v = x, k = 0; if (y < v) { v = y; k = 1 } if (z < v) { v = z; k = 2 } D[i * w + j] = v; if (P) P[i * w + j] = k } }
  const out = { d: D[n * w + m] / (n + m) }; if (path) { out.p = []; let i = n, j = m; while (i > 0 && j > 0) { out.p.push([i - 1, j - 1]); const k = P[i * w + j]; if (k === 0) { i--; j-- } else if (k === 1) i--; else j-- } out.p.reverse() } return out;
}
const CMN = .6, WARPS = [.84, .92, 1, 1.08, 1.17];
function model(x, sr) { const t = trim(resample(x, sr)); if (!t) return null; return { c: ceps(spec(t.x), 1, CMN), f: pitch(t.x) } }
/* models: {word: [model, ...]}, others: words to compare with */
function raw(x, sr, word, models, others) {
  const t = trim(resample(x, sr)); if (!t) return { err: 'silent' }; if (t.loud < -58) return { err: 'quiet' };
  const sp = spec(t.x), M = models[word]; let b = null;
  for (const w of WARPS) { const c = ceps(sp, w, CMN); for (const m of M) { const d = dtw(c, m.c).d + Math.abs(w - 1) * .3; if (!b || d < b.d) b = { d, w, c, m } } }
  const ds = []; for (const o of others) if (o !== word) { let q = 1e9; for (const m of models[o]) q = Math.min(q, dtw(b.c, m.c).d); ds.push(q) }
  ds.sort((a, c) => a - c); const near = ds.slice(0, 5).reduce((a, c) => a + c, 0) / Math.min(5, ds.length), rank = ds.filter(q => q < b.d).length;
  const f = pitch(t.x); let tone = null;
  for (const m of M) { const p = dtw(b.c, m.c, 1).p, u = [], v = [], cv = new Map; for (const [i, j] of p) if (f[i] && m.f[j]) cv.set(j, [f[i], m.f[j], j]); for (const [a, c, j] of cv.values()) { u.push(a); v.push(c) }
    if (u.length < 8) continue; const n = u.length, mu = u.reduce((a, c) => a + c) / n, mv = v.reduce((a, c) => a + c) / n; let e = 0, uu = 0, vv = 0, uv = 0; for (let i = 0; i < n; i++) { const a = u[i] - mu, c = v[i] - mv; e += (a - c) ** 2; uu += a * a; vv += c * c; uv += a * c }
    const su = Math.sqrt(uu / n), sv = Math.sqrt(vv / n), rms = Math.sqrt(e / n), r = uv / Math.sqrt(uu * vv + 1e-6), flat = sv < 1.1, bad = flat ? su * .9 : (1 - r) * 1.6 + Math.max(0, rms - 1.5) * .35; if (!tone || bad < tone.bad) tone = { bad, r, rms, su, sv, u: u.map(a => a - mu), v: v.map(a => a - mv) } }
  return { d: b.d, near, rank, ratio: b.d / near, tone, f, warp: b.w, len: t.x.length / SR };
}
const SHAPES = [[0, 0, 0, 0, -.3], [-1, -1.6, -1, 1, 2.8], [1.5, -.8, -2.2, -1.4, .6], [2.6, 2.2, .6, -2, -4]];
/* one syllable: which of the four tones does the contour look like? margin < 0 means the wanted one fits best */
function tone1(f, want) {
  let v = f.filter(Boolean); if (v.length < 9) return null; v = v.slice(2, -2); const n = v.length, h = Array.from({ length: 20 }, (_, i) => { const x = i / 19 * (n - 1), a = x | 0; return v[a] + (v[Math.min(n - 1, a + 1)] - v[a]) * (x - a) }), m = h.reduce((a, c) => a + c) / 20;
  const d = SHAPES.map(s => { const c = h.map((_, i) => { const x = i / 19 * 4, a = Math.min(3, x | 0); return s[a] + (s[a + 1] - s[a]) * (x - a) }), q = c.reduce((a, b) => a + b) / 20; let best = 9; for (const g of [.7, 1, 1.35]) best = Math.min(best, Math.sqrt(h.reduce((a, b, i) => a + (b - m - g * (c[i] - q)) ** 2, 0) / 20) + Math.abs(g - 1) * .3); return best });
  d[3] -= .35; const o = d.filter((_, i) => i !== want); return { d, margin: d[want] - Math.min(...o), got: d.indexOf(Math.min(...d)) };
}
const sq = (x, mid, k) => 1 / (1 + Math.exp((x - mid) * k));
function score(x, sr, word, models, others, want) {
  const r = raw(x, sr, word, models, others); if (r.err) return r; const one = word.length === 1;
  const sound = 100 * (one ? sq(r.ratio, 1, 22) : sq(r.ratio, .95, 20)); let tone = null, got = null;
  if (one) { const t = tone1(r.f, want); if (t) { tone = 100 * sq(t.margin, .75, 2.1); got = t.got } } else if (r.tone) tone = 100 * sq(r.tone.bad, 1.65, 2);
  const c = v => v === null ? null : Math.round(Math.min(100, v * 1.04)), S = c(sound), T = c(tone);
  return { sound: S, tone: T, got, total: T === null ? S : S < 45 ? Math.round(S * .8 + T * .1) : Math.round(S * .6 + T * .4), curve: r.tone && [r.tone.v, r.tone.u], len: r.len };
}
const api = { score, model, raw, trim, resample, tone1, pitch, SR };
root.PandaSpeech = api; if (typeof module !== 'undefined') module.exports = api;
})(typeof window === 'undefined' ? globalThis : window);
