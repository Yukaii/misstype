// Builds the plugin into dist/ (main.js, manifest.json, styles.css: the three
// files Obsidian installs). The decoder assets are gzipped into build/assets/
// and embedded in main.js, so the plugin works offline with nothing to fetch.
// The one native resource not embedded is word_model.bin (56 MB): the user
// may download it from the settings. Its SHA-256 and size are pinned here
// into build/model.json, from Resources/word_model.bin or, in a checkout
// without Git LFS, from its LFS pointer (which records both).
//
//   node build.mjs                    assets from ../../site/public (script/build_site_assets.sh)
//   node build.mjs --assets <dir>     assets from another folder
//   node build.mjs --model-url <url>  where the settings download the model from
//   node build.mjs --vault <vault>    also copy dist/ into <vault>/.obsidian/plugins/misstype/
import { build } from "esbuild";
import { copyFile, mkdir, readFile, writeFile } from "node:fs/promises";
import { existsSync } from "node:fs";
import { gzipSync } from "node:zlib";
import { createHash } from "node:crypto";
import { join, resolve } from "node:path";

const here = new URL(".", import.meta.url).pathname;
const arg = (name) => {
  const i = process.argv.indexOf(name);
  return i > 0 ? process.argv[i + 1] : undefined;
};
const assetsDir = resolve(arg("--assets") ?? join(here, "../../site/public"));
const vault = arg("--vault");
const modelUrl = arg("--model-url") ?? "https://misstype.yukai.dev/word_model.bin";

// The native resource set (packages/misstype-wasm nativeAssets) minus the model.
const ASSETS = ["misstype.wasm", "lexicon.tsv", "local_phrases.tsv", "place_names.tsv", "toneless.tsv", "english.tsv", "homophone.bin"];
const missing = ASSETS.filter((name) => !existsSync(join(assetsDir, name)));
if (missing.length) {
  console.error(`Missing ${missing.join(", ")} in ${assetsDir}. Run script/build_site_assets.sh first.`);
  process.exit(1);
}
await mkdir(join(here, "build/assets"), { recursive: true });
for (const name of ASSETS) {
  await writeFile(join(here, "build/assets", `${name}.gz`), gzipSync(await readFile(join(assetsDir, name)), { level: 9 }));
}

/** { url, sha256, size } of Resources/word_model.bin, or null when there is none. */
async function modelPin() {
  const path = join(here, "../../Resources/word_model.bin");
  if (!existsSync(path)) return null;
  const bytes = await readFile(path);
  if (bytes.subarray(0, 4).toString("latin1") === "MSTL") {
    return { url: modelUrl, sha256: createHash("sha256").update(bytes).digest("hex"), size: bytes.length };
  }
  const pointer = bytes.toString("utf8");
  const oid = /^oid sha256:([0-9a-f]{64})$/m.exec(pointer)?.[1];
  const size = Number(/^size (\d+)$/m.exec(pointer)?.[1]);
  return oid && size ? { url: modelUrl, sha256: oid, size } : null;
}
const pin = await modelPin();
if (!pin) console.warn("warning: no Resources/word_model.bin to pin; the plugin will not offer the word model");
await writeFile(join(here, "build/model.json"), `${JSON.stringify(pin)}\n`);

const dist = join(here, "dist");
await mkdir(dist, { recursive: true });
await build({
  entryPoints: [join(here, "src/main.js")],
  bundle: true,
  format: "cjs",
  platform: "browser",
  target: "es2022",
  // Provided by Obsidian at run time.
  external: ["obsidian", "electron", "@codemirror/*", "@lezer/*"],
  loader: { ".gz": "binary" },
  // enable() reads import.meta.url only to find assets by URL; the plugin passes a loaded `ime` instead.
  logOverride: { "empty-import-meta": "silent" },
  outfile: join(dist, "main.js"),
  minify: true,
  legalComments: "eof",
  logLevel: "info",
});
await copyFile(join(here, "manifest.json"), join(dist, "manifest.json"));
await copyFile(join(here, "styles.css"), join(dist, "styles.css"));

if (vault) {
  const target = join(resolve(vault), ".obsidian/plugins/misstype");
  await mkdir(target, { recursive: true });
  for (const name of ["main.js", "manifest.json", "styles.css"]) await copyFile(join(dist, name), join(target, name));
  console.log(`Installed into ${target}; enable Misstype under Settings → Community plugins.`);
}
