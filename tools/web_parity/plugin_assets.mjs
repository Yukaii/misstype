// Writes the resources the Obsidian plugin decodes with into a folder, as
// wasm.mjs reads them: the assets embedded in its bundle (built by
// packages/obsidian-misstype/build.mjs, unpacked by src/assets.js) and the word
// model its settings download, checked against the plugin's pin.
// Usage: node tools/web_parity/plugin_assets.mjs OUT_DIR
import { createHash } from "node:crypto";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const plugin = new URL("../../packages/obsidian-misstype/", import.meta.url).pathname;
const { build } = await import(pathToFileURL(join(plugin, "node_modules/esbuild/lib/main.js")).href);
const out = process.argv[2];
const tmp = await mkdtemp(join(tmpdir(), "misstype-plugin-assets-"));
try {
  await build({
    stdin: { contents: 'export { loadAssets } from "./src/assets.js"; export { modelPin } from "./src/model.js";', resolveDir: plugin },
    bundle: true, format: "esm", platform: "node", target: "node22",
    loader: { ".gz": "binary" }, outfile: join(tmp, "entry.mjs"), logLevel: "silent",
  });
  const { loadAssets, modelPin } = await import(pathToFileURL(join(tmp, "entry.mjs")).href);
  const model = await readFile(join(plugin, "../../Resources/word_model.bin"));
  if (createHash("sha256").update(model).digest("hex") !== modelPin?.sha256) throw new Error("Resources/word_model.bin is not the model the plugin pins");
  const a = await loadAssets(model);
  const files = {
    "misstype.wasm": a.wasm, "lexicon.tsv": a.lexicon, "local_phrases.tsv": a.supplement, "place_names.tsv": a.places,
    "toneless.tsv": a.toneless, "english.tsv": a.english, "homophone.bin": a.homophone, "word_model.bin": a.wordModel,
  };
  for (const [name, data] of Object.entries(files)) await writeFile(join(out, name), data);
} finally {
  await rm(tmp, { recursive: true, force: true });
}
