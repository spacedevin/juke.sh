// SPA bridge entry point — esbuild-compatible (no Vite ?url / ?raw syntax).
// Exposes window.__jukeBridge.createJukeboxScene(container, options) → { dispose, mode }
// synchronously. WebGPU init runs async in the background so Jukebox.tish needs no change.
// Mirrors the Three.js bridge API (three-scene.js) exactly.

import init, { start } from '../vendor/tish_vm.js';

// WGSL shaders — esbuild text loader inlines these as string literals.
import sceneCommonWGSL from './shaders/scene_common.wgsl';
import solidWGSL from './shaders/solid.wgsl';
import cardWGSL from './shaders/card.wgsl';
import floorWGSL from './shaders/floor.wgsl';
import trackerWGSL from './shaders/tracker.wgsl';
import glassWGSL from './shaders/glass.wgsl';
import categoryWGSL from './shaders/category.wgsl';

// Assets loaded at runtime from known dist paths (copied there by build-jukebox.mjs).
const WASM_URL = '/dist/tish_vm_bg.wasm';
const CHUNK_URL = '/dist/chunk.bin';

// Layout + atlas constants (match renderer.rs / scene_data.rs).
const CARD_W = 3.2, CARD_GAP = 0.3, ROW_SPACING = 1.4, CELL_W = 256, CELL_H = 100;

function sizeCanvas(canvas) {
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  // getBoundingClientRect forces layout — clientWidth may be 0 right after append.
  const rect = canvas.parentElement?.getBoundingClientRect();
  const cssW = canvas.clientWidth || rect?.width || window.innerWidth || 1280;
  const cssH = canvas.clientHeight || rect?.height || window.innerHeight || 720;
  const w = Math.max(1, Math.floor(cssW * dpr));
  const h = Math.max(1, Math.floor(cssH * dpr));
  if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
}

// Compute column count matching three-scene.js / juke-scene computeCols.
function computeCols(trackCount, rows) {
  if (trackCount <= 0 || rows <= 0) return 20;
  return Math.max(4, Math.ceil(trackCount / rows));
}

// trackToCardSong — direct port of three-scene.js:681. Builds the song object
// generateCardArt expects, with grid code and title split across two lines.
const LETTERS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ'.split('');
function trackToCardSong(t, c, r) {
  const code = LETTERS[c % LETTERS.length] + (r + 1);
  if (t.titleA && t.titleB) {
    return { ...t, titleA: t.titleA, titleB: t.titleB, code };
  }
  const words = (t.name || '').split(/\s+/).filter(Boolean);
  const half = Math.ceil(words.length / 2);
  const titleA = words.length > 1 ? words.slice(0, half).join(' ') : (t.name || '');
  const titleB = words.length > 1 ? words.slice(half).join(' ') : (t.album || t.name || '');
  return { ...t, titleA, titleB, code };
}

