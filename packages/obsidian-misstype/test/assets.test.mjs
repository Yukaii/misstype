// The embedding pipeline end to end: build.mjs's gzipped assets, bundled with
// esbuild's binary loader as main.js is, decode and drive the real decoder;
// and the word model the settings download (src/model.js).
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { pathToFileURL } from "node:url";
import { build } from "esbuild";

const here = new URL("..", import.meta.url).pathname;
const built = existsSync(join(here, "build/assets/local_phrases.tsv.gz")) && existsSync(join(here, "build/model.json"));
const skip = !built && "run npm run build first";
const modelPath = join(here, "../../Resources/word_model.bin");
const haveModel = existsSync(modelPath) && readFileSync(modelPath).subarray(0, 4).toString("latin1") === "MSTL";

let dir, mod;
before(async () => {
  if (!built) return;
  dir = await mkdtemp(join(tmpdir(), "misstype-obsidian-"));
  const outfile = join(dir, "entry.mjs");
  await build({
    stdin: {
      contents: 'export { loadAssets } from "./src/assets.js"; export * from "./src/model.js"; export { default as MisstypeWasm } from "misstype-wasm";',
      resolveDir: here,
    },
    // `target` matters for the binary loader: without one esbuild assumes
    // esnext and emits a bare Uint8Array.fromBase64(...), which Node has no
    // implementation of. With a concrete target it emits a feature-detecting
    // helper that falls back to Buffer.from.
    bundle: true, format: "esm", platform: "node", target: "node22",
    loader: { ".gz": "binary" }, outfile, logLevel: "silent",
  });
  mod = await import(pathToFileURL(outfile).href);
});
after(async () => { if (dir) await rm(dir, { recursive: true, force: true }); });

const type = (ime, keys) => { for (const key of keys) ime.key(/[0-9]/.test(key) ? `Digit${key}` : `Key${key.toUpperCase()}`, key); };

test("embedded assets load into the decoder", { skip }, async () => {
  const assets = await mod.loadAssets();
  assert.ok(assets.lexicon.length > 1_000_000, "full lexicon, not the test fixture");
  assert.ok(assets.supplement.length > 10_000, "local_phrases.tsv is embedded");
  assert.ok(assets.places.length > 300_000, "place_names.tsv is embedded");
  const ime = await mod.MisstypeWasm.fromBytes(assets);
  assert.equal(ime.wordModelLoaded, false);
  type(ime, "su3cl3");
  assert.equal(ime.state().preedit, "你好");
  // Toneless and typo repair come from the embedded toneless table and homophone model.
  ime.reset();
  type(ime, "sucl");
  assert.equal(ime.state().candidates[0], "你好");
});

test("the model pin is the repository's word_model.bin", { skip: skip || (!haveModel && "Resources/word_model.bin is an LFS pointer") }, () => {
  const bytes = readFileSync(modelPath);
  assert.equal(mod.modelPin.size, bytes.length);
  assert.equal(mod.modelPin.sha256, createHash("sha256").update(bytes).digest("hex"));
  assert.match(mod.modelPin.url, /^https:\/\/.+\/word_model\.bin$/);
});

test("downloadModel verifies size and checksum", { skip }, async () => {
  const body = new TextEncoder().encode("MSTL not really a model");
  const pin = { url: "https://example.invalid/word_model.bin", size: body.length, sha256: createHash("sha256").update(body).digest("hex") };
  const fetchImpl = async () => new Response(body, { headers: { "content-length": String(body.length) } });
  const seen = [];
  const bytes = await mod.downloadModel({ pin, fetchImpl, onProgress: (loaded, total) => seen.push([loaded, total]) });
  assert.deepEqual(bytes, body);
  assert.deepEqual(seen.at(-1), [body.length, body.length]);
  // A different file under the same URL is refused.
  await assert.rejects(mod.downloadModel({ pin: { ...pin, sha256: "0".repeat(64) }, fetchImpl }), /checksum/);
  await assert.rejects(mod.downloadModel({ pin: { ...pin, size: 1 }, fetchImpl }), /expected 1/);
  // fetch failing (CORS, offline) falls back to the given request function.
  const failing = async () => { throw new TypeError("Failed to fetch"); };
  assert.deepEqual(await mod.downloadModel({ pin, fetchImpl: failing, fallback: async () => body.buffer }), body);
  await assert.rejects(mod.downloadModel({ pin, fetchImpl: async () => new Response("", { status: 404 }) }), /HTTP 404/);
});

test("with the word model the engine is the native one", { skip: skip || (!haveModel && "Resources/word_model.bin is an LFS pointer") }, async () => {
  const ime = await mod.MisstypeWasm.fromBytes(await mod.loadAssets(new Uint8Array(readFileSync(modelPath))));
  assert.equal(ime.wordModelLoaded, true);
  type(ime, "sucl");
  assert.equal(ime.state().candidates[0], "你好");
  ime.dispose();
});
