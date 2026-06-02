// Host boot loader bundled by Vite. Bootstraps WebGPU, instantiates the prebuilt
// gpu-featured tish wasm VM, and hands it an `env` object (the FFI surface); the engine
// itself is tish bytecode (gen/chunk.bin) run by the VM. WebGPU + DOM input are JS-only
// APIs, so they live here. Dev-only pixel-readback helpers are stripped from prod via
// `import.meta.env.DEV`.
//
// Phase 1: clear + draw a triangle to prove the VM → WGSL pipeline end to end.
import init, { start, tick_once } from '../vendor/tish_vm.js';
import wasmUrl from '../vendor/tish_vm_bg.wasm?url';
import chunkUrl from '../gen/chunk.bin?url';

import sceneCommonWGSL from './shaders/scene_common.wgsl?raw';
import solidWGSL from './shaders/solid.wgsl?raw';
import cardWGSL from './shaders/card.wgsl?raw';
import floorWGSL from './shaders/floor.wgsl?raw';
import trackerWGSL from './shaders/tracker.wgsl?raw';
import glassWGSL from './shaders/glass.wgsl?raw';
import categoryWGSL from './shaders/category.wgsl?raw';

const fail = (msg) => {
  const el = document.getElementById('err');
  if (el) { el.style.display = 'block'; el.textContent = String(msg); }
  console.error(msg);
};

function sizeCanvas(canvas) {
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  const cssW = canvas.clientWidth || window.innerWidth || 1280;
  const cssH = canvas.clientHeight || window.innerHeight || 720;
  const w = Math.max(1, Math.floor(cssW * dpr));
  const h = Math.max(1, Math.floor(cssH * dpr));
  if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
}