// Build atlas canvas from tracks using juke-cards.generateCardArt (the real procedural
// art renderer — 47 background styles × decor × border × layout). Returns scene + raw
// RGBA bytes ready for writeTexture.
async function buildSceneAndAtlas(tracks, rows) {
  const cols = computeCols(tracks.length, rows);
  const radius = (cols * (CARD_W + CARD_GAP)) / (2 * Math.PI);
  // three-scene.js: HEIGHT_TOTAL = ROWS*ROW_SPACING + 4 — the drum body extends 2 units
  // above/below the card grid, so the gold rims sit clear of the top/bottom card rows.
  const heightTotal = rows * ROW_SPACING + 4;
  const scene = { cols, rows, radius, heightTotal, halfH: heightTotal / 2, floorY: -heightTotal / 2 - 3 };

  const atlasW = cols * CELL_W, atlasH = rows * CELL_H;
  const ac = new OffscreenCanvas(atlasW, atlasH);
  const ctx = ac.getContext('2d');
  // Dark base so empty slots fade to drum body color, not white.
  ctx.fillStyle = '#0a0508';
  ctx.fillRect(0, 0, atlasW, atlasH);

  // juke-cards exports generateCardArt + preloadCardFonts as named exports.
  // The SPA's /boot.js shims require('@spacedevin/juke-cards') → its module namespace.
  let generateCardArt = null, preloadCardFonts = null;
  try {
    const jc = require('@spacedevin/juke-cards');
    generateCardArt = jc.generateCardArt;
    preloadCardFonts = jc.preloadCardFonts;
  } catch (e) {
    console.warn('[juke-webgpu] juke-cards require failed:', e?.message ?? e);
  }
  if (!generateCardArt) {
    console.warn('[juke-webgpu] generateCardArt not available; using synthetic fallback');
  } else {
    // The SPA also preloads but a defensive await keeps card text correct on first paint.
    if (preloadCardFonts) { try { await preloadCardFonts(); } catch (_) {} }
  }

  let slotIdx = 0, drawnReal = 0, drawnFallback = 0;
  for (let r = 0; r < rows; r++) {
    for (let c = 0; c < cols; c++) {
      const track = tracks[slotIdx] ?? null;
      let ok = false;
      if (track && generateCardArt) {
        try {
          const song = trackToCardSong(track, c, r);
          const result = generateCardArt(song);
          // generateCardArt is synchronous in the compiled juke-cards (no top-level
          // await), but be defensive in case a future build switches it.
          const art = result?.then ? (await result)?.canvas : result?.canvas;
          if (art) {
            ctx.clearRect(c * CELL_W, r * CELL_H, CELL_W, CELL_H);
            ctx.drawImage(art, c * CELL_W, r * CELL_H);
            ok = true; drawnReal++;
          }
        } catch (e) {
          if (drawnFallback < 3) console.warn('[juke-webgpu] generateCardArt failed for slot', slotIdx, e?.message);
        }
      }
      if (!ok) {
        // Synthetic fallback so unmapped/extra slots still have visible cards.
        const hue = Math.round((c / cols) * 360);
        ctx.fillStyle = `hsl(${hue},60%,${r % 2 === 0 ? 28 : 20}%)`;
        ctx.fillRect(c * CELL_W, r * CELL_H, CELL_W, CELL_H);
        ctx.strokeStyle = `hsl(${hue},80%,55%)`; ctx.lineWidth = 2;
        ctx.strokeRect(c * CELL_W + 2, r * CELL_H + 2, CELL_W - 4, CELL_H - 4);
        if (track) {
          ctx.fillStyle = `hsl(${hue},90%,72%)`;
          ctx.font = `bold ${Math.round(CELL_H * 0.22)}px ui-monospace,monospace`;
          ctx.fillText((track.name ?? '').slice(0, 18), c * CELL_W + 6, r * CELL_H + CELL_H * 0.38);
        }
        drawnFallback++;
      }
      slotIdx++;
    }
  }
  console.log(`[juke-webgpu] atlas: ${drawnReal} cards via juke-cards, ${drawnFallback} synthetic fallback`);
  const atlasPixels = new Uint8Array(ctx.getImageData(0, 0, atlasW, atlasH).data.buffer);

  // Category label atlas — stacked teal bars with white text, one row per category.
  // Port of three-scene.js category canvas (CAT_W 256 × CAT_H 64, font bold 28px Oswald).
  const CATS = ['extended play', 'varieties', 'your picks', 'favorites', 'soul', 'popular', 'hit tunes', 'jazz', 'country', 'rock & roll'];
  const CAT_W = 256, CAT_H = 64, CAT_N = CATS.length;
  const cc = new OffscreenCanvas(CAT_W, CAT_H * CAT_N);
  const cctx = cc.getContext('2d');
  cctx.fillStyle = '#006666'; cctx.fillRect(0, 0, CAT_W, CAT_H * CAT_N);
  cctx.fillStyle = '#ffffff'; cctx.font = "bold 28px 'Oswald', sans-serif";
  cctx.textAlign = 'center'; cctx.textBaseline = 'middle';
  for (let i = 0; i < CAT_N; i++) {
    cctx.fillText(CATS[i].toUpperCase(), CAT_W / 2, i * CAT_H + CAT_H / 2);
  }
  const catPixels = new Uint8Array(cctx.getImageData(0, 0, CAT_W, CAT_H * CAT_N).data.buffer);

  return {
    scene, atlasPixels, atlasMeta: { w: atlasW, h: atlasH },
    catPixels, catMeta: { w: CAT_W, h: CAT_H * CAT_N }, catN: CAT_N,
  };
}

