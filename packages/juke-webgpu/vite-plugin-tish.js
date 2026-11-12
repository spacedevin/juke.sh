// Compiles the tish engine (src/main.tish + imports) to a raw bytecode chunk via the
// tish CLI, so boot.js can `import '../gen/chunk.bin?url'` and Vite fingerprints it.
// In dev it watches src/**/*.tish and full-reloads on change (the wasm VM holds all
// engine state, so there is nothing to hot-swap — a fresh chunk needs a fresh VM).
import { execFileSync } from 'node:child_process';
import { mkdirSync, existsSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const ROOT = path.dirname(fileURLToPath(import.meta.url));

let TISH = process.env.TISH;
if (!TISH) {
  const localNpm = path.join(ROOT, 'node_modules/.bin/tish');
  const localCargo = path.join(process.env.HOME, '.cargo/bin/tish');
  if (existsSync(localNpm)) {
    TISH = localNpm;
  } else if (existsSync(localCargo)) {
    TISH = localCargo;
  } else {
    TISH = 'tish';
  }
}

const WORKSPACE = process.env.TISHLANG_WORKSPACE || path.join(process.env.HOME, 'Projects/tish/tish');
const ENTRY = path.join(ROOT, 'src/main.tish');
const OUT = path.join(ROOT, 'gen/chunk.bin');

import { readFileSync, writeFileSync } from 'node:fs';

function compile() {
  mkdirSync(path.dirname(OUT), { recursive: true });
  console.log('[vite-plugin-tish] Compiling main.tish to bytecode...');
  execFileSync(TISH, ['build', ENTRY, '--target', 'bytecode', '-o', OUT], {
    stdio: 'inherit',
    env: { ...process.env, TISHLANG_WORKSPACE: WORKSPACE },
  });

  const bootTish = path.join(ROOT, 'src/boot.tish');
  const bootJs = path.join(ROOT, 'src/boot.js');
  console.log('[vite-plugin-tish] Compiling boot.tish to js...');
  execFileSync(TISH, ['build', '--target', 'js', bootTish, '-o', bootJs], {
    stdio: 'inherit',
    env: { ...process.env, TISHLANG_WORKSPACE: WORKSPACE },
  });

  console.log('[vite-plugin-tish] Prepending ESM headers to boot.js...');
  const header = `import init, { start, tick_once } from '../vendor/tish_vm.js';
import wasmUrl from '../vendor/tish_vm_bg.wasm?url';
import chunkUrl from '../gen/chunk.bin?url';
import sceneCommonWGSL from './shaders/scene_common.wgsl?raw';
import solidWGSL from './shaders/solid.wgsl?raw';
import cardWGSL from './shaders/card.wgsl?raw';
import floorWGSL from './shaders/floor.wgsl?raw';
import trackerWGSL from './shaders/tracker.wgsl?raw';
import glassWGSL from './shaders/glass.wgsl?raw';
import categoryWGSL from './shaders/category.wgsl?raw';

const tish_vm = { init, start, tick_once };
const shaders = {
  sceneCommon: sceneCommonWGSL,
  solid: solidWGSL,
  card: cardWGSL,
  floor: floorWGSL,
  tracker: trackerWGSL,
  glass: glassWGSL,
  category: categoryWGSL
};
`;
  const code = readFileSync(bootJs, 'utf8');
  writeFileSync(bootJs, header + '\n' + code);
}

export default function tishPlugin() {
  return {
    name: 'vite-plugin-tish',
    enforce: 'pre',

    // Runs before the module graph is built for both `vite` (dev) and `vite build`,
    // so gen/chunk.bin exists before boot.js's `?url` import is resolved.
    buildStart() {
      compile();
    },

    configureServer(server) {
      server.watcher.add(path.join(ROOT, 'src/**/*.tish'));
    },

    handleHotUpdate(ctx) {
      if (!ctx.file.endsWith('.tish')) return;
      compile();
      ctx.server.ws.send({ type: 'full-reload' });
      return []; // handled — suppress Vite's default HMR for .tish
    },
  };
}
