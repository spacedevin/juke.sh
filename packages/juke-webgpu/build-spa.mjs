// esbuild-based SPA bridge build — produces dist/vendor.js (IIFE setting window.__jukeBridge).
// Called by scripts/build-jukebox.mjs. Not used by the Vite dev app (which uses boot.js).
import * as esbuild from 'esbuild';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { execSync } from 'node:child_process';

const minify = process.env.NODE_ENV === 'production';

await mkdir('dist', { recursive: true });

console.log('Compiling boot-spa.tish using Tish...');
execSync('tish build --target js src/boot-spa.tish -o src/boot-spa.js', { stdio: 'inherit' });

console.log('Prepending ESM import headers to src/boot-spa.js...');
const header = `import init, { start } from '../vendor/tish_vm.js';
import sceneCommonWGSL from './shaders/scene_common.wgsl';
import solidWGSL from './shaders/solid.wgsl';
import cardWGSL from './shaders/card.wgsl';
import floorWGSL from './shaders/floor.wgsl';
import trackerWGSL from './shaders/tracker.wgsl';
import glassWGSL from './shaders/glass.wgsl';
import categoryWGSL from './shaders/category.wgsl';

const tish_vm = { init, start };
const shaders = {
  sceneCommon: sceneCommonWGSL,
  solid: solidWGSL,
  card: cardWGSL,
  floor: floorWGSL,
  tracker: trackerWGSL,
  glass: glassWGSL,
  category: categoryWGSL
};
`
const code = await readFile('src/boot-spa.js', 'utf8');
await writeFile('src/boot-spa.js', header + '\n' + code);

console.log('Bundling using esbuild...');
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