function wireInput(canvas, input) {
  let _dnX = 0, _dnY = 0, _dnT = 0, _moved = false, _dragAxis = 'none', _longTimer = null;
  const cancelLong = () => { if (_longTimer) { clearTimeout(_longTimer); _longTimer = null; } };
  canvas.addEventListener('pointerdown', (e) => {
    cancelLong(); input.dragging = true; _moved = false; _dragAxis = 'none';
    _dnX = e.clientX; _dnY = e.clientY; _dnT = performance.now();
    try { canvas.setPointerCapture(e.pointerId); } catch (_) {}
    const r = canvas.getBoundingClientRect();
    const nx = ((e.clientX - r.left) / r.width) * 2 - 1;
    const ny = 1 - ((e.clientY - r.top) / r.height) * 2;
    _longTimer = setTimeout(() => {
      _longTimer = null;
      if (!_moved) { input.longNx = nx; input.longNy = ny; input.longPressReady = true; }
    }, 500);
  });
  addEventListener('pointermove', (e) => {
    if (!input.dragging) return;
    if (Math.hypot(e.clientX - _dnX, e.clientY - _dnY) > 6) { _moved = true; cancelLong(); }
    if (_moved && _dragAxis === 'none') _dragAxis = Math.abs(e.movementX) >= Math.abs(e.movementY) ? 'h' : 'v';
    if (_dragAxis === 'h' || _dragAxis === 'none') input.lookDx += e.movementX;
    if (_dragAxis === 'v' || _dragAxis === 'none') input.lightingDy += e.movementY;
  });
  const onUp = (e) => {
    cancelLong(); input.dragging = false;
    if (!_moved && (performance.now() - _dnT) < 350) {
      const r = canvas.getBoundingClientRect();
      input.tapNx = ((e.clientX - r.left) / r.width) * 2 - 1;
      input.tapNy = 1 - ((e.clientY - r.top) / r.height) * 2;
      input.tapReady = true;
    }
  };
  addEventListener('pointerup', onUp);
  addEventListener('pointercancel', () => { cancelLong(); input.dragging = false; });
  // Wheel: scroll = zoom, ctrl+wheel = macOS trackpad pinch (browsers synthesise this).
  canvas.addEventListener('wheel', (e) => {
    e.preventDefault();
    // ctrlKey on a wheel event with no ctrl key actually held = pinch gesture from Mac trackpad.
    // Pinch in (deltaY > 0) → zoom out, pinch out (deltaY < 0) → zoom in (matches macOS convention).
    if (e.ctrlKey) {
      input.wheel += e.deltaY * 6;  // pinch deltas are tiny; scale up to match scroll feel
    } else {
      input.wheel += e.deltaY;
    }
  }, { passive: false });
  // Multi-touch pinch (iPads / touch laptops).
  const touches = new Map();
  let _pinchBase = null;
  canvas.addEventListener('touchstart', (e) => {
    for (const t of e.changedTouches) touches.set(t.identifier, { x: t.clientX, y: t.clientY });
    if (touches.size === 2) {
      const [a, b] = Array.from(touches.values());
      _pinchBase = Math.hypot(a.x - b.x, a.y - b.y);
    }
  });
  canvas.addEventListener('touchmove', (e) => {
    for (const t of e.changedTouches) {
      if (touches.has(t.identifier)) touches.set(t.identifier, { x: t.clientX, y: t.clientY });
    }
    if (touches.size === 2 && _pinchBase) {
      const [a, b] = Array.from(touches.values());
      const dist = Math.hypot(a.x - b.x, a.y - b.y);
      input.wheel += (_pinchBase - dist) * 1.5;
      _pinchBase = dist;
      e.preventDefault();
    }
  }, { passive: false });
  const endTouch = (e) => {
    for (const t of e.changedTouches) touches.delete(t.identifier);
    if (touches.size < 2) _pinchBase = null;
  };
  canvas.addEventListener('touchend', endTouch);
  canvas.addEventListener('touchcancel', endTouch);
}

