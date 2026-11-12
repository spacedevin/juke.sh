import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)))
const dist = path.join(root, "dist", "index.js")
const lib = path.join(root, "lib", "index.mjs")

fs.mkdirSync(path.dirname(lib), { recursive: true })
let js = fs.readFileSync(dist, "utf8")

if (!js.includes("export { xmur3")) {
  js += "\nexport { xmur3, getContrast, generateCardArt, preloadCardFonts, palettes, displayFonts, scriptFonts, codeFonts, infoFonts };\n"
}
fs.writeFileSync(dist, js)
fs.copyFileSync(dist, lib)
