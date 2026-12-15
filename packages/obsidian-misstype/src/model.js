// The word model (word_model.bin, 56 MB: word model + neural reranker) is
// the one native resource main.js does not embed. The user may download it
// from the settings; it is kept next to main.js in the plugin folder. build.mjs
// pins the SHA-256 and size of the repository's model into build/model.json,
// and only bytes with that hash are ever written or loaded. Without the file
// the engine uses the embedded homophone.bin, as the native engine does.
import pinned from "../build/model.json";

export const MODEL_FILE = "word_model.bin";

/** { url, sha256, size } of the model this build expects, or null. */
export const modelPin = pinned;

export async function sha256Hex(bytes) {
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

/**
 * Downloads and verifies the model. `onProgress(loaded, total)` follows the
 * download when `fetch` can stream it; when `fetch` fails (a WebView that
 * refuses the request), `fallback(url)` (Obsidian's `requestUrl`, which
 * bypasses CORS) is tried before giving up. Resolves to the verified bytes;
 * rejects on a network error or a hash mismatch.
 */
export async function downloadModel({ pin = modelPin, onProgress = null, fetchImpl = globalThis.fetch, fallback = null } = {}) {
  if (!pin) throw new Error("this build of the plugin pins no word model");
  let bytes;
  try {
    const response = await fetchImpl(pin.url);
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    bytes = await readWithProgress(response, pin.size, onProgress);
  } catch (error) {
    if (!fallback) throw error;
    bytes = new Uint8Array(await fallback(pin.url));
  }
  if (bytes.length !== pin.size) throw new Error(`word model is ${bytes.length} bytes, expected ${pin.size}`);
  const sha256 = await sha256Hex(bytes);
  if (sha256 !== pin.sha256) throw new Error(`word model checksum ${sha256.slice(0, 12)}… does not match ${pin.sha256.slice(0, 12)}…`);
  return bytes;
}

async function readWithProgress(response, expected, onProgress) {
  if (!onProgress || !response.body) return new Uint8Array(await response.arrayBuffer());
  const total = Number(response.headers.get("content-length")) || expected;
  const reader = response.body.getReader();
  const chunks = [];
  let loaded = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    chunks.push(value);
    loaded += value.length;
    onProgress(loaded, total);
  }
  const out = new Uint8Array(loaded);
  let at = 0;
  for (const chunk of chunks) { out.set(chunk, at); at += chunk.length; }
  return out;
}