// Synchronous — returns { dispose, mode } immediately; WebGPU init runs async in background.
// Jukebox.tish calls this synchronously so no await is needed there.
function showError(container, msg) {
  let el = container.querySelector('.juke-webgpu-error');
  if (!el) {
    el = document.createElement('div');
    el.className = 'juke-webgpu-error';
    el.style.cssText = 'position:absolute;inset:24px;color:#f88;font:13px ui-monospace,monospace;padding:16px;background:rgba(40,5,10,0.85);border:1px solid #f88;border-radius:8px;white-space:pre-wrap;z-index:5;pointer-events:none;overflow:auto;';
    container.appendChild(el);
  }
  el.textContent = '[juke-webgpu] ' + String(msg);
  console.error('[juke-webgpu]', msg);
}

function createJukeboxScene(container, options = {}) {
  console.log('[juke-webgpu] createJukeboxScene called', { tracks: options.tracks?.length, rows: options.rows, debug: options.debug });
  const tracks = options.tracks ?? [];
  const rows = Math.max(4, Math.min(options.rows ?? 10, 20));
  const mode = {
    lighting: options.lighting ?? 0.5,
    zoom: options.zoom ?? 0,
    spin: options.spin ?? 0,
    showCategories: options.showCategories !== false,
    zoomTight: options.zoomTight ?? 0.95,
    zoomFlat: options.zoomFlat ?? 0,
    audioEnabled: options.audioEnabled !== false,
    shuffle: options.shuffle !== false,
    debug: !!options.debug,
  };
  const env = { disposed: false };
  window.__jukeEnv = env; // debugging hook

  _init(container, options, tracks, rows, mode, env).catch((e) => {
    showError(container, e?.stack ?? e?.message ?? String(e));
    options.onPlaybackError?.(e?.message ?? String(e));
  });

  return {
    mode,
    dispose: () => {
      env.disposed = true;
      env.canvas?.remove();
      env.ro?.disconnect();
      container.querySelector('.juke-webgpu-error')?.remove();
    },
  };
}

