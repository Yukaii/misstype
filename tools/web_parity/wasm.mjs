// Runs parity cases through misstype.wasm with the site's loader
// (packages/misstype-wasm) and prints one JSON record per case, as native.py.
// Usage: node tools/web_parity/wasm.mjs ASSET_DIR CASES.jsonl [--no-learning]
import { readFileSync } from "node:fs";
import { createInterface } from "node:readline";
import { createReadStream } from "node:fs";
import { MisstypeWasm } from "../../packages/misstype-wasm/src/index.js";

const [dir, casesPath, flag] = process.argv.slice(2);
const read = (name, binary = false) => {
  try { return binary ? new Uint8Array(readFileSync(`${dir}/${name}`)) : readFileSync(`${dir}/${name}`, "utf8"); }
  catch { return binary ? null : ""; }
};
const log = console.log;
console.log = () => {}; // the WASI shim prints fd writes
const ime = await MisstypeWasm.fromBytes({
  wasm: readFileSync(`${dir}/misstype.wasm`),
  lexicon: read("lexicon.tsv"),
  supplement: read("local_phrases.tsv"),
  places: read("place_names.tsv"),
  toneless: read("toneless.tsv"),
  english: read("english.tsv"),
  homophone: read("homophone.bin", true),
  wordModel: read("word_model.bin", true),
});
// The native engine's defaults, not the browser binding's UI defaults.
ime.setSetting("autoShowCandidates", 1);
ime.setSetting("returnConfirmsSelection", 0);
ime.setSetting("shiftTapLimitMs", 200);
if (flag === "--no-learning") ime.setSetting("userLearning", 0);
log(JSON.stringify({ word_model: ime.wordModelLoaded ? 1 : 0 }));
const ex = ime.exports;
for await (const line of createInterface({ input: createReadStream(casesPath) })) {
  if (!line) continue;
  const c = JSON.parse(line);
  const views = [], commits = [];
  for (const [code, text, mods] of c.keys) {
    ime.committed = null;
    ime.key(code, text, mods, 0, -1);
    commits.push(ime.committed ?? "");
    views.push(JSON.parse(ime._take(ex.misstype_session_view_json(ime.session)) || "{}"));
  }
  log(JSON.stringify({ id: c.id, views, commits }));
}
log(JSON.stringify({ memory_mb: Math.round(ime.memory.buffer.byteLength / 1048576) }));
