import * as esbuild from 'esbuild'
import { mkdir, readFile, writeFile } from 'node:fs/promises'
import { execSync } from 'node:child_process'

const minify = process.env.NODE_ENV === 'production'

await mkdir('dist', { recursive: true })

console.log('Compiling vendor-entry.tish using Tish...')
execSync('tish build --target js src/vendor-entry.tish -o src/vendor-entry.js', { stdio: 'inherit' })

console.log('Prepending ESM import headers to src/vendor-entry.js...')
const header = `import * as THREE from 'three/webgpu';
import { OrbitControls } from 'three/examples/jsm/controls/OrbitControls.js';
import { mergeGeometries } from 'three/examples/jsm/utils/BufferGeometryUtils.js';
import * as Tone from 'tone';

globalThis.THREE = THREE;
globalThis.OrbitControls = OrbitControls;
globalThis.mergeGeometries = mergeGeometries;
globalThis.Tone = Tone;
`
const code = await readFile('src/vendor-entry.js', 'utf8')
await writeFile('src/vendor-entry.js', header + '\n' + code)

console.log('Bundling using esbuild...')
await esbuild.build({
  entryPoints: ['src/vendor-entry.js'],
  outfile: 'dist/vendor.js',
  bundle: true,
  format: 'iife',
  platform: 'browser',
  target: ['es2020'],
  sourcemap: !minify,
  minify,
  external: ['@spacedevin/juke-cards'],
})

console.log('built dist/vendor.js', minify ? '(minified)' : '')