async function _init(container, options, tracks, rows, mode, env) {
  console.log('[juke-webgpu] _init: navigator.gpu?', !!navigator.gpu);
  if (!navigator.gpu) throw new Error('WebGPU not supported. This browser/device has no navigator.gpu — Chrome/Edge 113+ or Safari 18+ required.');
  const adapter = await navigator.gpu.requestAdapter({ powerPreference: 'high-performance' });
  console.log('[juke-webgpu] _init: adapter?', !!adapter);
  if (!adapter) throw new Error('No WebGPU adapter found. WebGPU is enabled in the browser but the GPU driver did not return a working adapter.');
  const device = await adapter.requestDevice();
  console.log('[juke-webgpu] _init: device acquired');
  if (env.disposed) return;

  // #webgl-container in the SPA is already position:absolute filling the viewport, so
  // we just need width:100%/height:100% on the canvas — no position override on the parent.
  const canvas = document.createElement('canvas');
  canvas.style.cssText = 'width:100%;height:100%;display:block;touch-action:none;';
  container.appendChild(canvas);
  sizeCanvas(canvas);
  console.log('[juke-webgpu] _init: canvas appended', canvas.width, 'x', canvas.height);
  const ro = new ResizeObserver(() => sizeCanvas(canvas)); ro.observe(canvas);
  env.canvas = canvas; env.ro = ro;

  const context = canvas.getContext('webgpu');
  const format = navigator.gpu.getPreferredCanvasFormat();
  context.configure({ device, format, alphaMode: 'opaque', usage: GPUTextureUsage.RENDER_ATTACHMENT });
  device.addEventListener('uncapturederror', (e) => {
    const m = e.error?.message ?? String(e.error);
    console.error('[juke-webgpu] GPU:', m);
    showError(container, 'GPU validation: ' + m);
  });

  // Build card atlas (async because generateCardArt may await font loading).
  console.log('[juke-webgpu] _init: building atlas');
  const { scene, atlasPixels, atlasMeta, catPixels, catMeta, catN } = await buildSceneAndAtlas(tracks, rows);
  console.log('[juke-webgpu] _init: atlas built', atlasMeta);
  if (env.disposed) return;

  // Wire input.
  const input = { dragging: false, lookDx: 0, lookDy: 0, lightingDy: 0, wheel: 0,
                  tapNx: 0, tapNy: 0, tapReady: false, longNx: 0, longNy: 0, longPressReady: false };
  wireInput(canvas, input);

  // Play/queue via window.__jukeSpotify (same global the Three.js bridge uses).
  const sp = () => window.__jukeSpotify || {};
  const playTrack = (slotIndex) => {
    const track = tracks[slotIndex];
    if (!track || mode.debug) return;
    sp().play?.(track.uri, track.contextUri).catch((e) => options.onPlaybackError?.(e?.message ?? String(e)));
  };
  const queueTrack = (slotIndex) => {
    const track = tracks[slotIndex];
    if (!track || mode.debug) return;
    sp().addToQueue?.(track.uri).catch(() => {});
  };

  // Load wasm VM + bytecode.
  console.log('[juke-webgpu] _init: loading wasm runtime from', WASM_URL);
  try { await init({ module_or_path: WASM_URL }); }
  catch (e) { throw new Error('Failed to load wasm runtime at ' + WASM_URL + ': ' + (e?.message ?? e)); }
  console.log('[juke-webgpu] _init: wasm runtime loaded');
  if (env.disposed) return;
  let chunk;
  try {
    const r = await fetch(CHUNK_URL);
    if (!r.ok) throw new Error('HTTP ' + r.status + ' for ' + CHUNK_URL);
    chunk = new Uint8Array(await r.arrayBuffer());
  } catch (e) {
    throw new Error('Failed to fetch engine bytecode at ' + CHUNK_URL + ': ' + (e?.message ?? e));
  }
  console.log('[juke-webgpu] _init: chunk loaded', chunk.byteLength, 'bytes');
  if (env.disposed) return;

  Object.assign(env, {
    device, queue: device.queue, context, format, canvas,
    shaders: { sceneCommon: sceneCommonWGSL, solid: solidWGSL, card: cardWGSL,
               floor: floorWGSL, tracker: trackerWGSL, glass: glassWGSL, category: categoryWGSL },
    scene, atlasPixels, atlasMeta, catPixels, catMeta, catN, input, mode,
    playTrack, queueTrack,
    makeU32: (a) => Uint32Array.from(a),
    zerosF32: (n) => new Float32Array(n),
    zerosU16: (n) => new Uint16Array(n),
    makeF32: (a) => Float32Array.from(a),
    makeU16: (a) => Uint16Array.from(a),
  });
  console.log('[juke-webgpu] _init: starting engine VM');
  try { start(chunk, env); }
  catch (e) { throw new Error('Engine VM start() threw: ' + (e?.message ?? e)); }
  console.log('[juke-webgpu] _init: engine running');
}

window.__jukeBridge = { createJukeboxScene };
const __JUKE_WEBGPU_BUILD = 'v16-gold-metal-' + (new Date()).toISOString().slice(0, 16);
window.__jukeWebgpuBuild = __JUKE_WEBGPU_BUILD;
console.log('[juke-webgpu] vendor.js loaded — BUILD:', __JUKE_WEBGPU_BUILD);
