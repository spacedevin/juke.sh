// esbuild-based SPA bridge build — produces dist/vendor.js (IIFE setting window.__jukeBridge).
// Called by scripts/build-jukebox.mjs. Not used by the Vite dev app (which uses boot.js).
import * as esbuild from 'esbuild';
import { mkdir } from 'node:fs/promises';

const minify = process.env.NODE_ENV === 'production';

await mkdir('dist', { recursive: true });

await esbuild.build({
  entryPoints: ['src/boot-spa.js'],
  outfile: 'dist/vendor.js',
  bundle: true,
  format: 'iife',
  platform: 'browser',
  target: ['esnext'],   // WebGPU requires modern browsers; no downleveling
  sourcemap: !minify,
  minify,
  // WGSL shaders are imported as plain strings (text loader).
  loader: { '.wgsl': 'text' },
  // juke-cards is loaded by the SPA's boot.js via require() shim — keep external.
  // tish_vm_bg.wasm is loaded at runtime from /dist/ — not bundled.
  external: ['@spacedevin/juke-cards'],
  define: {
    // Suppress any process.env references in wasm-bindgen output.
    'process.env.NODE_ENV': JSON.stringify(minify ? 'production' : 'development'),
  },
});

console.log('built dist/vendor.js');
