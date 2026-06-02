import { defineConfig } from 'vite';
import tish from './vite-plugin-tish.js';

// The drum engine is written in tish (src/main.tish + src/engine/*.tish), compiled to a
// bytecode chunk by the tish plugin, and run by the prebuilt gpu-featured wasm VM in
// vendor/. Vite bundles the boot loader + wasm-bindgen glue, inlines the WGSL shaders
// (?raw), and fingerprints the runtime wasm / bytecode chunk as content-hashed assets.
//
// This is the standalone dev/test app. Phase 6 adds a library build that re-exposes
// window.__jukeBridge.createJukeboxScene so the Lattish SPA can drop it in for vendor.js.
export default defineConfig({
  server: {
    host: true,
  },
  plugins: [tish()],
  build: {
    target: 'esnext', // modern WebGPU app; no syntax downleveling
    sourcemap: true,
  },
});