async function main() {
  const canvas = document.getElementById('gpu');
  sizeCanvas(canvas);
  new ResizeObserver(() => sizeCanvas(canvas)).observe(canvas);
  window.addEventListener('resize', () => sizeCanvas(canvas));

  // Input accumulator read (and reset) by the engine each frame via FFI.
  const input = {
    dragging: false, lookDx: 0, lookDy: 0, lightingDy: 0, wheel: 0,
    tapNx: 0, tapNy: 0, tapReady: false,
    longNx: 0, longNy: 0, longPressReady: false,
  };
  window.__input = input;
  let _dnX = 0, _dnY = 0, _dnT = 0, _moved = false;
  let _dragAxis = 'none'; // 'none' | 'h' | 'v'
  let _longTimer = null;
  const DRAG_THRESHOLD = 6, TAP_MAX_MS = 350, LONG_PRESS_MS = 500;
  const cancelLong = () => { if (_longTimer) { clearTimeout(_longTimer); _longTimer = null; } };
  canvas.addEventListener('pointerdown', (e) => {
    cancelLong();
    input.dragging = true; _moved = false; _dragAxis = 'none';
    _dnX = e.clientX; _dnY = e.clientY; _dnT = performance.now();
    try { canvas.setPointerCapture(e.pointerId); } catch (_) {}
    const r = canvas.getBoundingClientRect();
    const nx = ((e.clientX - r.left) / r.width) * 2 - 1;
    const ny = 1 - ((e.clientY - r.top) / r.height) * 2;
    _longTimer = setTimeout(() => {
      _longTimer = null;
      if (!_moved) { input.longNx = nx; input.longNy = ny; input.longPressReady = true; }
    }, LONG_PRESS_MS);
  });
  addEventListener('pointermove', (e) => {
    if (!input.dragging) return;
    const dx = e.clientX - _dnX, dy = e.clientY - _dnY;
    const dist = Math.hypot(dx, dy);
    if (dist > DRAG_THRESHOLD) { _moved = true; cancelLong(); }
    if (_moved && _dragAxis === 'none') {
      _dragAxis = Math.abs(e.movementX) >= Math.abs(e.movementY) ? 'h' : 'v';
    }
    if (_dragAxis === 'h' || _dragAxis === 'none') input.lookDx += e.movementX;
    if (_dragAxis === 'v' || _dragAxis === 'none') input.lightingDy += e.movementY;
  });
  const onPointerUp = (e) => {
    cancelLong();
    input.dragging = false;
    if (!_moved && (performance.now() - _dnT) < TAP_MAX_MS) {
      const r = canvas.getBoundingClientRect();
      input.tapNx = ((e.clientX - r.left) / r.width) * 2 - 1;
      input.tapNy = 1 - ((e.clientY - r.top) / r.height) * 2;
      input.tapReady = true;
    }
  };
  addEventListener('pointerup', onPointerUp);
  addEventListener('pointercancel', (e) => { cancelLong(); input.dragging = false; });
  canvas.addEventListener('wheel', (e) => { input.wheel += e.deltaY; e.preventDefault(); }, { passive: false });

  // Synthetic deck for the standalone dev app (cols × rows). Mirrors juke-scene layout.
  const CARD_W = 3.2, CARD_GAP = 0.3, ROW_SPACING = 1.4, CARD_RADIAL_OFFSET = 0.12;
  const CELL_W = 256, CELL_H = 100;
  const cols = 20, rows = 10;
  const radius = (cols * (CARD_W + CARD_GAP)) / (2 * Math.PI);
  const heightTotal = rows * ROW_SPACING + 4;
  const scene = { cols, rows, radius, heightTotal, halfH: heightTotal / 2, floorY: -heightTotal / 2 - 3 };
  // Mutable render mode the engine reads each frame (SPA owns this in production).
  const mode = { lighting: 0.5, zoom: 0, spin: 0, showCategories: true, zoomTight: 0.95, zoomFlat: 0 };

  if (!navigator.gpu) return fail('WebGPU not supported in this browser.');
  const adapter = await navigator.gpu.requestAdapter({ powerPreference: 'high-performance' });
  if (!adapter) return fail('No WebGPU adapter.');
  const device = await adapter.requestDevice();
  const context = canvas.getContext('webgpu');
  const format = navigator.gpu.getPreferredCanvasFormat();
  // COPY_SRC lets the dev readback helpers snapshot the swapchain deterministically.
  context.configure({
    device, format, alphaMode: 'opaque',
    usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.COPY_SRC,
  });

  window.__gpuError = null;
  device.addEventListener('uncapturederror', (e) => {
    window.__gpuError = String(e.error && e.error.message ? e.error.message : e.error);
    console.error('UNCAPTURED', e.error);
  });

  await init({ module_or_path: wasmUrl });
  const chunk = new Uint8Array(await (await fetch(chunkUrl)).arrayBuffer());

  // Build the card atlas in JS (Canvas 2D is JS-only). Raw RGBA via getImageData (synchronous)
  // then uploaded to the GPU via writeTexture — avoids the createImageBitmap async path.
  // Mirrors scene_data.rs: atlas is cols×CELL_W wide, rows×CELL_H tall.
  const atlasW = cols * CELL_W, atlasH = rows * CELL_H;
  const ac = new OffscreenCanvas(atlasW, atlasH);
  const ctx = ac.getContext('2d');
  // Synthetic cards: hue cycles around the drum, lightness alternates by row.
  for (let r = 0; r < rows; r++) {
    for (let c = 0; c < cols; c++) {
      const hue = Math.round((c / cols) * 360);
      const lum = r % 2 === 0 ? 28 : 20;
      ctx.fillStyle = `hsl(${hue},60%,${lum}%)`;
      ctx.fillRect(c * CELL_W, r * CELL_H, CELL_W, CELL_H);
      // thin bright inner border
      ctx.strokeStyle = `hsl(${hue},80%,55%)`;
      ctx.lineWidth = 2;
      ctx.strokeRect(c * CELL_W + 2, r * CELL_H + 2, CELL_W - 4, CELL_H - 4);
      // slot label (small, top-left)
      ctx.fillStyle = `hsl(${hue},90%,75%)`;
      ctx.font = `bold ${Math.round(CELL_H * 0.24)}px ui-monospace, monospace`;
      ctx.fillText(`${c}·${r}`, c * CELL_W + 8, r * CELL_H + CELL_H * 0.38);
    }
  }
  window.__bootStep = 4;
  // Use getImageData (synchronous) → writeTexture to avoid the createImageBitmap async path,
  // which can hang in some headless/preview environments.
  const atlasPixels = new Uint8Array(ctx.getImageData(0, 0, atlasW, atlasH).data.buffer);
  const atlasMeta = { w: atlasW, h: atlasH };

  // Category label atlas (stacked teal bars + white text), same as the SPA build.
  const CATS = ['extended play', 'varieties', 'your picks', 'favorites', 'soul', 'popular', 'hit tunes', 'jazz', 'country', 'rock & roll'];
  const CAT_W = 256, CAT_H = 64, CAT_N = CATS.length;
  const cc = new OffscreenCanvas(CAT_W, CAT_H * CAT_N);
  const cctx = cc.getContext('2d');
  cctx.fillStyle = '#006666'; cctx.fillRect(0, 0, CAT_W, CAT_H * CAT_N);
  cctx.fillStyle = '#ffffff'; cctx.font = "bold 28px 'Oswald', sans-serif";
  cctx.textAlign = 'center'; cctx.textBaseline = 'middle';
  for (let i = 0; i < CAT_N; i++) { cctx.fillText(CATS[i].toUpperCase(), CAT_W / 2, i * CAT_H + CAT_H / 2); }
  const catPixels = new Uint8Array(cctx.getImageData(0, 0, CAT_W, CAT_H * CAT_N).data.buffer);

  const shaders = { sceneCommon: sceneCommonWGSL, solid: solidWGSL, card: cardWGSL, floor: floorWGSL, tracker: trackerWGSL, glass: glassWGSL, category: categoryWGSL };
  const env = {
    device, queue: device.queue, context, format, canvas,
    shaders, input, scene, mode,
    atlasPixels, atlasMeta,
    catPixels, catMeta: { w: CAT_W, h: CAT_H * CAT_N }, catN: CAT_N,
    // Engine → SPA callbacks (in the dev app these log; Phase 6 wires them to Spotify).
    playTrack: (slotIndex) => console.log('[juke] play slot', slotIndex),
    queueTrack: (slotIndex) => console.log('[juke] queue slot', slotIndex),
    zerosF32: (n) => new Float32Array(n),
    zerosU16: (n) => new Uint16Array(n),
    makeF32: (a) => Float32Array.from(a),
    makeU16: (a) => Uint16Array.from(a),
    makeU32: (a) => Uint32Array.from(a),
  };
  window.__env = env;

  // Dev-only deterministic verification: single-frame driver + GPU pixel readback
  // (rAF is throttled in hidden/offscreen tabs). Folded out of production builds.
  if (import.meta.env.DEV) {
    window.__tick = (ts) => tick_once(typeof ts === 'number' ? ts : performance.now());
    const readPixelFromTex = async (tex, fx, fy) => {
      const x = Math.min(tex.width - 1, Math.max(0, Math.floor(fx * tex.width)));
      const y = Math.min(tex.height - 1, Math.max(0, Math.floor(fy * tex.height)));
      const buf = device.createBuffer({ size: 256, usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ });
      const enc = device.createCommandEncoder();
      enc.copyTextureToBuffer({ texture: tex, origin: { x, y, z: 0 } },
        { buffer: buf, bytesPerRow: 256 }, { width: 1, height: 1, depthOrArrayLayers: 1 });
      device.queue.submit([enc.finish()]);
      await buf.mapAsync(GPUMapMode.READ);
      const d = new Uint8Array(buf.getMappedRange().slice(0, 4));
      const out = format.startsWith('bgra') ? [d[2], d[1], d[0], d[3]] : [d[0], d[1], d[2], d[3]];
      buf.unmap(); buf.destroy();
      return out;
    };
    window.__readPixel = (fx = 0.5, fy = 0.5) => readPixelFromTex(context.getCurrentTexture(), fx, fy);
    window.__readPoints = async (ts, points) => {
      tick_once(ts);
      const tex = context.getCurrentTexture();
      const out = [];
      for (const p of points) out.push(await readPixelFromTex(tex, p[0], p[1]));
      return out;
    };
  }

  try {
    start(chunk, env);
  } catch (e) {
    fail('start() threw: ' + (e && e.message ? e.message : e));
  }
}
main().catch(fail);
