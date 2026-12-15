// Decoder assets, gzipped and embedded by build.mjs (esbuild's binary loader
// turns each import into a Uint8Array), so nothing is downloaded at run time.
// They are the native IMEs' resource set except word_model.bin (src/model.js).
import wasm from "../build/assets/misstype.wasm.gz";
import lexicon from "../build/assets/lexicon.tsv.gz";
import supplement from "../build/assets/local_phrases.tsv.gz";
import places from "../build/assets/place_names.tsv.gz";
import toneless from "../build/assets/toneless.tsv.gz";
import english from "../build/assets/english.tsv.gz";
import homophone from "../build/assets/homophone.bin.gz";
import { gunzip } from "./gunzip.js";

/**
 * The assets in the shape `MisstypeWasm.fromBytes` takes. With `wordModel`
 * bytes the engine is the native one with its model (homophone.bin goes
 * unused, as natively); without, the native one without a model.
 */
export async function loadAssets(wordModel = null) {
  const text = async (bytes) => new TextDecoder().decode(await gunzip(bytes));
  const [w, l, s, p, t, e, h] = await Promise.all([
    gunzip(wasm), text(lexicon), text(supplement), text(places), text(toneless), text(english), gunzip(homophone),
  ]);
  return { wasm: w, lexicon: l, supplement: s, places: p, toneless: t, english: e, homophone: h, wordModel };
}
