#!/usr/bin/env node
import { cp, mkdir, writeFile, readFile } from "node:fs/promises"
import { spawnSync } from "node:child_process"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { loadRepoEnv, resolveSpotifyClientId } from "./load-env.mjs"

const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)))
const jukebox = path.join(root, "packages/jukebox")
const dist = path.join(jukebox, "public/dist")
import { existsSync } from "node:fs"

// Prefer the cargo build (~/.cargo/bin/tish) over the npm package since the cargo
// build is always the latest dev version and supports all targets including bytecode.
// Fall back to npm local (node_modules/.bin/tish) only if cargo isn't installed.
const tish = (() => {
  if (process.env.TISH) return process.env.TISH
  const cargo = path.join(process.env.HOME, ".cargo", "bin", "tish")
  if (existsSync(cargo)) return cargo
  const local = path.join(root, "node_modules", ".bin", "tish")
  if (existsSync(local)) return local
  return "tish"  // rely on PATH
})()

function run(cmd, args, cwd, extraEnv = {}) {
  const r = spawnSync(cmd, args, {
    cwd, stdio: "inherit",
    env: { ...process.env, TISHLANG_WORKSPACE: path.join(root, "../tish/tish"), ...extraEnv }
  })
  if (r.status !== 0) process.exit(r.status ?? 1)
}

await mkdir(dist, { recursive: true })

// 1. Shared packages.
run("npm", ["run", "build", "--workspace=@spacedevin/juke-cards"], root)
await cp(path.join(root, "packages/juke-cards/dist/index.js"), path.join(dist, "juke-cards.js"))

// 2. Three.js scene bridge (WebGPU renderer via three/webgpu).
run("npm", ["run", "build", "--workspace=@spacedevin/juke-bridges"], root)
await cp(path.join(root, "packages/bridges/dist/vendor.js"), path.join(dist, "vendor.js"))

// 3. Lattish SPA.
run(tish, ["build", "--target", "js", "src/main.tish", "-o", "public/dist/jukebox.js"], jukebox)

// 3.5. Compile public Tish files.
console.log("Compiling public/boot.tish and public/prefs-bridge.tish...")
run(tish, ["build", "--target", "js", "public/boot.tish", "-o", "public/boot.js"], jukebox)
run(tish, ["build", "--target", "js", "public/prefs-bridge.tish", "-o", "public/prefs-bridge.js"], jukebox)

// Prepend ESM import header to public/boot.js
const bootJsPath = path.join(jukebox, "public/boot.js")
const bootCode = await readFile(bootJsPath, "utf8")
await writeFile(bootJsPath, "import * as jukeCards from \"/dist/juke-cards.js\";\n" + bootCode)

// 4. Spotify config.
const clientId = resolveSpotifyClientId(loadRepoEnv(root))
const configJs =
  "window.__JUKE_CONFIG=window.__JUKE_CONFIG||{};\n" +
  `window.__JUKE_CONFIG.spotifyClientId=${JSON.stringify(clientId)};\n`
await writeFile(path.join(dist, "config.js"), configJs)

console.log("jukebox build complete (Three.js WebGPU renderer)")
if (clientId) {
  console.log("Spotify Client ID loaded from env → public/dist/config.js")
}
