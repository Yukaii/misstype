// One-shot WASI C ABI smoke test. Linear memory is a high-water allocation,
// independent of the host's file buffers and resident process footprint.
import { readFileSync } from "node:fs";
import { WASI } from "node:wasi";
import assert from "node:assert/strict";

const wasi = new WASI({ version: "preview1" });
const wasm = readFileSync("core-zig/zig-out/wasm/misstype.wasm");
const { instance } = await WebAssembly.instantiate(wasm, wasi.getImportObject());
wasi.start(instance);
const api = instance.exports;
const dir = "dist/MisstypeIME.app/Contents/Resources/";
function copy(data) {
  const p = api.misstype_alloc(data.length + 1);
  assert.ok(p);
  const dest = new Uint8Array(api.memory.buffer, p, data.length + 1);
  dest.set(data);
  dest[data.length] = 0;
  return p;
}
const lex = Buffer.concat(["lexicon.tsv", "local_phrases.tsv", "place_names.tsv"]
  .map(name => readFileSync(dir + name)));
const tones = readFileSync(dir + "toneless.tsv");
const l = copy(lex);
const t = copy(tones);
const engine = api.misstype_engine_new_from_data(l, lex.length, t, tones.length);
assert.ok(engine);
api.misstype_free(l);
api.misstype_free(t);
console.log("lexicon", api.memory.buffer.byteLength);
const model = readFileSync("Resources/word_model.bin");
const m = copy(model);
console.log("upload", api.memory.buffer.byteLength);
assert.equal(api.misstype_engine_load_word_model(engine, m, model.length, 0.5), 1);
api.misstype_free(m);
console.log("loaded", api.memory.buffer.byteLength);

const session = api.misstype_session_new(engine);
assert.ok(session);
const event = copy(Buffer.alloc(52));
for (const [i, key] of Array.from("su3cl3").entries()) {
  const k = copy(Buffer.from(key));
  const view = new DataView(api.memory.buffer);
  view.setUint32(event + 4, k, true);
  view.setUint32(event + 8, k, true);
  view.setInt32(event + 20, -1, true);
  view.setFloat64(event + 24, 1 + i / 5, true);
  api.misstype_session_handle_into(session, event, event + 32);
  api.misstype_free(k);
}
const p = api.misstype_session_view_json(session);
assert.ok(p);
const bytes = new Uint8Array(api.memory.buffer);
const state = JSON.parse(new TextDecoder().decode(bytes.subarray(p, bytes.indexOf(0, p))));
assert.equal(state.preedit, "你好");
console.log("typed", api.memory.buffer.byteLength);
api.misstype_string_free(p);
api.misstype_free(event);
api.misstype_session_free(session);
api.misstype_engine_free(engine);
