//! Lexicon trie and decoder: port of LexiconDecoder
//! (Sources/MisstypeCore/Lexicon.swift). Output must match Swift bit for
//! bit (core-zig/bench/compare.sh, tests/replay).
//!
//! Every decode function allocates its results in the caller's `arena`.
//! Not ported: the dev-only bigram overlay (MISSTYPE_BIGRAM).

const std = @import("std");
const builtin = @import("builtin");
const fmath = @import("fmath.zig");
const keyboard = @import("keyboard.zig");
const unicode = @import("unicode.zig");
const candidate_mod = @import("candidate.zig");
const composition_mod = @import("composition.zig");
const user_lexicon = @import("user_lexicon.zig");
const channel_mod = @import("channel.zig");
const homophone = @import("homophone.zig");
const trigram_lm = @import("trigram_lm.zig");
const neural_lm = @import("neural_lm.zig");
const electra_rerank = @import("electra_rerank.zig");
const syl_enc_mod = @import("syl_enc.zig");
const rerank26_mod = @import("rerank26.zig");
const word_model = @import("word_model.zig");
const storage = @import("storage.zig");
const Syllable = keyboard.Syllable;
const Candidate = candidate_mod.Candidate;
const Span = candidate_mod.Span;
const Range = candidate_mod.Range;
const Split = candidate_mod.Split;
const UserLexicon = user_lexicon.UserLexicon;
const Segment = composition_mod.Segment;
const Allocator = std.mem.Allocator;

pub const Entry = struct {
    text: []const u8,
    score: f64,
    /// Word-model target ID of `text`, resolved when a model is loaded
    /// (`no_lm_id` = not resolved: looked up on use).
    lm: u32 = no_lm_id,
    is_user: bool = false,

    pub const no_lm_id = std.math.maxInt(u32);

    /// Best score first, text ascending (UTF-8 bytes) on ties, as in Swift.
    fn better(_: void, a: Entry, b: Entry) bool {
        return if (a.score == b.score) unicode.lessThan(a.text, b.text) else a.score > b.score;
    }
};

const UserNode = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// Single-syllable nodes only: entries rescored for toneless input
    /// (null = same as `entries`).
    toneless_entries: ?std.ArrayList(Entry) = null,
};

const EntrySlice = union(enum) {
    base: struct { start: u32, end: u32 },
    toneless: struct { start: u32, end: u32 },
    user: []const Entry,

    inline fn len(self: EntrySlice) usize {
        return switch (self) {
            .base => |r| r.end - r.start,
            .toneless => |r| r.end - r.start,
            .user => |u| u.len,
        };
    }

    inline fn get(self: EntrySlice, lex: *const Lexicon, i: usize) Entry {
        return switch (self) {
            .base => |r| blk: {
                const idx = r.start + @as(u32, @intCast(i));
                break :blk .{
                    .text = lex.baseEntryText(idx),
                    .score = lex.entry_score[idx],
                    .lm = if (lex.entry_lm) |lms| lms[idx] else Entry.no_lm_id,
                    .is_user = false,
                };
            },
            .toneless => |r| blk: {
                const j = r.start + @as(u32, @intCast(i));
                const idx = lex.toneless_entry[j];
                break :blk .{
                    .text = lex.baseEntryText(idx),
                    .score = lex.toneless_score[j],
                    .lm = if (lex.entry_lm) |lms| lms[idx] else Entry.no_lm_id,
                    .is_user = false,
                };
            },
            .user => |u| u[i],
        };
    }
};

const no_node = std.math.maxInt(u32);

pub const ReadingId = u32;

/// One reading a syllable may stand for: its cost, repairs counted, and
/// whether it may only appear inside a multi-syllable word.
pub const Option = struct {
    reading: ReadingId,
    cost: f64,
    correction: i32,
    word_only: bool = false,
    /// A repair of a syllable that already reads as typed (a phonetic
    /// confusion or learned slip on ㄧㄠ). It may never land on a user
    /// dictionary word, whose weight would outrank the exact input.
    on_valid: bool = false,
};

pub const WordOption = struct {
    text: []const u8,
    score: f64,
    /// Some reading of it needs no repair and matches every typed tone (only
    /// set when the span has a typed tone).
    as_typed: bool = false,
};

pub const beam_width = 16;
/// Decode-time entries per node for multi-syllable input.
const decode_entries_per_node = 4;
/// Decode-time entries per node for clean toned single syllables when a word
/// model is active (toneless already fans across ~4 tone variants x 4 = ~16;
/// toned has 1 reading, so 4 starved single-char homophone recall).
const decode_clean_single_cap = 12;
const max_word_syllables = 8;
const max_states = 32;
/// Longest symbol-only run that can form one syllable.
const max_syllable_keys = 4;

/// A user dictionary word (see user_dictionary.zig).
pub const UserWord = struct { reading: []const u8, text: []const u8, weight: f64 };

pub const Lexicon = struct {
    arena: std.heap.ArenaAllocator,
    /// User dictionary texts and overlay nodes; reset by every
    /// `applyUserDictionary`.
    user_arena: std.heap.ArenaAllocator,
    /// Built-in trie in BFS node order (node 0 is the root; depth-1 nodes
    /// are 1..root_degree). Every node `u` owns consecutive children
    /// `child_start[u]..child_start[u + 1]` whose incoming reading IDs
    /// (`node_reading`) are sorted ascending, and consecutive entries
    /// `entry_start[u]..entry_start[u + 1]`.
    base_node_count: u32 = 0,
    root_degree: u32 = 0,
    child_start: []u32 = &.{},
    node_reading: []u16 = &.{},
    /// O(1) depth-1 child lookup for base readings (`no_node` if absent).
    root_child: []u32 = &.{},
    entry_start: []u32 = &.{},
    entry_score: []f64 = &.{},
    /// Byte offsets into `text_buf`; entry `i`'s text is
    /// `text_buf[entry_text_off[i]..entry_text_off[i + 1]]`.
    entry_text_off: []u32 = &.{},
    text_buf: []u8 = &.{},
    /// Word-model target IDs for base entries, lazily allocated when a
    /// word model is installed (`resolveModelIds`).
    entry_lm: ?[]u32 = null,
    /// Toneless single-syllable overrides for depth-1 nodes `1..root_degree`:
    /// node `u` owns `toneless_start[u - 1]..toneless_start[u]` (empty = use
    /// base entries). Each override references its base entry index for text
    /// and `entry_lm`.
    toneless_start: []u32 = &.{},
    toneless_score: []f64 = &.{},
    toneless_entry: []u32 = &.{},
    reading_ids: std.StringHashMapUnmanaged(ReadingId) = .empty,
    reading_names: std.ArrayList([]const u8) = .empty,
    /// Toneless form -> every toned reading with that base.
    toneless: std.StringHashMapUnmanaged(std.ArrayList(ReadingId)) = .empty,
    /// Every leading part of a toneless form (ㄍ, ㄍㄨ, ㄍㄨㄛ): keys that
    /// can still grow into a syllable.
    reading_prefixes: std.StringHashMapUnmanaged(void) = .empty,
    entry_count: usize = 0,
    unattested: std.AutoHashMapUnmanaged(ReadingId, void) = .empty,
    /// Cost per dictionary word on a path (LexiconLoader sets 0.5).
    word_penalty: f64 = 0,
    /// Optional per-user substitution costs (null = byte-identical decode).
    channel: ?*const channel_mod.ChannelModel = null,
    /// Added to every generic edit-repair cost (RepairStrength.costOffset).
    repair_cost_offset: f64 = 0,
    /// Repairs also run on syllables that already spell a valid reading.
    repair_valid_readings: bool = false,
    /// Reading options kept per syllable. Repairs of one class tie on cost
    /// and break ties by reading name, so 16 cuts ㄉㄧ (a neighbor of
    /// ㄅㄧ) after ㄅㄨ, ㄆㄧ, ㄇㄧ…; the recovery lane keeps more.
    max_alternatives: usize = beam_width,
    /// Optional homophone word-bigram table (null = byte-identical decode).
    homophone: ?homophone.Table = null,
    word_model: ?word_model.Table = null,
    word_model_weight: f64 = 0,
    /// ln P(w | h) memo for `word_model` (mutable behind the const decode
    /// paths; the engine is single-threaded).
    word_model_cache: ?*word_model.LogCache = null,
    /// The bytes behind an adopted `word_model` (`adoptWordModel`), freed
    /// with the lexicon; null when the model lives in `arena`.
    word_model_owned: ?[]u8 = null,
    /// The file mapping behind an adopted `word_model`
    /// (`adoptMappedWordModel`), unmapped with the lexicon.
    word_model_mapped: ?storage.Mapped = null,
    /// Optional separate MSTL trigram reranker (null = use `word_model`'s
    /// embedded trigrams when `word_model` is `.trigram`, else no trigram rerank).
    rerank_model: ?trigram_lm.Table = null,
    rerank_model_owned: ?[]u8 = null,
    rerank_model_mapped: ?storage.Mapped = null,
    /// Weight of the `ln P(</s> | w_{k-1}, w_k)` right-boundary term in
    /// trigram reranking (`0` in unit tests; `capi`/`dev` set `0.35` when a
    /// word model loads). Score-preserving lift keeps the top run score
    /// invariant so mixed Chinese/English splitting is unaffected.
    rerank_eos_weight: f64 = 0,
    /// Optional separate trigram reranker weight (`0` = use `word_model_weight`).
    /// When larger than `word_model_weight`, score-preserving lift keeps the top
    /// run score on the lattice scale so mixed Chinese/English splitting stays invariant.
    rerank_trigram_weight: f64 = 0,
    /// Optional int8 character causal Transformer reranker (MSNM v1).
    neural_model: ?neural_lm.Table = null,
    neural_eval: ?*neural_lm.Evaluator = null,
    neural_model_owned: ?[]u8 = null,
    neural_model_mapped: ?storage.Mapped = null,
    neural_weight: f64 = 0,
    neural_eos_weight: f64 = 0,
    neural_margin: f64 = 8.0,
    neural_max_cands: usize = 12,
    neural_right_margin: f64 = 1.5,
    /// Optional int8 bidirectional ELECTRA discriminator reranker (MSED v1).
    electra_model: ?electra_rerank.Table = null,
    electra_eval: ?*electra_rerank.Evaluator = null,
    electra_model_owned: ?[]u8 = null,
    electra_model_mapped: ?storage.Mapped = null,
    electra_weight: f64 = 0,
    electra_margin: f64 = 3.5,
    electra_max_cands: usize = 3,
    electra_pad: usize = 4,
    electra_max_toks: usize = 32,
    electra_commit_margin: f64 = 0.0,
    /// Threads `rerankElectra` may use to score its candidates (1 = caller only).
    electra_threads: usize = 1,
    /// Part 26 experimental reranker at commit (null = off, never loaded by
    /// default; owned by the Lexicon once set).
    rerank26: ?*rerank26_mod.Reranker = null,
    /// Part 26: build the reranker's pool from a fresh decode at every commit.
    rerank26_redecode: bool = false,
    /// Part 42 (experimental, `misstype-dev` only): span re-decodes around this many suspicious characters feed the
    /// Part 26 reranker's pool (0 = off), taking up to `rerank26_local_per` alternatives from each.
    rerank26_local: usize = 0,
    rerank26_local_per: usize = 2,
    /// Part 70 (experimental, `misstype-dev` only): homophones at the commit's most suspicious characters, judged by
    /// the Part 53 packed pass (`Session.Homophones`; `positions` 0 = off). `min_logit`: how suspicious the character
    /// must be; `alone_min`: small-MSED logit from which a commit the gate skips gets a pass for them.
    rerank26_propose: struct { positions: usize = 0, per: usize = 6, min_logit: f64 = 5, w: f64 = 0.35, off: f64 = 7.4, alone_min: f64 = std.math.inf(f64) } = .{},
    /// Part 76 (experimental, `misstype-dev` only): also judge the head of a long composition when it is committed by itself.
    rerank26_head: bool = false,
    /// Part 83 (experimental): the reranker also judges commits with toneless syllables.
    rerank26_toneless: bool = false,
    /// Part 84 (experimental): enable toneless LM-scored beam pruning and ordering on partial-tone runs at Return.
    rerank26_toneless_partial_prune: bool = false,
    /// Part 84 (experimental): allow `judgedHead` on toneless/partial long heads.
    rerank26_toneless_head: bool = false,
    /// Part 89 (experimental): cap stage-1 neural rerank candidates on partial-tone (non-pure-toneless) runs when
    /// `allow_partial_toneless_search` is active (`0` = off, uses `toneless_neural_max_cands`).
    rerank26_toneless_partial_nn_max: usize = 0,
    /// Part 89 (experimental): minimum syllable length at which `rerank26_toneless_partial_nn_max` applies (`0` = all).
    rerank26_toneless_partial_nn_min_len: usize = 0,
    /// Native int8 syllable-to-character encoder (`MSSY` v1).
    syl_enc: ?*syl_enc_mod.Runner = null,
    /// Enable style-dependent accept rule and repair-neutral encoder scoring.
    syl_enc_calm: bool = false,
    /// Weight for syllable-encoder log-probabilities in Return search (`0` = off).
    syl_enc_w: f64 = 0,
    /// Active sentence's per-position encoder log-probabilities during Return search (null = off).
    syl_enc_cur: ?[]const SylEncPos = null,
    /// Part 18 local re-decode at commit (`Session.localRefine`): how many of
    /// the committed text's most suspicious characters (MSED per-token
    /// logits) get a 3-syllable span re-decoded with the rest pinned; 0 = off.
    local_redecode_positions: usize = 0,
    /// Nats the span's new reading must beat the committed text by.
    local_redecode_margin: f64 = 1.0,
    /// Skip recovery lane inside `Session.revisedCommit` when shown candidate is clean.
    commit_revise_skip_recover: bool = false,
    /// Part 59 (experimental): commit-time decodes use the session's beam caches, and the MSED rerank keeps the scores
    /// of its last batch. Same results either way; off by default.
    commit_reuse: bool = false,
    /// Part 76 (experimental, only with `rerank26`): the reranker judges the list the revision has just decoded, instead of
    /// decoding a second time. For a clean preview the revision leaves the recovery lane's candidates out.
    commit_one_decode: bool = false,
    /// Decode-time entries per node for clean toneless single syllables when a
    /// word model is active (6 balances toneless homophone recall and latency).
    decode_clean_toneless_cap: usize = 6,
    /// H2: LM-scored beam pruning weight on eligible pure toneless runs
    /// (`0` = off, byte-identical to baseline; `1.0` = pure word-model path score).
    toneless_prune_lm: f64 = 0,
    /// H2: use pre-resolved MSTL v2 trigrams (instead of bigrams) in `prune_score`.
    toneless_prune_trigram: bool = false,
    /// Optional primary-split clean toneless single-char cap when H2 pruning is active (`0` = default 6).
    toneless_prune_cap: usize = 0,
    /// H1: wider neural rerank candidate cap on eligible pure toneless runs (`0` = default 5).
    toneless_neural_max_cands: usize = 0,
    /// H1: wider neural rerank margin (nats) on eligible pure toneless runs (`0` = default 3.2).
    toneless_neural_margin: f64 = 0,
    /// H1: optional Pass-2 EOS margin (nats) on eligible pure toneless runs (`0` = default 1.5).
    toneless_neural_right_margin: f64 = 0,
    /// Optional neural weight overrides on eligible pure toneless runs (`0` = default 0.40 / 0.15).
    toneless_neural_weight: f64 = 0,
    toneless_neural_eos_weight: f64 = 0,
    /// Part 11: polyphone-preserving final top-K ordering on eligible pure toneless runs.
    toneless_order_enabled: bool = false,
    toneless_order_uni: f64 = default_toneless_order_uni,
    toneless_order_rp: f64 = default_toneless_order_rp,
    toneless_order_tri: f64 = default_toneless_order_tri,
    toneless_order_nn_weight: f64 = default_toneless_order_nn_weight,
    toneless_order_nn_eos: f64 = default_toneless_order_nn_eos,
    toneless_order_apply_recovered: bool = false,
    /// Sorted table of polyphonic lexicon words (`max_score - min_score > 1e-4`),
    /// storing each word's highest static lexicon score across all readings (~82 KB).
    poly_best: []PolyBest = &.{},
    /// Internal per-call flag: active LM-scored beam pruning in `decodeOptions`/`Merger`.
    prune_active: bool = false,
    /// Internal per-call flag: active Part 11 toneless final ordering in `rerankTrigrams`.
    toneless_order_active: bool = false,
    /// Calibrated toneless slip recovery on mostly-toneless pure runs (>= 5
    /// syllables): 1-edit recovery cap, isolated-syllable slot completions,
    /// and length-normalized recovery promotion.
    slip_recovery: bool = true,
    /// Promotion margin (nats) above best clean candidate on eligible
    /// mostly-toneless runs; shorter-by-1 join candidates add +6.0 nats.
    slip_promote_margin: f64 = 6.0,
    /// Internal per-call cap on cumulative repairs during recovery search.
    /// Whether `recover()` enables the `slip_lane` and cross-keystroke `variant_beam_caches` (Part 91B, off by default).
    slip_recovery_cache: bool = false,
    slip_max_repairs: i32 = std.math.maxInt(i32),
    /// Internal flag: active recovery lane (enables isolated-word slotCompletions).
    slip_lane: bool = false,
    /// Internal slice: winning split alignment used by `loneWord` in `decodeRaw`.
    slip_alignment: []const Span = &.{},
    /// Internal flag: probe `slotCompletions` for the current toneless syllable.
    fill_slot: bool = false,
    /// Extra nats above the best clean candidate required for a same-length
    /// single-repair recovery candidate to promote to top-1 when a word model
    /// is active (runs of >= 3 syllables; +4.0 when any syllable is toneless).
    /// `inf` disables promotion.
    recover_promote_margin: f64 = 5.0,
    /// Multiplies learned-word and learned-context bonuses (not pins).
    /// 1 = as tuned without a word model.
    learned_scale: f64 = 1,
    /// Nats of table bonus per unit of difference between two homophones.
    homophone_weight: f64 = 1.0,
    /// Experiment: weight of the homophone table's bonus for (previous
    /// word, word) applied inside the search instead of the rerank after
    /// it; 0 = off (byte-identical decode). docs/development.md.
    homophone_in_search: f64 = 0,
    /// Extra syllables a one-character word waits before the session
    /// settles it (multi-character words settle 3 back): transient splits
    /// leave single characters (處|過濾 for 出國旅) that later keys merge
    /// back. 0 = the old rule. docs/development.md, 單字詞延後沉澱.
    settle_single_extra: usize = 1,
    /// The session settles only words that are a clean reading of their
    /// syllables (no repair, not raw): a repaired word may sit on a split
    /// the whole input no longer prefers (2026-12-08, lab notebook).
    /// false = the old rule (`MISSTYPE_SETTLE_REPAIRED`).
    settle_requires_clean: bool = true,
    /// Measurement switch: false = the session never settles (no automatic
    /// pins hold earlier words; the commit then equals a full decode).
    /// `MISSTYPE_NO_SETTLE`, accuracy series Part 15.
    settle_enabled: bool = true,
    /// A commit re-decodes the run being typed without its settled pins
    /// and takes that reading when it beats the shown one by at least this
    /// many nats (inf = never; `MISSTYPE_COMMIT_REVISE_MARGIN`). Settling
    /// keeps the list stable while typing; the commit is the "decode later"
    /// step. Never after any pick; pins of earlier runs stay
    /// (`Session.revisedCommit`, lab notebook 2026-12-15).
    commit_revise_margin: f64 = 1.0,
    /// The session scores a composition's first word after the word it
    /// last committed (`Session.before`); false = after sentence start, as
    /// before 2026-12-08 (`MISSTYPE_NO_COMMITTED_CONTEXT`). Read only with
    /// a word model.
    committed_context: bool = true,
    /// A committed word may have ended its sentence: the first word after
    /// it is scored P(w | word) + P(</s> | word) * P(w | <s>), the
    /// model's own chance of a boundary there handing weight back to
    /// sentence start (false = P(w | word) alone; `MISSTYPE_COMMITTED_PLAIN`).
    committed_boundary: bool = true,
    /// The same for words that differ only by tone over syllables typed
    /// without one (toneless input: 喝/何, 杯/被); 0 = such words are not
    /// reranked. 1.0 is the knee of the 2026-10-14 typing_eval sweep
    /// (docs/lab-notebook.md, toneless cross-tone class).
    toneless_homophone_weight: f64 = 1.0,
    /// The same for candidates that split the toneless syllables into other
    /// words (去吃/齲齒); 0 = off. Kept small: the table holds pairs only for
    /// words that have a homophone (with tones dropped), which single
    /// characters nearly always have and some words lack, so larger weights
    /// favour splitting real words. 0.4 is the knee with the toneless-built
    /// table (docs/lab-notebook.md, toneless re-split).
    toneless_segment_weight: f64 = 0.4,
    /// Learned word picks reorder words within the syllable split the
    /// decoder prefers without them, but never choose the split: a pick of
    /// 它是 for ㄊㄚ ㄕ must not turn toneless ㄊㄚㄕㄨㄛ (他說) into 它是我.
    learning_keeps_syllables: bool = true,
    /// A valid tone-closed run may also be an apical initial plus a vowel
    /// syllable when an exact dictionary word supports that split. The
    /// original syllable remains a candidate; 0 key/tone repairs required.
    split_valid_tone_runs: bool = true,
    /// Experimental search gate: any complete clean candidate suppresses
    /// extra repair segmentations, regardless of which candidate scores best.
    repair_requires_no_clean: bool = false,
    /// User dictionary overlay (allocated in `user_arena`, reset cleanly
    /// without mutating the compact built-in arrays).
    has_user_overlay: bool = false,
    user_next_node: u32 = 0,
    user_children: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    user_nodes: std.AutoHashMapUnmanaged(u32, UserNode) = .empty,
    user_word_count: usize = 0,
    /// Bumped on every `applyUserDictionary`, so caches notice an edit that
    /// keeps the word count (e.g. a changed weight or reading).
    user_dict_revision: u32 = 0,
    /// Upper bound on `utf16Len(entry.text) -| syllable_count` across built-in
    /// and user-dictionary entries, used by `BeamCache` to bound the exact
    /// UTF-16 offset range a beam prefix can touch under `settled_dense`.
    base_max_u16_extra: u32 = 0,
    user_max_u16_extra: u32 = 0,
    /// Reusable per-split and per-mixed-probe scratch arenas: bound peak
    /// decode memory across long toneless runs without per-keystroke mallocs.
    decode_scratch: *std.heap.ArenaAllocator = undefined,
    mixed_scratch: *std.heap.ArenaAllocator = undefined,

    inline fn maxEntryU16Extra(self: *const Lexicon) u32 {
        return @max(self.base_max_u16_extra, self.user_max_u16_extra);
    }

    fn homophoneInSearch(self: *const Lexicon) bool {
        return self.homophone != null and self.homophone_in_search > 0;
    }

    pub fn baseEntryText(self: *const Lexicon, index: u32) []const u8 {
        return self.text_buf[self.entry_text_off[index]..self.entry_text_off[index + 1]];
    }

    /// Total bytes owned directly by the compact trie/entry buffers (excludes
    /// `arena`, `user_arena`, `homophone` and `word_model`).
    pub fn compactBytes(self: *const Lexicon) usize {
        var total: usize = 0;
        total += self.child_start.len * @sizeOf(u32);
        total += self.node_reading.len * @sizeOf(u16);
        total += self.root_child.len * @sizeOf(u32);
        total += self.entry_start.len * @sizeOf(u32);
        total += self.entry_score.len * @sizeOf(f64);
        total += self.entry_text_off.len * @sizeOf(u32);
        total += self.text_buf.len;
        if (self.entry_lm) |lms| total += lms.len * @sizeOf(u32);
        total += self.toneless_start.len * @sizeOf(u32);
        total += self.toneless_score.len * @sizeOf(f64);
        total += self.toneless_entry.len * @sizeOf(u32);
        return total;
    }

    const RawRow = struct {
        /// Up to 8 reading IDs packed as `(id + 1)` from MSB to LSB (unused
        /// trailing slots are 0), so integer order equals lexicographic trie
        /// path order with shorter prefixes first.
        path_key: u128,
        score: f64,
        text_off: u32,
        text_len: u16,
        part_idx: u16,

        inline fn depth(self: RawRow) usize {
            return 8 - @as(usize, @ctz(self.path_key)) / 16;
        }

        inline fn readingAt(self: RawRow, d: usize) u16 {
            const shift: u7 = @intCast((7 - d) * 16);
            return @intCast(((self.path_key >> shift) & 0xFFFF) - 1);
        }

        inline fn text(self: RawRow, tsv: []const []const u8) []const u8 {
            return tsv[self.part_idx][self.text_off..][0..self.text_len];
        }

        fn lessThan(tsv: []const []const u8, a: RawRow, b: RawRow) bool {
            if (a.path_key != b.path_key) return a.path_key < b.path_key;
            if (a.score != b.score) return a.score > b.score;
            return unicode.lessThan(a.text(tsv), b.text(tsv));
        }
    };

    /// `tsv` parts are concatenated (lexicon.tsv, local_phrases.tsv); rows
    /// are `reading-reading<TAB>text<TAB>score`. `toneless` rows override a
    /// single char's score when its syllable is typed without a tone.
    pub fn create(gpa: Allocator, tsv: []const []const u8, toneless: []const u8) !*Lexicon {
        const self = try gpa.create(Lexicon);
        const decode_scratch = gpa.create(std.heap.ArenaAllocator) catch |err| {
            gpa.destroy(self);
            return err;
        };
        const mixed_scratch = gpa.create(std.heap.ArenaAllocator) catch |err| {
            gpa.destroy(decode_scratch);
            gpa.destroy(self);
            return err;
        };
        decode_scratch.* = .init(gpa);
        mixed_scratch.* = .init(gpa);
        self.* = .{
            .arena = .init(gpa),
            .user_arena = .init(gpa),
            .decode_scratch = decode_scratch,
            .mixed_scratch = mixed_scratch,
        };
        errdefer self.destroy();
        try self.buildCompact(gpa, tsv);
        try self.applyToneless(gpa, toneless);
        return self;
    }

    /// Copies `bytes` (a `homophone.zig` file) into the lexicon. Rejects a
    /// malformed table and leaves the decoder as it was.
    pub fn setHomophoneTable(self: *Lexicon, bytes: []const u8) !void {
        _ = try homophone.Table.parse(bytes);
        const owned = try self.arena.allocator().dupe(u8, bytes);
        self.homophone = try homophone.Table.parse(owned);
    }

    /// Copies `bytes` (a `word_model.zig` file) into the lexicon. Rejects a
    /// malformed model and leaves the decoder as it was. Validated once:
    /// the table parsed from `bytes` is moved onto the copy.
    pub fn setWordModel(self: *Lexicon, bytes: []const u8) !void {
        const table = try word_model.Table.parse(bytes);
        const a = self.arena.allocator();
        const gpa = self.arena.child_allocator;
        const owned = try a.dupe(u8, bytes);
        self.installWordModel(table.rebase(bytes, owned), try gpa.create(word_model.LogCache), null, null);
    }

    /// Takes `bytes` (allocated with the lexicon's allocator, freed with
    /// it, even when this fails) and `table`, already parsed from them: a
    /// file-backed model needs neither a second copy nor a second pass.
    pub fn adoptWordModel(self: *Lexicon, table: word_model.Table, bytes: []u8) !void {
        const gpa = self.arena.child_allocator;
        const cache = gpa.create(word_model.LogCache) catch |err| {
            gpa.free(bytes);
            return err;
        };
        self.installWordModel(table, cache, bytes, null);
    }

    /// As `adoptWordModel`, for a file mapping (`storage.mapBytes`): the
    /// model's pages stay file-backed instead of a heap copy. Unmaps
    /// `mapped`, even when this fails.
    pub fn adoptMappedWordModel(self: *Lexicon, table: word_model.Table, mapped: storage.Mapped) !void {
        const gpa = self.arena.child_allocator;
        const cache = gpa.create(word_model.LogCache) catch |err| {
            storage.unmap(mapped);
            return err;
        };
        self.installWordModel(table, cache, null, mapped);
    }

    const PolyBest = struct {
        hash: u64,
        best: f32,
    };

    pub const default_word_model_weight: f64 = 0.5;
    pub const default_rerank_eos_weight: f64 = 0.35;
    pub const default_rerank_trigram_weight: f64 = 0.58;
    pub const default_neural_weight: f64 = 0.40;
    pub const default_neural_eos_weight: f64 = 0.15;
    pub const default_neural_margin: f64 = 3.2;
    pub const default_neural_max_cands: usize = 5;
    pub const default_electra_weight: f64 = 0.45;
    pub const default_electra_margin: f64 = 2.8;
    // Part 17: same 2.8-nat gate (the same Returns run MSED), up to 4
    // candidates in a 48-token budget, scored on 2 threads (4 threads cut
    // Return p95 further but cost ~1.7 MiB peak footprint).
    pub const default_electra_max_cands: usize = 4;
    pub const default_electra_pad: usize = 4;
    pub const default_electra_max_toks: usize = 48;
    pub const default_electra_threads: usize = 2;
    pub const default_electra_commit_margin: f64 = 0.45;
    pub const default_toneless_prune_lm: f64 = 0.90;
    pub const default_toneless_prune_cap: usize = 10;
    pub const default_toneless_neural_max_cands: usize = 10;
    pub const default_toneless_neural_margin: f64 = 6.0;
    pub const default_toneless_neural_right_margin: f64 = 2.0;
    pub const default_toneless_neural_weight: f64 = 0.55;
    pub const default_toneless_neural_eos_weight: f64 = 0.20;
    pub const default_toneless_order_uni: f64 = 0.15;
    pub const default_toneless_order_rp: f64 = 0.75;
    pub const default_toneless_order_tri: f64 = 0.58;
    pub const default_toneless_order_nn_weight: f64 = 0.40;
    pub const default_toneless_order_nn_eos: f64 = 0.15;

    /// Apply production scoring weights for an installed word model (and any
    /// embedded trigram / neural reranker). When `weight == 0`, leaves rerank
    /// weights off so callers can disable the model cleanly.
    pub fn applyDefaultModelWeights(self: *Lexicon, weight: f64) void {
        self.word_model_weight = weight;
        if (weight <= 0) return;
        self.toneless_prune_lm = default_toneless_prune_lm;
        self.toneless_prune_trigram = true;
        self.toneless_prune_cap = default_toneless_prune_cap;
        self.toneless_order_enabled = true;
        self.toneless_order_uni = default_toneless_order_uni;
        self.toneless_order_rp = default_toneless_order_rp;
        self.toneless_order_tri = default_toneless_order_tri;
        self.toneless_order_nn_weight = default_toneless_order_nn_weight;
        self.toneless_order_nn_eos = default_toneless_order_nn_eos;
        if (self.word_model) |wm| {
            if (wm.trigramTable() != null) {
                self.rerank_eos_weight = default_rerank_eos_weight;
                self.rerank_trigram_weight = default_rerank_trigram_weight;
            }
        }
        if (self.neural_model != null) {
            self.neural_weight = default_neural_weight;
            self.neural_eos_weight = default_neural_eos_weight;
            self.neural_margin = default_neural_margin;
            self.neural_max_cands = default_neural_max_cands;
            self.toneless_neural_max_cands = default_toneless_neural_max_cands;
            self.toneless_neural_margin = default_toneless_neural_margin;
            self.toneless_neural_right_margin = default_toneless_neural_right_margin;
            self.toneless_neural_weight = default_toneless_neural_weight;
            self.toneless_neural_eos_weight = default_toneless_neural_eos_weight;
        }
        if (self.electra_model != null) {
            self.electra_weight = default_electra_weight;
            self.electra_margin = default_electra_margin;
            self.electra_max_cands = default_electra_max_cands;
            self.electra_pad = default_electra_pad;
            self.electra_max_toks = default_electra_max_toks;
            self.electra_threads = default_electra_threads;
            self.electra_commit_margin = default_electra_commit_margin;
        }
        self.commit_revise_skip_recover = true;
    }

    /// Switches to `table` (over `owned` or `mapped` when adopted, else over
    /// the arena) only once nothing can fail, then releases an earlier
    /// adopted model. When `table` is an MSTL v2 file with an embedded MSNM v1
    /// payload (`neural_bytes.len > 0`), installs it zero-copy over the same
    /// backing buffer.
    fn installWordModel(self: *Lexicon, table: word_model.Table, cache: *word_model.LogCache, owned: ?[]u8, mapped: ?storage.Mapped) void {
        cache.* = .{};
        const previous_cache = self.word_model_cache;
        const previous = self.word_model_owned;
        const previous_mapped = self.word_model_mapped;
        // If an earlier word model provided an embedded neural/electra model (no separate
        // owned/mapped buffer), detach it before freeing the previous word model.
        if (self.neural_model != null and self.neural_model_owned == null and self.neural_model_mapped == null) {
            if (self.neural_eval) |e| e.destroy();
            self.neural_eval = null;
            self.neural_model = null;
        }
        if (self.electra_model != null and self.electra_model_owned == null and self.electra_model_mapped == null) {
            if (self.electra_eval) |e| e.destroy();
            self.electra_eval = null;
            self.electra_model = null;
        }
        self.word_model = table;
        self.word_model_cache = cache;
        self.word_model_owned = owned;
        self.word_model_mapped = mapped;
        if (table.trigramTable()) |tri| {
            if (tri.neural_bytes.len > 0) {
                if (neural_lm.Table.parse(tri.neural_bytes)) |nt| {
                    self.installNeuralModel(nt, null, null) catch {};
                } else |_| {}
            }
            if (tri.electra_bytes.len > 0) {
                if (electra_rerank.Table.parse(tri.electra_bytes)) |et| {
                    self.installElectraModel(et, null, null) catch {};
                } else |_| {}
            }
        }
        if (previous_cache) |old| self.arena.child_allocator.destroy(old);
        if (previous) |old| self.arena.child_allocator.free(old);
        if (previous_mapped) |old| storage.unmap(old);
        self.resolveModelIds();
    }

    /// Copies `bytes` (an `MSTL` v1 file) into the lexicon as a separate
    /// N-best trigram reranker. Rejects malformed data and leaves the decoder
    /// unchanged.
    pub fn setRerankModel(self: *Lexicon, bytes: []const u8) !void {
        const table = try trigram_lm.Table.parse(bytes);
        const owned = try self.arena.allocator().dupe(u8, bytes);
        self.installRerankModel(table.rebase(bytes, owned), null, null);
    }

    pub fn adoptRerankModel(self: *Lexicon, table: trigram_lm.Table, bytes: []u8) void {
        self.installRerankModel(table, bytes, null);
    }

    pub fn adoptMappedRerankModel(self: *Lexicon, table: trigram_lm.Table, mapped: storage.Mapped) void {
        self.installRerankModel(table, null, mapped);
    }

    fn installRerankModel(self: *Lexicon, table: trigram_lm.Table, owned: ?[]u8, mapped: ?storage.Mapped) void {
        const previous = self.rerank_model_owned;
        const previous_mapped = self.rerank_model_mapped;
        self.rerank_model = table;
        self.rerank_model_owned = owned;
        self.rerank_model_mapped = mapped;
        if (previous) |old| self.arena.child_allocator.free(old);
        if (previous_mapped) |old| storage.unmap(old);
    }

    pub fn setNeuralModel(self: *Lexicon, bytes: []const u8) !void {
        const table = try neural_lm.Table.parse(bytes);
        const owned = try self.arena.allocator().dupe(u8, bytes);
        try self.installNeuralModel(table.rebase(bytes, owned), null, null);
    }

    pub fn adoptNeuralModel(self: *Lexicon, table: neural_lm.Table, bytes: []u8) !void {
        try self.installNeuralModel(table, bytes, null);
    }

    pub fn adoptMappedNeuralModel(self: *Lexicon, table: neural_lm.Table, mapped: storage.Mapped) !void {
        try self.installNeuralModel(table, null, mapped);
    }

    fn installNeuralModel(self: *Lexicon, table: neural_lm.Table, owned: ?[]u8, mapped: ?storage.Mapped) !void {
        const gpa = self.arena.child_allocator;
        const eval = try neural_lm.Evaluator.create(gpa, table);
        const prev_eval = self.neural_eval;
        const previous = self.neural_model_owned;
        const previous_mapped = self.neural_model_mapped;
        self.neural_model = table;
        self.neural_eval = eval;
        self.neural_model_owned = owned;
        self.neural_model_mapped = mapped;
        if (prev_eval) |e| e.destroy();
        if (previous) |old| gpa.free(old);
        if (previous_mapped) |old| storage.unmap(old);
    }

    pub fn setElectraModel(self: *Lexicon, bytes: []const u8) !void {
        const table = try electra_rerank.Table.parse(bytes);
        const owned = try self.arena.allocator().dupe(u8, bytes);
        try self.installElectraModel(table.rebase(bytes, owned), null, null);
    }

    pub fn adoptElectraModel(self: *Lexicon, table: electra_rerank.Table, bytes: []u8) !void {
        try self.installElectraModel(table, bytes, null);
    }

    pub fn adoptMappedElectraModel(self: *Lexicon, table: electra_rerank.Table, mapped: storage.Mapped) !void {
        try self.installElectraModel(table, null, mapped);
    }

    fn installElectraModel(self: *Lexicon, table: electra_rerank.Table, owned: ?[]u8, mapped: ?storage.Mapped) !void {
        const gpa = self.arena.child_allocator;
        const eval = try electra_rerank.Evaluator.create(gpa, table);
        const prev_eval = self.electra_eval;
        const previous = self.electra_model_owned;
        const previous_mapped = self.electra_model_mapped;
        self.electra_model = table;
        self.electra_eval = eval;
        self.electra_model_owned = owned;
        self.electra_model_mapped = mapped;
        if (prev_eval) |e| e.destroy();
        if (previous) |old| gpa.free(old);
        if (previous_mapped) |old| storage.unmap(old);
    }

    /// Every entry's word-model ID (`entry_lm` for base entries and `Entry.lm`
    /// for any user overlay entries), so the IDs hold whichever of model and
    /// user dictionary comes first.
    fn resolveModelIds(self: *Lexicon) void {
        const m = self.word_model orelse return;
        const gpa = self.arena.child_allocator;
        if (self.entry_lm == null and self.entry_count > 0) {
            self.entry_lm = gpa.alloc(u32, self.entry_count) catch null;
        }
        if (self.entry_lm) |lms| {
            for (0..self.entry_count) |i| {
                lms[i] = m.target(self.baseEntryText(@intCast(i)));
            }
        }
        if (self.has_user_overlay) {
            var it = self.user_nodes.valueIterator();
            while (it.next()) |unode| {
                for (unode.entries.items) |*e| e.lm = m.target(e.text);
                if (unode.toneless_entries) |t| for (t.items) |*e| {
                    e.lm = m.target(e.text);
                };
            }
        }
        if (self.poly_best.len == 0 and self.entry_count > 0) {
            self.buildPolyphoneBest(gpa);
        }
    }

    fn transientAlloc(gpa: Allocator) Allocator {
        return if (builtin.is_test or builtin.cpu.arch == .wasm32) gpa else std.heap.page_allocator;
    }

    fn buildPolyphoneBest(self: *Lexicon, gpa: Allocator) void {
        const Item = struct { hash: u64, score: f32 };
        const total = self.entry_count + self.toneless_score.len;
        if (total == 0) return;
        const ta = transientAlloc(gpa);
        const items = ta.alloc(Item, total) catch return;
        defer ta.free(items);
        for (0..self.entry_count) |i| {
            const text = self.baseEntryText(@intCast(i));
            items[i] = .{ .hash = std.hash.Wyhash.hash(0, text), .score = @floatCast(self.entry_score[i]) };
        }
        for (self.toneless_score, self.toneless_entry, 0..) |sc64, ei, j| {
            const text = self.baseEntryText(ei);
            items[self.entry_count + j] = .{ .hash = std.hash.Wyhash.hash(0, text), .score = @floatCast(sc64) };
        }
        std.mem.sortUnstable(Item, items, {}, struct {
            fn lt(_: void, a: Item, b: Item) bool {
                return a.hash < b.hash;
            }
        }.lt);
        var count: usize = 0;
        var i: usize = 0;
        while (i < items.len) {
            const h = items[i].hash;
            var lo = items[i].score;
            var hi = items[i].score;
            i += 1;
            while (i < items.len and items[i].hash == h) : (i += 1) {
                if (items[i].score < lo) lo = items[i].score;
                if (items[i].score > hi) hi = items[i].score;
            }
            if (hi - lo > 1e-4) count += 1;
        }
        if (count == 0) return;
        const buf = gpa.alloc(PolyBest, count) catch return;
        var idx: usize = 0;
        i = 0;
        while (i < items.len) {
            const h = items[i].hash;
            var lo = items[i].score;
            var hi = items[i].score;
            i += 1;
            while (i < items.len and items[i].hash == h) : (i += 1) {
                if (items[i].score < lo) lo = items[i].score;
                if (items[i].score > hi) hi = items[i].score;
            }
            if (hi - lo > 1e-4) {
                buf[idx] = .{ .hash = h, .best = hi };
                idx += 1;
            }
        }
        self.poly_best = buf;
    }

    fn bestWordScore(self: *const Lexicon, text: []const u8, e_score: f64) f64 {
        if (self.poly_best.len == 0) return e_score;
        const h = std.hash.Wyhash.hash(0, text);
        var lo: usize = 0;
        var hi: usize = self.poly_best.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const cur = self.poly_best[mid].hash;
            if (cur == h) return @max(e_score, @as(f64, self.poly_best[mid].best));
            if (cur < h) lo = mid + 1 else hi = mid;
        }
        return e_score;
    }

    fn spanEntryScore(self: *const Lexicon, node: u32, is_single_toneless: bool, word_text: []const u8) ?f64 {
        const entries = self.nodeEntries(node, is_single_toneless);
        for (0..entries.len()) |i| {
            const e = entries.get(self, i);
            if (std.mem.eql(u8, e.text, word_text)) return e.score;
        }
        if (is_single_toneless) {
            const fallback = self.nodeEntries(node, false);
            for (0..fallback.len()) |i| {
                const e = fallback.get(self, i);
                if (std.mem.eql(u8, e.text, word_text)) return e.score;
            }
        }
        return null;
    }

    fn modelId(self: *const Lexicon, text: []const u8) u32 {
        return if (self.word_model) |m| m.target(text) else Entry.no_lm_id;
    }

    pub fn destroy(self: *Lexicon) void {
        const gpa = self.arena.child_allocator;
        if (self.electra_eval) |eval| eval.destroy();
        if (self.rerank26) |r| r.destroy();
        if (self.syl_enc) |s| s.destroy();
        if (self.neural_eval) |eval| eval.destroy();
        if (self.word_model_cache) |cache| gpa.destroy(cache);
        if (self.electra_model_owned) |bytes| gpa.free(bytes);
        if (self.electra_model_mapped) |bytes| storage.unmap(bytes);
        if (self.neural_model_owned) |bytes| gpa.free(bytes);
        if (self.neural_model_mapped) |bytes| storage.unmap(bytes);
        if (self.word_model_owned) |bytes| gpa.free(bytes);
        if (self.word_model_mapped) |bytes| storage.unmap(bytes);
        if (self.rerank_model_owned) |bytes| gpa.free(bytes);
        if (self.rerank_model_mapped) |bytes| storage.unmap(bytes);
        if (self.entry_lm) |lms| gpa.free(lms);
        if (self.poly_best.len > 0) gpa.free(self.poly_best);
        gpa.free(self.child_start);
        gpa.free(self.node_reading);
        gpa.free(self.root_child);
        gpa.free(self.entry_start);
        gpa.free(self.entry_score);
        gpa.free(self.entry_text_off);
        gpa.free(self.text_buf);
        gpa.free(self.toneless_start);
        gpa.free(self.toneless_score);
        gpa.free(self.toneless_entry);
        self.decode_scratch.deinit();
        gpa.destroy(self.decode_scratch);
        self.mixed_scratch.deinit();
        gpa.destroy(self.mixed_scratch);
        self.user_arena.deinit();
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn splitFields(line: []const u8, fields: *[3][]const u8) bool {
        // Swift's split drops empty fields; tokenize does the same.
        var count: usize = 0;
        var it = std.mem.tokenizeScalar(u8, line, '\t');
        while (it.next()) |field| : (count += 1) {
            if (count == 3) return false;
            fields[count] = field;
        }
        return count == 3;
    }

    fn buildCompact(self: *Lexicon, gpa: Allocator, tsv: []const []const u8) !void {
        if (tsv.len > std.math.maxInt(u16)) return error.TooManyParts;
        const a = self.arena.allocator();
        var est_rows: usize = 0;
        for (tsv) |part| {
            if (part.len > 0) est_rows += std.mem.count(u8, part, "\n") + 1;
        }
        if (est_rows >= 1024) {
            try self.reading_names.ensureTotalCapacity(a, 1500);
            try self.reading_ids.ensureTotalCapacity(a, 1500);
            try self.toneless.ensureTotalCapacity(a, 450);
            try self.reading_prefixes.ensureTotalCapacity(a, 450);
        }
        const ta = transientAlloc(gpa);
        var rows: std.ArrayList(RawRow) = try .initCapacity(ta, est_rows);
        defer rows.deinit(ta);

        for (tsv, 0..) |part, part_idx| {
            const base_addr = @intFromPtr(part.ptr);
            var lines = std.mem.tokenizeScalar(u8, part, '\n');
            while (lines.next()) |line| {
                if (std.mem.startsWith(u8, line, "# unattested\t")) {
                    var it = std.mem.tokenizeScalar(u8, line["# unattested\t".len..], '\t');
                    while (it.next()) |reading| {
                        const id = try self.intern(reading);
                        try self.unattested.put(a, id, {});
                    }
                    continue;
                }
                var fields: [3][]const u8 = undefined;
                if (!splitFields(line, &fields)) continue;
                const score = std.fmt.parseFloat(f64, fields[2]) catch continue;
                if (!std.math.isFinite(score)) continue;
                var parts: [max_word_syllables][]const u8 = undefined;
                var n: usize = 0;
                var syllables = std.mem.tokenizeScalar(u8, fields[0], '-');
                const fits = while (syllables.next()) |p| : (n += 1) {
                    if (n == max_word_syllables) break false;
                    parts[n] = p;
                } else true;
                if (!fits or n == 0) continue;
                var path_key: u128 = 0;
                for (parts[0..n], 0..) |reading, i| {
                    const id = try self.intern(reading);
                    if (id >= std.math.maxInt(u16)) return error.TooManyReadings;
                    const shift: u7 = @intCast((7 - i) * 16);
                    path_key |= @as(u128, id + 1) << shift;
                }
                const text_off = @intFromPtr(fields[1].ptr) - base_addr;
                if (text_off > std.math.maxInt(u32) or fields[1].len > std.math.maxInt(u16)) return error.RowTooLarge;
                const u16_len = unicode.utf16Len(fields[1]);
                if (u16_len > n) self.base_max_u16_extra = @max(self.base_max_u16_extra, u16_len - @as(u32, @intCast(n)));
                try rows.append(ta, .{
                    .path_key = path_key,
                    .score = score,
                    .text_off = @intCast(text_off),
                    .text_len = @intCast(fields[1].len),
                    .part_idx = @intCast(part_idx),
                });
            }
        }

        // Sort lexicographically by trie path (shorter prefixes first), then
        // by Entry.better within each node. Scanning the sorted rows produces
        // every depth-d trie node in strict BFS order (parent ascending,
        // reading ascending) with zero hash map allocations.
        std.mem.sortUnstable(RawRow, rows.items, tsv, RawRow.lessThan);

        // Pass 1: count nodes, entries and text bytes per depth.
        var depth_count: [max_word_syllables + 1]u32 = @splat(0);
        depth_count[0] = 1; // root
        var depth_entries: [max_word_syllables + 1]u32 = @splat(0);
        var depth_text_bytes: [max_word_syllables + 1]u64 = @splat(0);
        var prev_key: u128 = 0;
        for (rows.items) |row| {
            const d_len = row.depth();
            const diff = prev_key ^ row.path_key;
            const lcp: usize = if (diff == 0) d_len else @as(usize, @clz(diff)) / 16;
            for (lcp..d_len) |d| depth_count[d + 1] += 1;
            depth_entries[d_len] += 1;
            depth_text_bytes[d_len] += row.text_len;
            prev_key = row.path_key;
        }

        var depth_node_off: [max_word_syllables + 2]u32 = undefined;
        var depth_entry_off: [max_word_syllables + 2]u32 = undefined;
        var depth_text_off_u64: [max_word_syllables + 2]u64 = undefined;
        depth_node_off[0] = 0;
        depth_entry_off[0] = 0;
        depth_text_off_u64[0] = 0;
        for (0..max_word_syllables + 1) |d| {
            depth_node_off[d + 1] = depth_node_off[d] + depth_count[d];
            depth_entry_off[d + 1] = depth_entry_off[d] + depth_entries[d];
            depth_text_off_u64[d + 1] = depth_text_off_u64[d] + depth_text_bytes[d];
        }
        if (depth_text_off_u64[max_word_syllables + 1] > std.math.maxInt(u32)) return error.LexiconTooLarge;
        var depth_text_off: [max_word_syllables + 2]u32 = undefined;
        for (0..max_word_syllables + 2) |d| depth_text_off[d] = @intCast(depth_text_off_u64[d]);

        const node_count = depth_node_off[max_word_syllables + 1];
        const entry_count = depth_entry_off[max_word_syllables + 1];
        const total_text_bytes = depth_text_off[max_word_syllables + 1];

        self.base_node_count = node_count;
        self.root_degree = depth_count[1];
        self.entry_count = entry_count;
        self.user_next_node = node_count;

        self.child_start = try gpa.alloc(u32, node_count + 1);
        @memset(self.child_start, 0);
        self.node_reading = try gpa.alloc(u16, node_count);
        self.node_reading[0] = 0;
        self.root_child = try gpa.alloc(u32, self.reading_names.items.len);
        @memset(self.root_child, no_node);
        self.entry_start = try gpa.alloc(u32, node_count + 1);
        @memset(self.entry_start, 0);
        self.entry_score = try gpa.alloc(f64, entry_count);
        self.entry_text_off = try gpa.alloc(u32, entry_count + 1);
        self.text_buf = try gpa.alloc(u8, total_text_bytes);

        // Pass 2: assign BFS node IDs, fill topology and pack entries/texts.
        var next_node = depth_node_off[0 .. max_word_syllables + 1].*;
        next_node[0] = 1;
        var next_entry = depth_entry_off[0 .. max_word_syllables + 1].*;
        var next_text = depth_text_off[0 .. max_word_syllables + 1].*;
        var cur_node: [max_word_syllables + 1]u32 = @splat(0);
        prev_key = 0;

        for (rows.items) |row| {
            const d_len = row.depth();
            const diff = prev_key ^ row.path_key;
            const lcp: usize = if (diff == 0) d_len else @as(usize, @clz(diff)) / 16;
            for (lcp..d_len) |d| {
                const parent = cur_node[d];
                const nid = next_node[d + 1];
                next_node[d + 1] += 1;
                const r = row.readingAt(d);
                self.node_reading[nid] = r;
                self.child_start[parent + 1] += 1;
                if (d == 0) self.root_child[r] = nid;
                cur_node[d + 1] = nid;
            }
            const target_node = cur_node[d_len];
            self.entry_start[target_node + 1] += 1;

            const eidx = next_entry[d_len];
            next_entry[d_len] += 1;
            const toff = next_text[d_len];
            const text = row.text(tsv);
            next_text[d_len] += @intCast(text.len);

            self.entry_score[eidx] = row.score;
            self.entry_text_off[eidx] = toff;
            @memcpy(self.text_buf[toff..][0..text.len], text);

            prev_key = row.path_key;
        }

        self.child_start[0] = 1;
        for (1..node_count + 1) |i| self.child_start[i] += self.child_start[i - 1];
        self.entry_start[0] = 0;
        for (1..node_count + 1) |i| self.entry_start[i] += self.entry_start[i - 1];
        self.entry_text_off[entry_count] = total_text_bytes;
    }

    fn intern(self: *Lexicon, reading: []const u8) !ReadingId {
        const a = self.arena.allocator();
        if (self.reading_ids.get(reading)) |id| return id;
        const name = try a.dupe(u8, reading);
        const id: ReadingId = @intCast(self.reading_names.items.len);
        try self.reading_names.append(a, name);
        try self.reading_ids.put(a, name, id);
        var stack_buf: [64]u8 = undefined;
        const base_slice = if (name.len <= stack_buf.len)
            keyboard.withoutTone(name, stack_buf[0..name.len])
        else
            keyboard.withoutTone(name, try a.alloc(u8, name.len));
        const slot = try self.toneless.getOrPut(a, base_slice);
        if (!slot.found_existing) {
            const owned_base = if (name.len <= stack_buf.len) try a.dupe(u8, base_slice) else base_slice;
            slot.key_ptr.* = owned_base;
            slot.value_ptr.* = .empty;
            var end: usize = 0;
            while (end < owned_base.len) {
                end += std.unicode.utf8ByteSequenceLength(owned_base[end]) catch 1;
                try self.reading_prefixes.put(a, owned_base[0..@min(end, owned_base.len)], {});
            }
        }
        try slot.value_ptr.append(a, id);
        return id;
    }

    fn applyToneless(self: *Lexicon, gpa: Allocator, tsv: []const u8) !void {
        if (tsv.len == 0 or self.root_degree == 0) return;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const s = scratch.allocator();
        // reading -> text -> score, last row wins (Swift dictionary assignment).
        var overrides: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(f64)) = .empty;
        var lines = std.mem.tokenizeScalar(u8, tsv, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "#")) continue;
            var fields: [3][]const u8 = undefined;
            if (!splitFields(line, &fields)) continue;
            const score = std.fmt.parseFloat(f64, fields[2]) catch continue;
            if (!std.math.isFinite(score)) continue;
            const slot = try overrides.getOrPut(s, fields[0]);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            try slot.value_ptr.put(s, fields[1], score);
        }
        if (overrides.count() == 0) return;

        const group_for_node = try s.alloc(?*std.StringHashMapUnmanaged(f64), self.root_degree);
        @memset(group_for_node, null);
        var total_rescored: u32 = 0;
        var groups = overrides.iterator();
        while (groups.next()) |group| {
            const id = self.reading_ids.get(group.key_ptr.*) orelse continue;
            if (id >= self.root_child.len) continue;
            const child_id = self.root_child[id];
            if (child_id == no_node) continue;
            const slot_idx = child_id - 1;
            if (group_for_node[slot_idx] == null) {
                total_rescored += self.entry_start[child_id + 1] - self.entry_start[child_id];
            }
            group_for_node[slot_idx] = group.value_ptr;
        }
        if (total_rescored == 0) return;

        self.toneless_start = try gpa.alloc(u32, self.root_degree + 1);
        self.toneless_score = try gpa.alloc(f64, total_rescored);
        self.toneless_entry = try gpa.alloc(u32, total_rescored);

        const Pair = struct { idx: u32, score: f64 };
        var pos: u32 = 0;
        for (0..self.root_degree) |slot_idx| {
            self.toneless_start[slot_idx] = pos;
            const group = group_for_node[slot_idx] orelse continue;
            const node_id: u32 = @intCast(slot_idx + 1);
            const e_start = self.entry_start[node_id];
            const e_end = self.entry_start[node_id + 1];
            const count = e_end - e_start;
            if (count == 0) continue;
            const pairs = try s.alloc(Pair, count);
            for (0..count) |k| {
                const idx = e_start + @as(u32, @intCast(k));
                const text = self.baseEntryText(idx);
                pairs[k] = .{ .idx = idx, .score = group.get(text) orelse self.entry_score[idx] };
            }
            std.mem.sort(Pair, pairs, self, struct {
                fn better(lex: *const Lexicon, a: Pair, b: Pair) bool {
                    return if (a.score == b.score)
                        unicode.lessThan(lex.baseEntryText(a.idx), lex.baseEntryText(b.idx))
                    else
                        a.score > b.score;
                }
            }.better);
            for (pairs) |p| {
                self.toneless_score[pos] = p.score;
                self.toneless_entry[pos] = p.idx;
                pos += 1;
            }
        }
        self.toneless_start[self.root_degree] = pos;
    }

    pub fn readingName(self: *const Lexicon, id: ReadingId) []const u8 {
        return self.reading_names.items[id];
    }

    inline fn hasChildren(self: *const Lexicon, node: u32) bool {
        if (self.has_user_overlay) return true;
        if (node >= self.base_node_count) return false;
        if (node == 0) return self.root_degree > 0;
        return self.child_start[node] < self.child_start[node + 1];
    }

    fn child(self: *const Lexicon, node: u32, reading: ReadingId) ?u32 {
        if (node < self.base_node_count) {
            if (node == 0) {
                if (reading < self.root_child.len) {
                    const c = self.root_child[reading];
                    if (c != no_node) return c;
                }
            } else if (reading <= std.math.maxInt(u16)) {
                const start = self.child_start[node];
                const end = self.child_start[node + 1];
                if (start < end) {
                    const target: u16 = @intCast(reading);
                    const slice = self.node_reading[start..end];
                    if (target >= slice[0] and target <= slice[slice.len - 1]) {
                        if (slice.len <= 16) {
                            for (slice, 0..) |r, i| {
                                if (r == target) return start + @as(u32, @intCast(i));
                                if (r > target) break;
                            }
                        } else {
                            var base: usize = 0;
                            var len: usize = slice.len;
                            while (len > 1) {
                                const half = len >> 1;
                                if (slice[base + half] <= target) base += half;
                                len -= half;
                            }
                            if (slice[base] == target) return start + @as(u32, @intCast(base));
                        }
                    }
                }
            }
        }
        if (self.has_user_overlay) {
            return self.user_children.get((@as(u64, node) << 32) | reading);
        }
        return null;
    }

    fn nodeEntries(self: *const Lexicon, node: u32, use_toneless: bool) EntrySlice {
        if (self.has_user_overlay) {
            if (self.user_nodes.getPtr(node)) |unode| {
                if (use_toneless) {
                    if (unode.toneless_entries) |t| return .{ .user = t.items };
                }
                return .{ .user = unode.entries.items };
            }
        }
        if (node >= self.base_node_count) return .{ .base = .{ .start = 0, .end = 0 } };
        if (use_toneless and node >= 1 and node <= self.root_degree and self.toneless_start.len > 0) {
            const ts = self.toneless_start[node - 1];
            const te = self.toneless_start[node];
            if (ts < te) return .{ .toneless = .{ .start = ts, .end = te } };
        }
        return .{ .base = .{ .start = self.entry_start[node], .end = self.entry_start[node + 1] } };
    }

    fn childNamed(self: *const Lexicon, node: u32, reading: []const u8) ?u32 {
        const id = self.reading_ids.get(reading) orelse return null;
        return self.child(node, id);
    }

    fn isAttested(self: *const Lexicon, id: ReadingId) bool {
        return !self.unattested.contains(id);
    }

    // MARK: - Reading options

    const Scored = struct {
        list: std.ArrayList(Option) = .empty,

        fn add(self: *Scored, arena: Allocator, option: Option) !void {
            for (self.list.items) |*existing| {
                if (existing.reading != option.reading) continue;
                if (existing.cost <= option.cost) return;
                existing.* = option;
                return;
            }
            try self.list.append(arena, option);
        }
    };

    const tone_mismatch_key_cost: f64 = 5.0;
    const tone_mismatch_space_cost: f64 = 4.0;

    /// Reading options of one syllable, cheapest first (at most 16): exact
    /// 0, toneless 0.5, explicit-tone mismatch 5.0 (4.0 after Space), and with `fuzzy` the
    /// edit repairs (transpose 4, substitute/phonetic 5, insert/delete 6,
    /// generic tiers shifted by `repair_cost_offset`).
    pub fn alternatives(self: *const Lexicon, arena: Allocator, syllable: Syllable, fuzzy: bool, tone_tolerance: bool) ![]Option {
        return self.alternativesWith(arena, syllable, fuzzy, tone_tolerance, true);
    }

    /// Like `alternatives`, except `allow_unattested = false` also omits
    /// unattested exact/toneless matches (for sub-slices and neighbor probes).
    pub fn alternativesWith(self: *const Lexicon, arena: Allocator, syllable: Syllable, fuzzy: bool, tone_tolerance: bool, allow_unattested: bool) ![]Option {
        var buf: [Syllable.max_reading_bytes]u8 = undefined;
        var base_buf: [Syllable.max_reading_bytes]u8 = undefined;
        const reading = syllable.reading(&buf);
        const variants = self.toneless.get(keyboard.withoutTone(reading, &base_buf));
        var scored: Scored = .{};
        if (syllable.tone != null) {
            const exact = self.reading_ids.get(reading);
            if (exact) |id| {
                if (allow_unattested or self.isAttested(id)) try scored.add(arena, .{ .reading = id, .cost = 0, .correction = 0 });
            }
            // A tone key (ˊˇˋ˙) is a deliberate choice; Space also ends a
            // syllable before English or punctuation, so its first tone is
            // weaker evidence (ㄗˋㄩㄢˊ 字元 must not become 資源; lab notebook,
            // 2026-12-08).
            const mismatch: f64 = if (syllable.tone.? == ' ') tone_mismatch_space_cost else tone_mismatch_key_cost;
            if (tone_tolerance) if (variants) |list| for (list.items) |variant| {
                if (variant != exact and self.isAttested(variant)) try scored.add(arena, .{ .reading = variant, .cost = mismatch, .correction = 1 });
            };
        } else if (variants) |list| {
            for (list.items) |variant| {
                if (allow_unattested or self.isAttested(variant)) try scored.add(arena, .{ .reading = variant, .cost = 0.5, .correction = 0 });
            }
        }
        if (fuzzy) try self.repairs(arena, syllable, &scored);
        std.mem.sort(Option, scored.list.items, self, struct {
            fn lessThan(lexicon: *const Lexicon, x: Option, y: Option) bool {
                return if (x.cost == y.cost)
                    unicode.lessThan(lexicon.readingName(x.reading), lexicon.readingName(y.reading))
                else
                    x.cost < y.cost;
            }
        }.lessThan);
        scored.list.shrinkRetainingCapacity(@min(scored.list.items.len, self.max_alternatives));
        return scored.list.items;
    }

    const Repair = struct {
        lexicon: *const Lexicon,
        arena: Allocator,
        scored: *Scored,
        tone: ?u8,
        offset: f64,

        /// `word_only` also marks the repair as one of a valid reading.
        fn consider(r: Repair, keys: []const u8, cost_: f64, generic: bool, word_only: bool, on_valid: bool) !void {
            const cost = if (generic) cost_ + r.offset else cost_;
            var buf: [Syllable.max_reading_bytes]u8 = undefined;
            const repaired = (Syllable{ .keys = keys, .tone = r.tone }).reading(&buf);
            if (r.tone != null) {
                if (r.lexicon.reading_ids.get(repaired)) |id| {
                    if (r.lexicon.isAttested(id)) try r.scored.add(r.arena, .{ .reading = id, .cost = cost, .correction = 1, .word_only = word_only, .on_valid = on_valid or word_only });
                }
                return;
            }
            var base_buf: [Syllable.max_reading_bytes]u8 = undefined;
            const list = r.lexicon.toneless.get(keyboard.withoutTone(repaired, &base_buf)) orelse return;
            for (list.items) |variant| {
                if (r.lexicon.isAttested(variant)) try r.scored.add(r.arena, .{ .reading = variant, .cost = cost, .correction = 1, .word_only = word_only, .on_valid = on_valid or word_only });
            }
        }
    };

    fn repairs(self: *const Lexicon, arena: Allocator, syllable: Syllable, scored: *Scored) !void {
        const r: Repair = .{ .lexicon = self, .arena = arena, .scored = scored, .tone = syllable.tone, .offset = self.repair_cost_offset };
        const toneless_probe = syllable.tone == null;
        const base = syllable.keys;
        const keys = try arena.alloc(u8, base.len + 1);
        // Snapshot before phonetic confusions: neighbor/transpose/delete stay
        // gated on no zero-correction clean reading (a tone-mismatch repair
        // must not hide an invalid syllable from edit repair); brute-force
        // 37-key insertion stays gated on no base reading at all.
        const no_base = scored.list.items.len == 0;
        const clean_empty = for (scored.list.items) |o| {
            if (o.correction == 0) break false;
        } else true;
        for (base, 0..) |typed, index| {
            const personal = if (self.channel) |c| c.substitutes(typed) else &.{};
            for (keyboard.phoneticConfusions(typed)) |replacement| {
                if (channel_mod.ChannelModel.has(personal, replacement)) continue;
                @memcpy(keys[0..base.len], base);
                keys[index] = replacement;
                try r.consider(keys[0..base.len], 5, true, false, !clean_empty);
            }
            // A learned slip on a syllable that reads as typed (ㄧ for ㄅ
            // on ㄧㄠ) competes on its cost but may not land on a user
            // dictionary word: that word's weight, not the slip, would win
            // (要改 became 爆改 while the typist typed ㄧㄠ).
            for (personal) |sub| {
                @memcpy(keys[0..base.len], base);
                keys[index] = sub.intended;
                try r.consider(keys[0..base.len], sub.cost(), false, false, !clean_empty);
            }
        }
        if (clean_empty or self.repair_valid_readings) {
            const word_only = !clean_empty;
            // When the base reading is already valid and only the tone key failed
            // (`!no_base and clean_empty`), tone mismatch (cost 5) is more likely
            // than a simultaneous symbol typo, so edit repairs pay extra cost.
            const valid_base_only = !no_base and clean_empty;
            const neighbor_cost: f64 = if (valid_base_only) 6.5 else 5;
            const swap_cost: f64 = if (valid_base_only) 6 else 4;
            var ordered_buf: [3]u8 = undefined;
            if (!toneless_probe) if (keyboard.slotOrdered(base, &ordered_buf)) |ordered| {
                try r.consider(ordered, swap_cost, true, word_only, false);
            };
            for (base, 0..) |typed, index| {
                for (keyboard.neighbors(typed)) |replacement| {
                    @memcpy(keys[0..base.len], base);
                    keys[index] = replacement;
                    try r.consider(keys[0..base.len], neighbor_cost, true, word_only, false);
                }
                if (index + 1 < base.len) {
                    @memcpy(keys[0..base.len], base);
                    std.mem.swap(u8, &keys[index], &keys[index + 1]);
                    try r.consider(keys[0..base.len], swap_cost, true, word_only, false);
                }
                if (base.len > 1) {
                    @memcpy(keys[0..index], base[0..index]);
                    @memcpy(keys[index .. base.len - 1], base[index + 1 ..]);
                    var del_cost: f64 = 6;
                    // Dropping key 0 from a tone-terminated run whose leading key is
                    // itself a valid standalone syllable (e.g. partial-tone `g`+`u83`
                    // = 是+亞) erases a whole clean syllable; raise its cost so clean
                    // partial-tone splits are not shortened.
                    if (index == 0 and syllable.tone != null) {
                        var head_buf: [Syllable.max_reading_bytes]u8 = undefined;
                        const head_r = (Syllable{ .keys = base[0..1], .tone = null }).reading(&head_buf);
                        if (self.toneless.contains(head_r)) del_cost = 8;
                    }
                    try r.consider(keys[0 .. base.len - 1], del_cost, true, word_only, false);
                }
            }
        }
        // Dropped key that still spells a valid reading (toned, or isolated
        // 1-char words during toneless slip recovery).
        if (!no_base and (!toneless_probe or self.fill_slot)) {
            for (try keyboard.slotCompletions(arena, base)) |completed| {
                try r.consider(completed, 6, true, true, false);
            }
        }
        // Insertion: the most speculative class, only when no base reading exists.
        if (no_base and base.len < max_syllable_keys) {
            for (0..base.len + 1) |position| {
                for (keyboard.symbol_keys) |symbol| {
                    @memcpy(keys[0..position], base[0..position]);
                    keys[position] = symbol;
                    @memcpy(keys[position + 1 .. base.len + 1], base[position..]);
                    try r.consider(keys[0 .. base.len + 1], 6, true, false, false);
                }
            }
        }
    }

    // MARK: - Segmentation

    const Partial = struct { syllables: []const Syllable, cost: f64 };

    /// Split pending symbol keys into syllable hypotheses, cheapest first
    /// (at most 12).
    pub fn segmentations(self: *const Lexicon, arena: Allocator, keys: []const u8, fuzzy: bool, tone_tolerance: bool) ![]const []const Syllable {
        return self.segmentationsHolding(arena, keys, fuzzy, tone_tolerance, .{});
    }

    /// Divisions the typist picked inside one body (keys up to a tone, or the
    /// pending keys): rules out every syllable that divides them otherwise.
    const Held = struct {
        /// By position in the body: where the picked syllable holding that
        /// key starts and ends; empty ranges where the keys divide freely.
        syllables: []const Range = &.{},

        /// `keys` start at the run's symbol key `at`. A pick whose keys
        /// changed or that the body's end cuts no longer holds.
        fn init(arena: Allocator, splits: []const Split, at: usize, keys: []const u8) !Held {
            if (splits.len == 0) return .{};
            const out = try arena.alloc(Range, keys.len);
            @memset(out, Range.of(0, 0));
            for (splits) |split| {
                if (split.start < at or split.start + split.keys.len > at + keys.len) continue;
                var start = split.start - at;
                if (!std.mem.eql(u8, keys[start..][0..split.keys.len], split.keys)) continue;
                for (split.lens) |len| {
                    @memset(out[start..][0..len], Range.of(start, start + len));
                    start += len;
                }
            }
            return .{ .syllables = out };
        }

        fn allows(self: Held, start: usize, end: usize) bool {
            if (self.syllables.len == 0) return true;
            for (self.syllables[start..end]) |s| if (!s.isEmpty() and !s.eql(Range.of(start, end))) return false;
            return true;
        }
    };

    fn segmentationsHolding(self: *const Lexicon, arena: Allocator, keys: []const u8, fuzzy: bool, tone_tolerance: bool, held: Held) ![]const []const Syllable {
        if (keys.len == 0) {
            const out = try arena.alloc([]const Syllable, 1);
            out[0] = &.{};
            return out;
        }
        const lattice = try arena.alloc(std.ArrayList(Partial), keys.len + 1);
        for (lattice) |*l| l.* = .empty;
        try lattice[0].append(arena, .{ .syllables = &.{}, .cost = 0 });
        for (0..keys.len) |start| {
            sortPartials(lattice[start].items);
            lattice[start].shrinkRetainingCapacity(@min(lattice[start].items.len, 24));
            if (lattice[start].items.len == 0) continue;
            for (1..@min(max_syllable_keys, keys.len - start) + 1) |len| {
                if (!held.allows(start, start + len)) continue;
                const slice = keys[start .. start + len];
                const all_symbols = for (slice) |k| {
                    if (!keyboard.isSymbol(k)) break false;
                } else true;
                if (!all_symbols) continue;
                const probe = Syllable{ .keys = slice, .tone = null };
                const best: f64 = if (!fuzzy) blk: {
                    var rbuf: [Syllable.max_reading_bytes]u8 = undefined;
                    const list = self.toneless.get(probe.reading(&rbuf)) orelse continue;
                    const ok = if (len == keys.len)
                        list.items.len > 0
                    else for (list.items) |variant| {
                        if (self.isAttested(variant)) break true;
                    } else false;
                    if (!ok) continue;
                    break :blk 0.5;
                } else blk: {
                    const options = try self.alternativesWith(arena, probe, true, tone_tolerance, len == keys.len);
                    if (options.len == 0) continue;
                    break :blk options[0].cost;
                };
                const prefixes = lattice[start].items[0..@min(lattice[start].items.len, 8)];
                for (prefixes) |prefix| {
                    const syllables = try arena.alloc(Syllable, prefix.syllables.len + 1);
                    @memcpy(syllables[0..prefix.syllables.len], prefix.syllables);
                    syllables[prefix.syllables.len] = probe;
                    try lattice[start + len].append(arena, .{ .syllables = syllables, .cost = prefix.cost + best });
                    if (lattice[start + len].items.len >= 64) break;
                }
            }
        }
        const last = lattice[keys.len].items;
        sortPartials(last);
        const n = @min(last.len, 12);
        const out = try arena.alloc([]const Syllable, n);
        for (last[0..n], out) |p, *o| o.* = p.syllables;
        return out;
    }

    fn sortPartials(items: []Partial) void {
        std.mem.sort(Partial, items, {}, struct {
            fn lt(_: void, a: Partial, b: Partial) bool {
                return a.cost < b.cost;
            }
        }.lt);
    }

    /// Live conversion: how many leading pending keys to convert now.
    /// Up to the last three keys may stay raw while they can still grow
    /// into a syllable (one still being typed). With `fuzzy`, keys that
    /// cannot (ㄍㄩㄛ, ㄑㄡ) but read after one edit (below) are a typo,
    /// not a syllable in progress: the run converts whole and repair reads
    /// them, or Return would commit them raw. A longer run converts whole once its first syllable reads,
    /// with `fuzzy` also when two or more leading keys read after one
    /// substitution, transposition or dropped key: a typo in the first
    /// syllable (ㄍㄛㄖㄣ for 個人) must not leave the whole run raw, where
    /// no pick can fix it. Inserting a key does not count and a key typed
    /// three times in a row rules it out, so 注音文 stays raw (ㄏㄏㄏㄏ,
    /// ㄋㄝㄝㄝ).
    pub fn livePendingCut(self: *const Lexicon, arena: Allocator, keys: []const u8, fuzzy: bool, tone_tolerance: bool) !usize {
        if (keys.len == 0) return 0;
        const repairable = fuzzy and !stretched(keys);
        var cut = keys.len;
        while (true) : (cut -= 1) {
            if (try self.clean(arena, keys[0..cut], tone_tolerance)) {
                const tail = keys[cut..];
                if (tail.len >= 2 and repairable and !self.canGrow(tail) and
                    try self.readsAfterOneEdit(arena, tail, tone_tolerance)) return keys.len;
                return cut;
            }
            if (cut == 0 or cut == keys.len -| 3) break;
        }
        for (1..@min(max_syllable_keys, keys.len) + 1) |count| {
            if (try self.clean(arena, keys[0..count], tone_tolerance)) return keys.len;
        }
        if (repairable) for (2..@min(max_syllable_keys, keys.len) + 1) |count| {
            if (try self.readsAfterOneEdit(arena, keys[0..count], tone_tolerance)) return keys.len;
        };
        return 0;
    }

    /// Whether symbol keys are the start of some reading.
    fn canGrow(self: *const Lexicon, keys: []const u8) bool {
        if (keys.len > max_syllable_keys) return false;
        var buf: [Syllable.max_reading_bytes]u8 = undefined;
        return self.reading_prefixes.contains((Syllable{ .keys = keys, .tone = null }).reading(&buf));
    }

    /// A reading after one substitution or transposition (repair cost
    /// below 6), or after dropping one key; not after inserting one.
    fn readsAfterOneEdit(self: *const Lexicon, arena: Allocator, keys: []const u8, tone_tolerance: bool) !bool {
        const options = try self.alternativesWith(arena, .{ .keys = keys, .tone = null }, true, tone_tolerance, false);
        if (options.len > 0 and options[0].cost < 6 + self.repair_cost_offset) return true;
        if (keys.len < 3) return false;
        const shorter = try arena.alloc(u8, keys.len - 1);
        for (0..keys.len) |drop| {
            @memcpy(shorter[0..drop], keys[0..drop]);
            @memcpy(shorter[drop..], keys[drop + 1 ..]);
            if ((try self.alternativesWith(arena, .{ .keys = shorter, .tone = null }, false, tone_tolerance, false)).len > 0) return true;
        }
        return false;
    }

    /// One key three times in a row: a stretched 注音文 (ㄋㄝㄝㄝ), not a typo.
    fn stretched(keys: []const u8) bool {
        if (keys.len < 3) return false;
        for (2..keys.len) |i| if (keys[i] == keys[i - 1] and keys[i] == keys[i - 2]) return true;
        return false;
    }

    fn clean(self: *const Lexicon, arena: Allocator, keys: []const u8, tone_tolerance: bool) !bool {
        return keys.len == 0 or (try self.segmentations(arena, keys, false, tone_tolerance)).len > 0;
    }

    // MARK: - Word lists

    /// Distinct word options covering exactly `span` (best first; all for
    /// one syllable, else 16 plus up to 8 more in the typed tones).
    pub fn segmentOptions(self: *const Lexicon, arena: Allocator, syllables: []const Syllable, span: Range, fuzzy: bool, tone_tolerance: bool) ![]WordOption {
        if (span.isEmpty() or span.len() > 8 or span.end > syllables.len) return &.{};
        const options = try arena.alloc([]Option, syllables.len);
        for (span.start..span.end) |i| options[i] = try self.alternatives(arena, syllables[i], fuzzy, tone_tolerance);
        const toned = for (syllables[span.start..span.end]) |s| {
            if (s.tone != null) break true;
        } else false;
        const Found = struct { score: f64, as_typed: bool };
        var found: std.StringArrayHashMapUnmanaged(Found) = .empty;
        const Walker = struct {
            lexicon: *const Lexicon,
            arena: Allocator,
            options: []const []Option,
            span: Range,
            found: *std.StringArrayHashMapUnmanaged(Found),

            fn walk(w: @This(), node: u32, index: usize, penalty: f64, valid_repair: bool, as_typed: bool) !void {
                if (index == w.span.end) {
                    const entries = w.lexicon.nodeEntries(node, false);
                    for (0..entries.len()) |i| {
                        const entry = entries.get(w.lexicon, i);
                        if (valid_repair and entry.is_user) continue;
                        const score = entry.score - penalty;
                        const slot = try w.found.getOrPut(w.arena, entry.text);
                        if (!slot.found_existing) slot.value_ptr.* = .{ .score = score, .as_typed = as_typed };
                        slot.value_ptr.score = @max(slot.value_ptr.score, score);
                        slot.value_ptr.as_typed = slot.value_ptr.as_typed or as_typed;
                    }
                    return;
                }
                for (w.options[index]) |o| {
                    if (o.word_only and w.span.len() == 1) continue;
                    const next = w.lexicon.child(node, o.reading) orelse continue;
                    try w.walk(next, index + 1, penalty + o.cost, valid_repair or o.on_valid, as_typed and o.correction == 0);
                }
            }
        };
        try (Walker{ .lexicon = self, .arena = arena, .options = options, .span = span, .found = &found }).walk(0, span.start, 0, false, toned);
        const out = try arena.alloc(WordOption, found.count());
        for (found.keys(), found.values(), out) |text, hit, *o| o.* = .{ .text = text, .score = hit.score, .as_typed = hit.as_typed };
        std.mem.sort(WordOption, out, {}, struct {
            fn lt(_: void, a: WordOption, b: WordOption) bool {
                return if (a.score == b.score) unicode.lessThan(a.text, b.text) else a.score > b.score;
            }
        }.lt);
        if (span.len() == 1) return out;
        // Words in the typed tones stay reachable past the cut.
        var kept: usize = @min(out.len, 16);
        for (out[kept..]) |o| if (o.as_typed and kept < 24) {
            out[kept] = o;
            kept += 1;
        };
        return out[0..kept];
    }

    /// The toned readings (hyphen-joined trie path) under which `text` is a
    /// dictionary word over `span`; the cheapest path the keys admit.
    pub fn readingsOf(self: *const Lexicon, arena: Allocator, text: []const u8, syllables: []const Syllable, span: Range, fuzzy: bool, tone_tolerance: bool) !?[]const u8 {
        if (span.isEmpty() or span.len() > 8 or span.end > syllables.len) return null;
        const options = try arena.alloc([]Option, syllables.len);
        for (span.start..span.end) |i| options[i] = try self.alternatives(arena, syllables[i], fuzzy, tone_tolerance);
        var path: [8]ReadingId = undefined;
        var best_path: [8]ReadingId = undefined;
        var best: ?f64 = null;
        const Walker = struct {
            lexicon: *const Lexicon,
            options: []const []Option,
            span: Range,
            text: []const u8,
            path: *[8]ReadingId,
            best_path: *[8]ReadingId,
            best: *?f64,

            fn walk(w: @This(), node: u32, index: usize, penalty: f64) void {
                if (index == w.span.end) {
                    const entries = w.lexicon.nodeEntries(node, false);
                    const has = for (0..entries.len()) |i| {
                        if (unicode.equal(entries.get(w.lexicon, i).text, w.text)) break true;
                    } else false;
                    if (has and (w.best.* == null or penalty < w.best.*.?)) {
                        w.best.* = penalty;
                        w.best_path.* = w.path.*;
                    }
                    return;
                }
                for (w.options[index]) |o| {
                    const next = w.lexicon.child(node, o.reading) orelse continue;
                    w.path[index - w.span.start] = o.reading;
                    w.walk(next, index + 1, penalty + o.cost);
                }
            }
        };
        (Walker{ .lexicon = self, .options = options, .span = span, .text = text, .path = &path, .best_path = &best_path, .best = &best }).walk(0, span.start, 0);
        if (best == null) return null;
        var out: std.ArrayList(u8) = .empty;
        for (best_path[0..span.len()], 0..) |id, i| {
            if (i > 0) try out.append(arena, '-');
            try out.appendSlice(arena, self.readingName(id));
        }
        return out.items;
    }

    // MARK: - Composition decoding

    /// Split an invalid tone-terminated run, or a valid one with an exact
    /// dictionary-backed apical-initial split.
    fn repairComplete(self: *const Lexicon, arena: Allocator, syllable: Syllable, fuzzy: bool, tone_tolerance: bool, held: Held) ![]const []const Syllable {
        var out: std.ArrayList([]const Syllable) = .empty;
        // Swift passes no toneTolerance here: the default (true) applies.
        const whole = held.allows(0, syllable.keys.len);
        if (whole and (try self.alternatives(arena, syllable, false, true)).len > 0) {
            try out.append(arena, try one(arena, syllable));
            // An apical initial can be a complete syllable before a vowel
            // in a valid tone-closed run (十 + 五 / 屬). Explore this only
            // when an exact dictionary word supports the two syllables;
            // arbitrary char splits crowd the beam and cost every later key.
            if (!self.split_valid_tone_runs or syllable.keys.len < 2 or
                std.mem.indexOfScalar(u8, "5tgbyhn", syllable.keys[0]) == null or
                !held.allows(0, 1) or !held.allows(1, syllable.keys.len))
                return out.items;
            const head = Syllable{ .keys = syllable.keys[0..1], .tone = null };
            const tail = Syllable{ .keys = syllable.keys[1..], .tone = syllable.tone };
            const heads = try self.alternativesWith(arena, head, false, tone_tolerance, false);
            const tails = try self.alternativesWith(arena, tail, false, tone_tolerance, false);
            supported: for (heads) |h| {
                if (h.correction != 0) continue;
                const first = self.child(0, h.reading) orelse continue;
                for (tails) |t| {
                    if (t.correction != 0) continue;
                    const word = self.child(first, t.reading) orelse continue;
                    if (self.nodeEntries(word, false).len() == 0) continue;
                    try out.append(arena, try concat(arena, &.{head}, &.{tail}));
                    break :supported;
                }
            }
            return out.items;
        }
        const keys = syllable.keys;
        if (keys.len <= 1) return out.items;
        var by_tail: std.ArrayList([]const []const Syllable) = .empty;
        for (1..@min(max_syllable_keys, keys.len - 1) + 1) |tail_len| {
            if (!held.allows(keys.len - tail_len, keys.len)) continue;
            const tail = Syllable{ .keys = keys[keys.len - tail_len ..], .tone = syllable.tone };
            if ((try self.alternativesWith(arena, tail, false, tone_tolerance, false)).len == 0) continue;
            const leads = try self.segmentationsHolding(arena, keys[0 .. keys.len - tail_len], false, tone_tolerance, held);
            const options = try arena.alloc([]const Syllable, @min(leads.len, 6));
            for (leads[0..options.len], options) |lead, *o| o.* = try concat(arena, lead, &.{tail});
            try by_tail.append(arena, options);
        }
        // A genuine Bopomofo syllable has at most 3 symbol keys (initial +
        // medial + final). Keep atomic 2-3 key invalid syllables alongside
        // multi-syllable splits so single-syllable typos (u-6 -> 延, k, -> 約)
        // can repair instead of being forced into accidental 2-syllable splits.
        const keep_atomic = keys.len <= 3 and whole;
        const cap: usize = if (keep_atomic) 11 else 12;
        ranks: for (0..6) |rank| {
            for (by_tail.items) |options| {
                if (rank >= options.len) continue;
                try out.append(arena, options[rank]);
                if (out.items.len >= cap) break :ranks;
            }
        }
        var readable_lead = out.items.len > 0;
        if (out.items.len == 0) {
            if (keys.len <= max_syllable_keys and whole) try out.append(arena, try one(arena, syllable));
            const max_tail: usize = @min(3, keys.len - 1);
            for (1..max_tail + 1) |tail_len| {
                if (!held.allows(keys.len - tail_len, keys.len)) continue;
                const leads = try self.segmentationsHolding(arena, keys[0 .. keys.len - tail_len], false, tone_tolerance, held);
                if (leads.len == 0) continue;
                readable_lead = true;
                try out.append(arena, try concat(arena, leads[0], &.{.{ .keys = keys[keys.len - tail_len ..], .tone = syllable.tone }}));
            }
        }
        // A toneless run with a typo further in has no clean lead at all.
        // Live conversion already shows it repaired, so the key that ends it
        // (tone, Space, punctuation, a caret) must not turn it back into
        // Zhuyin: split it as the pending run was. `livePendingCut` keeps
        // 注音文 raw.
        if (fuzzy and !readable_lead and keys.len > 3 and try self.livePendingCut(arena, keys, true, tone_tolerance) == keys.len) {
            for (try self.segmentationsHolding(arena, keys, true, tone_tolerance, held)) |split| {
                const ended = try arena.dupe(Syllable, split);
                ended[ended.len - 1].tone = syllable.tone;
                try out.append(arena, ended);
            }
        }
        if (keep_atomic) {
            const has = for (out.items) |o| {
                if (o.len == 1 and o[0].eql(syllable)) break true;
            } else false;
            if (!has) try out.append(arena, try one(arena, syllable));
        }
        return out.items;
    }

    /// Ways to read the keys of neighboring syllables `shown` as other
    /// syllables, all clean readings, sharing none of the boundaries between
    /// them (a division that shares one is found from fewer syllables). Only
    /// the last of `shown` may carry a tone.
    pub fn otherDivisions(self: *const Lexicon, arena: Allocator, shown: []const Syllable, tone_tolerance: bool) ![]const []const Syllable {
        var keys: std.ArrayList(u8) = .empty;
        var boundaries: std.ArrayList(usize) = .empty;
        for (shown) |s| {
            try keys.appendSlice(arena, s.keys);
            try boundaries.append(arena, keys.items.len);
        }
        const Walker = struct {
            lexicon: *const Lexicon,
            arena: Allocator,
            keys: []const u8,
            boundaries: []const usize,
            tone: ?u8,
            tone_tolerance: bool,
            path: std.ArrayList(Syllable) = .empty,
            out: std.ArrayList([]const Syllable) = .empty,

            fn walk(w: *@This(), at: usize) !void {
                if (at == w.keys.len) {
                    if (w.boundaries.len == 1 and w.path.items.len == 1) return; // as shown
                    return w.out.append(w.arena, try w.arena.dupe(Syllable, w.path.items));
                }
                for (1..@min(max_syllable_keys, w.keys.len - at) + 1) |len| {
                    const end = at + len;
                    const last = end == w.keys.len;
                    if (!last and std.mem.indexOfScalar(usize, w.boundaries, end) != null) continue;
                    const s = Syllable{ .keys = w.keys[at..end], .tone = if (last) w.tone else null };
                    if ((try w.lexicon.alternativesWith(w.arena, s, false, w.tone_tolerance, false)).len == 0) continue;
                    try w.path.append(w.arena, s);
                    try w.walk(end);
                    _ = w.path.pop();
                }
            }
        };
        var walker: Walker = .{ .lexicon = self, .arena = arena, .keys = keys.items, .boundaries = boundaries.items, .tone = shown[shown.len - 1].tone, .tone_tolerance = tone_tolerance };
        try walker.walk(0);
        return walker.out.items;
    }

    fn one(arena: Allocator, syllable: Syllable) ![]const Syllable {
        const out = try arena.alloc(Syllable, 1);
        out[0] = syllable;
        return out;
    }

    fn concat(arena: Allocator, a: []const Syllable, b: []const Syllable) ![]const Syllable {
        const out = try arena.alloc(Syllable, a.len + b.len);
        @memcpy(out[0..a.len], a);
        @memcpy(out[a.len..], b);
        return out;
    }

    /// Whether the syllable's keys, put in slot order, spell a valid reading.
    pub fn slotReorderable(self: *const Lexicon, arena: Allocator, syllable: Syllable, tone_tolerance: bool) !bool {
        var buf: [3]u8 = undefined;
        const ordered = keyboard.slotOrdered(syllable.keys, &buf) orelse return false;
        const keys = try arena.dupe(u8, ordered);
        return (try self.alternativesWith(arena, .{ .keys = keys, .tone = syllable.tone }, false, tone_tolerance, false)).len > 0;
    }

    /// Left context of a run for the word model (`DecodeOptions.before`).
    pub const Before = union(enum) {
        start,
        latin,
        word: []const u8,
    };

    /// Right boundary immediately following a Zhuyin run (`DecodeOptions.after`).
    pub const After = enum {
        none,
        latin,
        punct,
    };

    /// Bounded run-level memo for `decodeSegments` when `recover == false` and
    /// `locked == null` (`mixedPass`): avoids re-decoding identical Zhuyin runs
    /// across overlapping English span hypotheses and consecutive keystrokes.
    pub const RunCache = struct {
        pub const Stamp = struct {
            fuzzy: bool = false,
            tone_tolerance: bool = false,
            repair_cost_offset: f64 = 0,
            repair_valid_readings: bool = false,
            has_channel: bool = false,
            learning_revision: u32 = 0,
            user_lex_ptr: usize = 0,
            user_lex_count: usize = 0,
            user_dict_revision: u32 = 0,

            fn eql(a: Stamp, b: Stamp) bool {
                return a.fuzzy == b.fuzzy and
                    a.tone_tolerance == b.tone_tolerance and
                    a.repair_cost_offset == b.repair_cost_offset and
                    a.repair_valid_readings == b.repair_valid_readings and
                    a.has_channel == b.has_channel and
                    a.learning_revision == b.learning_revision and
                    a.user_lex_ptr == b.user_lex_ptr and
                    a.user_lex_count == b.user_lex_count and
                    a.user_dict_revision == b.user_dict_revision;
            }
        };

        arena: std.heap.ArenaAllocator,
        map: std.StringHashMapUnmanaged([]const Candidate) = .empty,
        stamp: Stamp = .{},
        has_stamp: bool = false,
        /// Cap cached candidates per run (`0` = all; `mixedPass` sets `2` since
        /// `Hypotheses.compute` only ever inspects `decoded[0..2]`).
        max_cands_per_run: usize = 2,
        const max_entries: usize = 64;

        pub fn init(gpa: Allocator) RunCache {
            return .{ .arena = .init(gpa) };
        }

        pub fn deinit(self: *RunCache) void {
            self.arena.deinit();
        }

        pub fn clear(self: *RunCache) void {
            self.map = .empty;
            self.has_stamp = false;
            _ = self.arena.reset(.{ .retain_with_limit = 64 * 1024 });
        }

        pub fn checkStamp(self: *RunCache, stamp: Stamp) void {
            if (!self.has_stamp or !self.stamp.eql(stamp) or self.map.count() >= max_entries) {
                self.map = .empty;
                _ = self.arena.reset(.{ .retain_with_limit = 64 * 1024 });
                self.stamp = stamp;
                self.has_stamp = true;
            }
        }
    };

    /// Cross-keystroke incremental DP beam cache owned by `Session`.
    /// Persists the primary clean split's forward beam columns (`paths[0..L]`)
    /// and per-syllable `options[0..L]` across consecutive keystrokes so
    /// extending a composition only computes transitions crossing the newly
    /// added or settled-affected tail columns (`O(max_word_syllables)` instead
    /// of `O(L)`), while guaranteeing 100% bit-identical output.
    pub const BeamCache = struct {
        pub const max_syllables: usize = 64;
        const arena_retain: usize = 32 * 1024;
        const compact_stale_limit: usize = 20;

        const DecoderKey = struct {
            has_model: bool = false,
            word_model_weight: f64 = 0,
            toneless_prune_lm: f64 = 0,
            word_penalty: f64 = 0,
            learned_scale: f64 = 0,
            homophone_in_search: f64 = 0,
            committed_boundary: bool = false,
            repair_valid_readings: bool = false,
            max_alternatives: usize = 0,
            prefix_cfg: PrefixConfig = .{},

            fn eql(a: DecoderKey, b: DecoderKey) bool {
                return a.has_model == b.has_model and
                    a.word_model_weight == b.word_model_weight and
                    a.toneless_prune_lm == b.toneless_prune_lm and
                    a.word_penalty == b.word_penalty and
                    a.learned_scale == b.learned_scale and
                    a.homophone_in_search == b.homophone_in_search and
                    a.committed_boundary == b.committed_boundary and
                    a.repair_valid_readings == b.repair_valid_readings and
                    a.max_alternatives == b.max_alternatives and
                    a.prefix_cfg.eql(b.prefix_cfg);
            }
        };

        gpa: Allocator,
        arenas: [2]std.heap.ArenaAllocator,
        cur: u1 = 0,
        valid: bool = false,
        stale_cols: usize = 0,
        run_index: usize = 0,
        stamp: RunCache.Stamp = .{},
        decoder_key: DecoderKey = .{},
        before_tag: std.meta.Tag(Before) = .start,
        before_word: []const u8 = &.{},
        settled_dense: []const u32 = &.{},
        fill_mask: u64 = 0,
        syllables: []const Syllable = &.{},
        options: []const []Option = &.{},
        paths_buf: std.ArrayList(Beam) = .empty,
        paths: []Beam = &.{},
        col_max_u16: []const u32 = &.{},

        pub fn init(gpa: Allocator) BeamCache {
            return .{ .gpa = gpa, .arenas = .{ .init(gpa), .init(gpa) } };
        }

        pub fn deinit(self: *BeamCache) void {
            self.paths_buf.deinit(self.gpa);
            for (&self.arenas) |*a| a.deinit();
        }

        pub fn clear(self: *BeamCache) void {
            self.valid = false;
            self.stale_cols = 0;
            self.fill_mask = 0;
            self.syllables = &.{};
            self.options = &.{};
            self.paths_buf.clearRetainingCapacity();
            self.paths = &.{};
            self.col_max_u16 = &.{};
            self.settled_dense = &.{};
            self.before_word = &.{};
            _ = self.arenas[1 - self.cur].reset(.free_all);
            _ = self.arenas[self.cur].reset(.{ .retain_with_limit = arena_retain });
        }

        fn beforeMatches(self: *const BeamCache, before: Before) bool {
            if (self.before_tag != std.meta.activeTag(before)) return false;
            return switch (before) {
                .start, .latin => true,
                .word => |w| std.mem.eql(u8, self.before_word, w),
            };
        }

        /// Common prefix of syllables whose `options[i]` are safe to reuse.
        fn optionPrefixLen(
            self: *const BeamCache,
            run_index: usize,
            stamp: RunCache.Stamp,
            repair_valid_readings: bool,
            max_alternatives: usize,
            syllables: []const Syllable,
            fill_mask: u64,
        ) usize {
            if (!self.valid or self.run_index != run_index or !self.stamp.eql(stamp)) return 0;
            if (self.decoder_key.repair_valid_readings != repair_valid_readings or
                self.decoder_key.max_alternatives != max_alternatives) return 0;
            const lim = @min(@min(self.syllables.len, syllables.len), max_syllables);
            var k: usize = 0;
            while (k < lim and self.syllables[k].eql(syllables[k]) and
                ((self.fill_mask >> @intCast(k)) & 1) == ((fill_mask >> @intCast(k)) & 1)) : (k += 1)
            {}
            return k;
        }

        /// Exact reusable column count `reuse_k` (0..=syllables.len) for which
        /// `paths[0..reuse_k + 1]` is provably bit-identical to a fresh decode.
        fn matchBeam(
            self: *const BeamCache,
            run_index: usize,
            stamp: RunCache.Stamp,
            decoder_key: DecoderKey,
            before: Before,
            settled_dense: ?[]const u32,
            syllables: []const Syllable,
            fill_mask: u64,
            max_u16_extra: u32,
        ) usize {
            if (!self.valid or syllables.len < 2 or syllables.len > max_syllables) return 0;
            if (self.run_index != run_index) return 0;
            if (!self.stamp.eql(stamp)) return 0;
            if (!self.decoder_key.eql(decoder_key)) return 0;
            if (!self.beforeMatches(before)) return 0;
            const lim = @min(@min(self.syllables.len, syllables.len), max_syllables);
            var k: usize = 0;
            while (k < lim and self.syllables[k].eql(syllables[k]) and
                ((self.fill_mask >> @intCast(k)) & 1) == ((fill_mask >> @intCast(k)) & 1)) : (k += 1)
            {}
            if (k == 0) return 0;
            const new_d = settled_dense orelse &.{};
            if (std.mem.eql(u32, self.settled_dense, new_d)) return k;
            // Settled prefix changed: find longest common prefix `m` of old and
            // new dense arrays, then keep only columns `sk <= k` for which no
            // transition ending at `<= sk` can inspect UTF-16 offset `>= m`.
            const m_lim = @min(self.settled_dense.len, new_d.len);
            var m: usize = 0;
            while (m < m_lim and self.settled_dense[m] == new_d[m]) : (m += 1) {}
            if (m == 0) return 0;
            var sk: usize = 0;
            var max_over: usize = 0;
            while (sk < k) : (sk += 1) {
                const cmax = self.col_max_u16[sk];
                const over_s: usize = if (cmax > sk) cmax - sk else 0;
                const next_over = @max(max_over, over_s);
                if (sk + 1 + next_over + max_u16_extra > m) break;
                max_over = next_over;
            }
            return sk;
        }

        fn copyBeam(a: Allocator, src: *const Beam) !Beam {
            var dst = src.*;
            for (0..src.len) |slot| {
                dst.items[slot].text = try a.dupe(u8, src.items[slot].text);
                dst.items[slot].alignment = try a.dupe(Span, src.items[slot].alignment);
                dst.items[slot].syllables = &.{};
                dst.items[slot].runs = &.{};
                dst.items[slot].english_spans = &.{};
            }
            return dst;
        }

        fn maxU16(beam: *const Beam) u32 {
            var m: u32 = 0;
            for (0..beam.len) |slot| {
                if (beam.items[slot].utf16_len > m) m = beam.items[slot].utf16_len;
            }
            return m;
        }

        fn store(
            self: *BeamCache,
            run_index: usize,
            stamp: RunCache.Stamp,
            decoder_key: DecoderKey,
            before: Before,
            settled_dense: ?[]const u32,
            syllables: []const Syllable,
            fill_mask: u64,
            options: []const []Option,
            paths: []Beam,
            reuse_k: usize,
        ) !void {
            const new_d = settled_dense orelse &.{};
            // Exact full hit with identical settled state: nothing to update.
            if (self.valid and reuse_k == syllables.len and self.syllables.len == syllables.len and self.fill_mask == fill_mask and std.mem.eql(u32, self.settled_dense, new_d)) {
                return;
            }
            const incremental = self.valid and reuse_k > 0 and self.stale_cols < compact_stale_limit;
            const target_cur: u1 = if (incremental) self.cur else (1 - self.cur);
            if (!incremental) {
                _ = self.arenas[target_cur].reset(.{ .retain_with_limit = arena_retain });
            }
            const a = self.arenas[target_cur].allocator();
            const n = syllables.len;

            const dst_syls = try a.alloc(Syllable, n);
            const dst_opts = try a.alloc([]Option, n);
            try self.paths_buf.resize(self.gpa, n + 1);
            const dst_paths = self.paths_buf.items;
            const dst_u16 = try a.alloc(u32, n + 1);

            if (incremental) {
                @memcpy(dst_syls[0..reuse_k], self.syllables[0..reuse_k]);
                @memcpy(dst_opts[0..reuse_k], self.options[0..reuse_k]);
                @memcpy(dst_u16[0 .. reuse_k + 1], self.col_max_u16[0 .. reuse_k + 1]);
                for (reuse_k..n) |i| {
                    dst_syls[i] = .{ .keys = try a.dupe(u8, syllables[i].keys), .tone = syllables[i].tone };
                    dst_opts[i] = try a.dupe(Option, options[i]);
                }
                for (reuse_k + 1..n + 1) |c| {
                    dst_paths[c] = try copyBeam(a, &paths[c]);
                    dst_u16[c] = maxU16(&dst_paths[c]);
                }
                self.stale_cols += (self.syllables.len -| reuse_k) + 1;
            } else {
                for (0..n) |i| {
                    dst_syls[i] = .{ .keys = try a.dupe(u8, syllables[i].keys), .tone = syllables[i].tone };
                    dst_opts[i] = try a.dupe(Option, options[i]);
                }
                for (0..n + 1) |c| {
                    dst_paths[c] = try copyBeam(a, &paths[c]);
                    dst_u16[c] = maxU16(&dst_paths[c]);
                }
                self.stale_cols = 0;
            }

            const dst_dense = if (new_d.len > 0) try a.dupe(u32, new_d) else &.{};
            const dst_before_word: []const u8 = switch (before) {
                .word => |w| if (incremental and self.before_tag == .word and std.mem.eql(u8, self.before_word, w))
                    self.before_word
                else
                    try a.dupe(u8, w),
                .start, .latin => &.{},
            };

            const old_cur = self.cur;
            self.cur = target_cur;
            self.valid = true;
            self.run_index = run_index;
            self.stamp = stamp;
            self.decoder_key = decoder_key;
            self.before_tag = std.meta.activeTag(before);
            self.before_word = dst_before_word;
            self.settled_dense = dst_dense;
            self.fill_mask = fill_mask;
            self.syllables = dst_syls;
            self.options = dst_opts;
            self.paths = dst_paths;
            self.col_max_u16 = dst_u16;
            if (!incremental) {
                _ = self.arenas[old_cur].reset(.{ .retain_with_limit = arena_retain });
            }
        }
    };

    pub const SylEncEntry = syl_enc_mod.Entry;
    pub const SylEncPos = syl_enc_mod.Pos;

    fn sylEncCharLogP(pos: SylEncPos, cp: u32) f64 {
        for (pos.entries) |e| {
            if (e.cp == cp) return @floatCast(e.lp);
        }
        return @floatCast(pos.floor_lp);
    }

    fn sylEncWordLogP(scores: []const SylEncPos, start_pos: usize, text: []const u8, span_len: usize) f64 {
        if (start_pos + span_len > scores.len) return 0;
        var view = std.unicode.Utf8View.initUnchecked(text);
        var it = view.iterator();
        var sum: f64 = 0;
        var k: usize = 0;
        while (it.nextCodepoint()) |cp| : (k += 1) {
            if (k >= span_len) return 0;
            sum += sylEncCharLogP(scores[start_pos + k], cp);
        }
        return if (k == span_len) sum else 0;
    }

    fn sylEncAllowsBeyondCap(scores: []const SylEncPos, pos_idx: usize, text: []const u8) bool {
        if (pos_idx >= scores.len) return false;
        var view = std.unicode.Utf8View.initUnchecked(text);
        var it = view.iterator();
        const cp = it.nextCodepoint() orelse return false;
        if (it.nextCodepoint() != null) return false;
        const pos = scores[pos_idx];
        const lim = @min(pos.entries.len, 8);
        for (pos.entries[0..lim]) |e| {
            if (e.cp == cp) return e.lp > -6.0;
        }
        return false;
    }

    pub const DecodeOptions = struct {
        fuzzy: bool = true,
        tone_tolerance: bool = true,
        user_lexicon: ?*const UserLexicon = null,
        locked: ?*const UserLexicon = null,
        before: Before = .start,
        after: After = .none,
        recover: bool = true,
        pure_run: bool = true,
        rerank_neural: bool = true,
        rerank_electra: bool = true,
        run_cache: ?*RunCache = null,
        beam_cache: ?*BeamCache = null,
        lane_beam_cache: ?*BeamCache = null,
        variant_beam_caches: ?*[recovery_joins]BeamCache = null,
        beam_stamp: RunCache.Stamp = .{},
        beam_run_index: usize = 0,
        /// Part 84: allow toneless LM-scored pruning and top-K ordering on partial-tone runs too.
        allow_partial_toneless_search: bool = false,
        /// Part 94A: add external syllable-encoder `syl_enc_w * log_p` inside this Return search.
        use_syl_enc: bool = false,
        /// Divisions the typist picked, in order and not overlapping;
        /// `decodeSegments` hands each run its own.
        splits: []const Split = &.{},
    };

    /// Decode tone-terminated syllables plus an unsegmented pending key run.
    pub fn decodeComposition(self: *const Lexicon, arena: Allocator, complete: []const Syllable, pending: []const u8, opts: DecodeOptions) ![]Candidate {
        const tone_tolerance = opts.tone_tolerance;
        var expanded: std.ArrayList([]const Syllable) = .empty;
        var expanded_cost: std.ArrayList(f64) = .empty;
        try expanded.append(arena, &.{});
        try expanded_cost.append(arena, 0);
        const Next = struct { syllables: []const Syllable, cost: f64, order: usize };
        var symbols: usize = 0;
        for (complete) |syllable| {
            const held = try Held.init(arena, opts.splits, symbols, syllable.keys);
            const options = try self.repairComplete(arena, syllable, opts.fuzzy, tone_tolerance, held);
            symbols += syllable.keys.len;
            const chosen = if (options.len == 0) try arena.dupe([]const Syllable, &.{try one(arena, syllable)}) else options;
            const costs = try arena.alloc(f64, chosen.len);
            for (chosen, costs) |option, *c| c.* = try self.splitCost(arena, option, tone_tolerance);
            var next: std.ArrayList(Next) = .empty;
            for (expanded.items, 0..) |prefix, p| {
                for (chosen, 0..) |option, o| {
                    try next.append(arena, .{ .syllables = try concat(arena, prefix, option), .cost = expanded_cost.items[p] + costs[o], .order = next.items.len });
                }
            }
            std.mem.sort(Next, next.items, {}, struct {
                fn lt(_: void, a: Next, b: Next) bool {
                    return if (a.cost == b.cost) a.order < b.order else a.cost < b.cost;
                }
            }.lt);
            expanded.clearRetainingCapacity();
            expanded_cost.clearRetainingCapacity();
            for (next.items[0..@min(next.items.len, 12)]) |n| {
                try expanded.append(arena, n.syllables);
                try expanded_cost.append(arena, n.cost);
            }
        }
        var segment_options: []const []const Syllable = &.{&.{}};
        const held = try Held.init(arena, opts.splits, symbols, pending);
        if (pending.len > 0) {
            segment_options = try self.segmentationsHolding(arena, pending, false, tone_tolerance, held);
            if (segment_options.len == 0 and opts.fuzzy) {
                segment_options = try self.segmentationsHolding(arena, pending, true, tone_tolerance, held);
            }
            if (segment_options.len == 0) {
                return self.decode(arena, try concat(arena, complete, &.{.{ .keys = pending, .tone = null }}), opts);
            }
        }
        defer _ = self.decode_scratch.reset(.{ .retain_with_limit = 256 * 1024 });
        var run_lex = self.*;
        const head_syls = if (expanded.items.len > 0) expanded.items[0] else complete;
        const tail_syls = if (segment_options.len > 0) segment_options[0] else &.{};
        const total_syls = head_syls.len + tail_syls.len;
        if (opts.use_syl_enc and self.syl_enc_w > 0 and self.syl_enc != null and self.syl_enc_cur == null and total_syls > 0 and total_syls <= self.syl_enc.?.table.max_len) {
            const full_syls = if (tail_syls.len == 0)
                head_syls
            else if (head_syls.len == 0)
                tail_syls
            else
                try concat(arena, head_syls, tail_syls);
            if (try self.syl_enc.?.evalRun(full_syls)) |er| {
                run_lex.syl_enc_cur = er.pos;
            }
        }
        const ts_active = if (opts.allow_partial_toneless_search)
            self.tonelessPartialSearchEligible(head_syls, tail_syls, opts)
        else
            (complete.len == 0 and segment_options.len > 0 and self.tonelessSearchEligible(tail_syls, opts));
        if (ts_active) {
            run_lex.applyTonelessSearch();
            if (opts.allow_partial_toneless_search and self.rerank26_toneless_partial_nn_max > 0 and
                head_syls.len + tail_syls.len >= self.rerank26_toneless_partial_nn_min_len)
            {
                const has_toned = blk: {
                    for (head_syls) |s| if (s.tone != null) break :blk true;
                    for (tail_syls) |s| if (s.tone != null) break :blk true;
                    break :blk false;
                };
                if (has_toned) {
                    run_lex.neural_max_cands = @min(run_lex.neural_max_cands, self.rerank26_toneless_partial_nn_max);
                }
            }
        }
        var alt_cache: AltCache = .{};
        var prefix_cache: PrefixBeamCache = .{};
        var merger: Merger = .{ .lexicon = &run_lex, .arena = arena, .scratch = self.decode_scratch, .opts = opts, .by_prune = run_lex.prune_active, .prefix_cache = &prefix_cache, .alt_cache = &alt_cache };
        for (expanded.items) |prefix| {
            for (segment_options) |segmentation| {
                if (merger.budget <= 0) break;
                if (merger.by_prune and merger.budget <= 10) {
                    merger.by_prune = false;
                    std.mem.sort(Candidate, merger.merged.items, {}, struct {
                        fn lt(_: void, a: Candidate, b: Candidate) bool {
                            return candidate_mod.better(a, b);
                        }
                    }.lt);
                    run_lex.prune_active = false;
                }
                const prev_cap = run_lex.decode_clean_toneless_cap;
                const prev_tri = run_lex.toneless_prune_trigram;
                if (ts_active and merger.budget == 12) {
                    if (self.toneless_prune_cap > 0) run_lex.decode_clean_toneless_cap = self.toneless_prune_cap;
                } else {
                    // Trigram pruning runs on the primary split only so secondary
                    // splits keep fast cached bigram pruning.
                    run_lex.toneless_prune_trigram = false;
                }
                defer {
                    run_lex.decode_clean_toneless_cap = prev_cap;
                    run_lex.toneless_prune_trigram = prev_tri;
                }
                try merger.merge(try concat(arena, prefix, segmentation));
            }
        }
        // Repair track: when the best merge so far is not fully clean, also
        // decode repair-inclusive segmentations the clean track never had.
        const top_clean = if (merger.best()) |top|
            top.unresolved == 0 and top.repairs == 0
        else
            false;
        const has_clean = if (self.repair_requires_no_clean) for (merger.merged.items) |candidate| {
            if (candidate.unresolved == 0 and candidate.repairs == 0) break true;
        } else false else top_clean;
        if (opts.fuzzy and pending.len > 0 and !has_clean) {
            var clean_forms: std.StringHashMapUnmanaged(void) = .empty;
            for (segment_options) |s| try clean_forms.put(arena, try form(arena, s), {});
            var extra: usize = 0;
            for (try self.segmentationsHolding(arena, pending, true, tone_tolerance, held)) |segmentation| {
                if (extra >= 6 or merger.budget <= 0) break;
                if (clean_forms.contains(try form(arena, segmentation))) continue;
                extra += 1;
                for (expanded.items[0..@min(expanded.items.len, 3)]) |prefix| {
                    if (merger.budget <= 0) break;
                    try merger.merge(try concat(arena, prefix, segmentation));
                }
            }
        }
        if (merger.by_prune) {
            merger.by_prune = false;
            std.mem.sort(Candidate, merger.merged.items, {}, struct {
                fn lt(_: void, a: Candidate, b: Candidate) bool {
                    return candidate_mod.better(a, b);
                }
            }.lt);
        }
        run_lex.prune_active = false;
        prefix_cache.len = 0;
        _ = self.decode_scratch.reset(.{ .retain_with_limit = 256 * 1024 });
        // The experimental gate keeps all repair search off while a clean
        // candidate exists; the recovery lane is repair search too.
        if (opts.fuzzy and opts.recover and !(self.repair_requires_no_clean and has_clean))
            try run_lex.recover(arena, &merger, tone_tolerance, &alt_cache);
        if (opts.splits.len > 0) merger.dropOtherDivisions(opts.splits, symbols + pending.len);
        const out = merger.finish();
        run_lex.rerankTrigrams(out, opts.before, opts.after);
        if (opts.rerank_neural) run_lex.rerankNeural(out, opts.before, opts.after);
        if (opts.rerank_electra) run_lex.rerankElectra(out, opts.before, opts.after);
        run_lex.finalizeRecovered(out, run_lex.slipRecoveryEligible(merger.plain_split, opts));
        return out;
    }

    /// Readings joined by " " (Swift's segmentation identity).
    fn form(arena: Allocator, syllables: []const Syllable) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var buf: [Syllable.max_reading_bytes]u8 = undefined;
        for (syllables, 0..) |s, i| {
            if (i > 0) try out.append(arena, ' ');
            try out.appendSlice(arena, s.reading(&buf));
        }
        return out.items;
    }

    fn splitCost(self: *const Lexicon, arena: Allocator, option: []const Syllable, tone_tolerance: bool) !f64 {
        var total: f64 = 0;
        for (option) |syllable| {
            const opts = try self.alternativesWith(arena, syllable, false, tone_tolerance, option.len == 1);
            const best: ?f64 = if (opts.len > 0) opts[0].cost else null;
            total = total + (best orelse if (try self.slotReorderable(arena, syllable, tone_tolerance)) @as(f64, 4) else 6);
        }
        return total;
    }

    const AltCache = struct {
        const AltEntry = struct { keys: []const u8, tone: ?u8, opts: []Option };
        items: std.ArrayList(AltEntry) = .empty,

        fn get(self: *const AltCache, s: Syllable) ?[]Option {
            for (self.items.items) |e| {
                if (e.tone == s.tone and std.mem.eql(u8, e.keys, s.keys)) return e.opts;
            }
            return null;
        }
    };

    const PrefixConfig = struct {
        prune_active: bool = false,
        prune_tri: bool = false,
        cap: usize = 0,
        slip_max: i32 = 0,

        fn eql(a: PrefixConfig, b: PrefixConfig) bool {
            return a.prune_active == b.prune_active and a.prune_tri == b.prune_tri and
                a.cap == b.cap and a.slip_max == b.slip_max;
        }
    };

    const PrefixSnapshot = struct {
        syllables: []const Syllable,
        options: []const []Option,
        paths: []Beam,
    };

    const PrefixMatch = struct { snap: ?*const PrefixSnapshot = null, prefix_len: usize = 0 };

    const PrefixBeamCache = struct {
        config: PrefixConfig = .{},
        has_config: bool = false,
        snapshots: [4]PrefixSnapshot = undefined,
        len: usize = 0,

        fn bestMatch(self: *const PrefixBeamCache, syllables: []const Syllable) PrefixMatch {
            if (syllables.len < 2) return .{ .snap = null, .prefix_len = 0 };
            var best_i: ?usize = null;
            var best_k: usize = 0;
            for (self.snapshots[0..self.len], 0..) |snap, idx| {
                if (snap.syllables.len < 2) continue;
                const lim = @min(snap.syllables.len, syllables.len);
                var k: usize = 0;
                while (k < lim and snap.syllables[k].eql(syllables[k])) : (k += 1) {}
                if (k > best_k) {
                    best_k = k;
                    best_i = idx;
                }
            }
            return .{ .snap = if (best_i) |i| &self.snapshots[i] else null, .prefix_len = best_k };
        }
    };

    const Merger = struct {
        lexicon: *const Lexicon,
        arena: Allocator,
        scratch: *std.heap.ArenaAllocator,
        opts: DecodeOptions,
        merged: std.ArrayList(Candidate) = .empty,
        by_text: std.StringHashMapUnmanaged(usize) = .empty,
        unbounded: bool = false,
        by_prune: bool = false,
        budget: i32 = 12,
        /// Best score without learned picks, and the split it came from.
        plain_best: ?f64 = null,
        plain_split: []const Syllable = &.{},
        prefix_cache: ?*PrefixBeamCache = null,
        alt_cache: ?*AltCache = null,
        always_use_beam_cache: bool = false,

        fn best(m: *const Merger) ?Candidate {
            const items = m.merged.items;
            if (items.len == 0) return null;
            if (!m.unbounded and !m.by_prune) return items[0];
            var winner = items[0];
            for (items[1..]) |c| {
                if (candidate_mod.better(c, winner)) winner = c;
            }
            return winner;
        }

        /// Learned picks do not carry a candidate of another split past the
        /// split that wins without them (`learning_keeps_syllables`).
        fn finish(m: *Merger) []Candidate {
            const items = m.merged.items;
            var need_sort = m.unbounded;
            if (m.lexicon.learning_keeps_syllables and m.plain_best != null) {
                for (items) |*c| {
                    if (c.learned == 0 or sameSplit(c.syllables, m.plain_split)) continue;
                    c.score -= c.learned;
                    c.learned = 0;
                    need_sort = true;
                }
            }
            if (need_sort) std.mem.sort(Candidate, items, {}, struct {
                fn lt(_: void, a: Candidate, b: Candidate) bool {
                    return candidate_mod.better(a, b);
                }
            }.lt);
            return items;
        }

        /// Recovery joins neighbors on its own; what the typist divided stays.
        fn dropOtherDivisions(m: *Merger, splits: []const Split, symbols: usize) void {
            var kept: usize = 0;
            next: for (m.merged.items) |c| {
                if (c.recovered) for (splits) |split| {
                    if (split.start + split.keys.len <= symbols and !split.heldBy(c.syllables)) continue :next;
                };
                m.merged.items[kept] = c;
                kept += 1;
            }
            m.merged.shrinkRetainingCapacity(kept);
        }

        pub fn sameSplit(a: []const Syllable, b: []const Syllable) bool {
            if (a.len != b.len) return false;
            for (a, b) |x, y| {
                if (!std.mem.eql(u8, x.keys, y.keys) or x.tone != y.tone) return false;
            }
            return true;
        }

        fn copyToArena(arena: Allocator, c: Candidate, syllables: []const Syllable) !Candidate {
            var copy = c;
            copy.text = try arena.dupe(u8, c.text);
            copy.alignment = try arena.dupe(Span, c.alignment);
            copy.syllables = syllables;
            copy.runs = try arena.dupe(Range, c.runs);
            if (c.english_spans.len > 0) copy.english_spans = try arena.dupe(candidate_mod.EnglishSpan, c.english_spans);
            return copy;
        }

        fn merge(m: *Merger, syllables: []const Syllable) !void {
            var keep_scratch = false;
            var active_prefix: ?*PrefixBeamCache = null;
            if (m.prefix_cache) |pc| {
                const cfg: PrefixConfig = .{
                    .prune_active = m.lexicon.prune_active,
                    .prune_tri = m.lexicon.toneless_prune_trigram,
                    .cap = m.lexicon.decode_clean_toneless_cap,
                    .slip_max = m.lexicon.slip_max_repairs,
                };
                if (!pc.has_config or !pc.config.eql(cfg)) {
                    if (pc.len > 0) _ = m.scratch.reset(.{ .retain_with_limit = 256 * 1024 });
                    pc.len = 0;
                    pc.config = cfg;
                    pc.has_config = true;
                }
                if (syllables.len >= 2 and syllables.len <= 20) {
                    keep_scratch = true;
                    active_prefix = pc;
                } else {
                    if (pc.len > 0) _ = m.scratch.reset(.{ .retain_with_limit = 256 * 1024 });
                    pc.len = 0;
                }
            }
            const session_bc: ?*BeamCache = if (m.always_use_beam_cache or m.budget == 12) m.opts.beam_cache else null;
            const decoded = try m.lexicon.decodeRawCached(m.scratch.allocator(), m.arena, syllables, m.opts, active_prefix, m.alt_cache, session_bc);
            defer if (!keep_scratch) {
                _ = m.scratch.reset(.{ .retain_with_limit = 256 * 1024 });
            };
            for (decoded) |c| {
                const plain = c.score - c.learned;
                if (m.plain_best == null or plain > m.plain_best.?) {
                    m.plain_best = plain;
                    m.plain_split = syllables;
                }
            }
            try m.insert(syllables, decoded, 0, true);
            m.budget -= 1;
        }

        /// `room`: beam slots beyond `beam_width` (the recovery lane's, so
        /// its candidates never evict the decoder's own).
        fn insert(m: *Merger, syllables: []const Syllable, decoded: []const Candidate, room: usize, copy_to_arena: bool) !void {
            const syllable_count = syllables.len;
            if (syllable_count == 1 and !m.unbounded) {
                m.unbounded = true;
                for (m.merged.items, 0..) |existing, i| {
                    try m.by_text.put(m.arena, existing.text, i);
                }
            }
            if (m.unbounded) {
                for (decoded) |c| {
                    const slot = try m.by_text.getOrPut(m.arena, c.text);
                    if (slot.found_existing) {
                        const existing = &m.merged.items[slot.value_ptr.*];
                        if (candidate_mod.better(c, existing.*)) {
                            existing.* = if (copy_to_arena) try copyToArena(m.arena, c, syllables) else c;
                        }
                    } else {
                        const kept = if (copy_to_arena) try copyToArena(m.arena, c, syllables) else c;
                        slot.key_ptr.* = kept.text;
                        slot.value_ptr.* = m.merged.items.len;
                        try m.merged.append(m.arena, kept);
                    }
                }
            } else {
                // Stability per merged text, kept in step with `merged` (see `sameText`).
                const cap = beam_width + room;
                const cutoff: ?Candidate = if (m.merged.items.len >= cap) m.merged.items[cap - 1] else null;
                var stable: std.ArrayList(bool) = .empty;
                for (m.merged.items) |existing| try stable.append(m.arena, unicode.canonicalStable(existing.text));
                const bp = m.by_prune;
                for (decoded) |c| {
                    if (cutoff) |cut| {
                        if (!candBetter(c, cut, bp)) continue;
                    }
                    const c_stable = unicode.canonicalStable(c.text);
                    var skip = false;
                    for (m.merged.items, 0..) |existing, i| {
                        if (!sameText(existing.text, stable.items[i], c.text, c_stable)) continue;
                        const exist_key = if (bp) existing.prune_score else existing.score;
                        const c_key = if (bp) c.prune_score else c.score;
                        if (exist_key > c_key or (exist_key == c_key and existing.score >= c.score)) {
                            skip = true;
                        } else {
                            _ = m.merged.orderedRemove(i);
                            _ = stable.orderedRemove(i);
                        }
                        break;
                    }
                    if (skip) continue;
                    const kept = if (copy_to_arena) try copyToArena(m.arena, c, syllables) else c;
                    try m.merged.append(m.arena, kept);
                    try stable.append(m.arena, c_stable);
                }
                if (bp) {
                    std.mem.sort(Candidate, m.merged.items, {}, struct {
                        fn lt(_: void, a: Candidate, b: Candidate) bool {
                            return candBetter(a, b, true);
                        }
                    }.lt);
                } else {
                    std.mem.sort(Candidate, m.merged.items, {}, struct {
                        fn lt(_: void, a: Candidate, b: Candidate) bool {
                            return candidate_mod.better(a, b);
                        }
                    }.lt);
                }
                m.merged.shrinkRetainingCapacity(@min(m.merged.items.len, cap));
            }
        }
    };

    const recovery_room: usize = 3;
    /// Reading options per syllable in the recovery lane (`max_alternatives`).
    const recovery_alternatives = 32;
    pub const recovery_joins = 3;

    /// Recovery lane. A clean reading of the keys hides a typo that still
    /// spells valid syllables, and no pick could reach the intended text:
    /// ㄅ for ㄉ reads 比方 and never offers 地方; a stray ㄟ in ㄅㄟㄢ reads
    /// 北岸 and never offers 辦 (issue #142). Decode the winning split once
    /// more with repairs of valid readings on, and up to three variants of
    /// it with a stray key's syllable joined to its neighbor, and add the
    /// best three new readings to the list. They never rank above the
    /// current first candidate (a reading that scores higher is moved just
    /// below it, the lane shifted as a block to keep its order), rank among
    /// the rest by their own score, and come with room of their own
    /// (`recovery_room`), so no candidate of the decoder drops out.
    fn tonelessPartialSearchEligible(self: *const Lexicon, head: []const Syllable, tail: []const Syllable, opts: DecodeOptions) bool {
        if (self.toneless_prune_lm <= 0 and self.toneless_neural_max_cands == 0 and self.toneless_neural_margin <= 0) return false;
        if (self.word_model == null or self.word_model_weight <= 0 or
            !opts.pure_run or !opts.recover or
            opts.before == .latin or opts.after == .latin or
            head.len + tail.len < 4) return false;
        for (head) |s| if (s.tone == null) return true;
        for (tail) |s| if (s.tone == null) return true;
        return false;
    }

    fn tonelessSearchEligible(self: *const Lexicon, syllables: []const Syllable, opts: DecodeOptions) bool {
        if (self.toneless_prune_lm <= 0 and self.toneless_neural_max_cands == 0 and self.toneless_neural_margin <= 0) return false;
        if (self.word_model == null or self.word_model_weight <= 0 or
            !opts.pure_run or !opts.recover or
            opts.before == .latin or opts.after == .latin or
            syllables.len < 4) return false;
        for (syllables) |s| {
            if (s.tone != null) return false;
        }
        return true;
    }

    fn applyTonelessSearch(self: *Lexicon) void {
        if (self.toneless_prune_lm > 0) self.prune_active = true;
        if (self.toneless_order_enabled) self.toneless_order_active = true;
        if (self.neural_weight > 0) {
            if (self.toneless_neural_max_cands > 0) self.neural_max_cands = self.toneless_neural_max_cands;
            if (self.toneless_neural_margin > 0) self.neural_margin = self.toneless_neural_margin;
            if (self.toneless_neural_right_margin > 0) self.neural_right_margin = self.toneless_neural_right_margin;
            if (self.toneless_order_active) {
                if (self.toneless_order_nn_weight > 0) self.neural_weight = self.toneless_order_nn_weight else if (self.toneless_neural_weight > 0) self.neural_weight = self.toneless_neural_weight;
                if (self.toneless_order_nn_eos > 0) self.neural_eos_weight = self.toneless_order_nn_eos else if (self.toneless_neural_eos_weight > 0) self.neural_eos_weight = self.toneless_neural_eos_weight;
            } else {
                if (self.toneless_neural_weight > 0) self.neural_weight = self.toneless_neural_weight;
                if (self.toneless_neural_eos_weight > 0) self.neural_eos_weight = self.toneless_neural_eos_weight;
            }
        }
    }

    fn computeFillMask(self: *const Lexicon, syllables: []const Syllable) u64 {
        if (!self.slip_lane) return 0;
        var mask: u64 = 0;
        const n = @min(syllables.len, BeamCache.max_syllables);
        for (syllables[0..n], 0..) |syl, i| {
            if (loneWord(self.slip_alignment, i) and syl.keys.len < 3) {
                mask |= (@as(u64, 1) << @intCast(i));
            }
        }
        return mask;
    }

    fn slipRecoveryEligible(self: *const Lexicon, split: []const Syllable, opts: DecodeOptions) bool {
        if (!self.slip_recovery or self.word_model == null or self.word_model_weight <= 0 or
            !opts.pure_run or !opts.recover or !opts.fuzzy or
            opts.before == .latin or opts.after == .latin or
            split.len < 5) return false;
        var tones: usize = 0;
        for (split) |s| {
            tones += @intFromBool(s.tone != null);
            if (tones > 1) return false;
        }
        return true;
    }

    fn recover(self: *const Lexicon, arena: Allocator, merger: *Merger, tone_tolerance: bool, alt_cache: *AltCache) !void {
        const top = merger.best() orelse return;
        const split = merger.plain_split;
        const active = self.slipRecoveryEligible(split, merger.opts);
        var lane_lexicon = self.*;
        lane_lexicon.slip_lane = active;
        if (active) lane_lexicon.slip_max_repairs = top.repairs +| 1;
        if (active and Merger.sameSplit(top.syllables, split)) lane_lexicon.slip_alignment = top.alignment;
        lane_lexicon.repair_valid_readings = true;
        lane_lexicon.max_alternatives = recovery_alternatives;
        lane_lexicon.decode_clean_toneless_cap = decode_entries_per_node;
        var lane_opts = merger.opts;
        lane_opts.beam_cache = if (!active or self.slip_recovery_cache) merger.opts.lane_beam_cache else null;
        lane_opts.lane_beam_cache = null;
        lane_opts.variant_beam_caches = null;
        var lane: Merger = .{ .lexicon = &lane_lexicon, .arena = arena, .scratch = merger.scratch, .opts = lane_opts };
        try lane.merge(split);
        // A stray key read as a syllable of its own (ㄅㄟ|ㄢ for ㄅㄢ,
        // ㄨㄟ|ㄤ in 為昂什麼, ㄇㄣ|ㄤ˙ for ㄇㄣ˙): join it to its neighbor and
        // let the usual repair drop it. Each join is a decode of the whole
        // run, so only where the stray is likely: a one-key syllable that is
        // a final (ㄢ, ㄤ; rarely a syllable of its own, unlike 一 or 是), or
        // a syllable the winning reading leaves as a one-character word.
        // The variants need only the usual repairs: decode them at normal cost.
        var variants_lexicon = self.*;
        if (active) variants_lexicon.slip_max_repairs = top.repairs +| 1;
        variants_lexicon.decode_clean_toneless_cap = decode_entries_per_node;
        var variants_prefix: PrefixBeamCache = .{};
        var recover_opts = merger.opts;
        recover_opts.beam_cache = null;
        recover_opts.lane_beam_cache = null;
        recover_opts.variant_beam_caches = null;
        const var_caches: ?*[recovery_joins]BeamCache = if (self.slip_recovery_cache) merger.opts.variant_beam_caches else null;
        var var_used: [recovery_joins]bool = @splat(false);
        var variants: Merger = .{ .lexicon = &variants_lexicon, .arena = arena, .scratch = merger.scratch, .opts = recover_opts, .prefix_cache = &variants_prefix, .alt_cache = alt_cache, .always_use_beam_cache = var_caches != null };
        const words = if (Merger.sameSplit(top.syllables, split)) top.alignment else &.{};
        var joined: usize = 0;
        for (0..split.len -| 1) |i| {
            if (joined == recovery_joins) break;
            const a = split[i];
            const b = split[i + 1];
            if (a.tone != null or a.keys.len + b.keys.len > max_syllable_keys) continue;
            const stray = loneFinal(a) or loneFinal(b) or
                (words.len > 0 and (loneWord(words, i) or loneWord(words, i + 1)));
            if (!stray) continue;
            const one_syllable = Syllable{ .keys = try std.mem.concat(arena, u8, &.{ a.keys, b.keys }), .tone = b.tone };
            if ((try self.alternativesWith(arena, one_syllable, false, tone_tolerance, false)).len > 0) continue;
            const variant = try arena.dupe(Syllable, split[0 .. split.len - 1]);
            variant[i] = one_syllable;
            @memcpy(variant[i + 1 ..], split[i + 2 ..]);
            if (var_caches) |vcs| {
                var best_slot: usize = 0;
                var best_match: usize = 0;
                var first_unused: ?usize = null;
                var first_empty: ?usize = null;
                for (0..recovery_joins) |s| {
                    if (var_used[s]) continue;
                    if (first_unused == null) first_unused = s;
                    if (!vcs[s].valid and first_empty == null) first_empty = s;
                    const m = vcs[s].optionPrefixLen(recover_opts.beam_run_index, recover_opts.beam_stamp, variants_lexicon.repair_valid_readings, variants_lexicon.max_alternatives, variant, 0);
                    if (m > best_match) {
                        best_match = m;
                        best_slot = s;
                    }
                }
                const pick = if (best_match > 0) best_slot else (first_empty orelse first_unused.?);
                var_used[pick] = true;
                variants.opts.beam_cache = &vcs[pick];
            }
            try variants.merge(variant);
            joined += 1;
        }
        const found = try std.mem.concat(arena, Candidate, &.{ lane.finish(), variants.finish() });
        if (found.len == 0) return;
        std.mem.sort(Candidate, found, {}, struct {
            fn lt(_: void, x: Candidate, y: Candidate) bool {
                return candidate_mod.better(x, y);
            }
        }.lt);
        const promote_mode = self.word_model != null and self.word_model_weight > 0 and
            split.len >= 3 and std.math.isFinite(self.recover_promote_margin);
        var max_non_promo: f64 = -std.math.inf(f64);
        var any_non_promo = false;
        for (found) |c| {
            const promo = promote_mode and c.unresolved == 0 and c.repairs <= top.repairs +| 1 and
                ((c.syllables.len == top.syllables.len and c.utf16_len == top.utf16_len) or
                    (active and c.syllables.len + 1 == top.syllables.len and c.utf16_len + 1 == top.utf16_len));
            if (!promo) {
                any_non_promo = true;
                if (c.score > max_non_promo) max_non_promo = c.score;
            }
        }
        const shift: f64 = if (any_non_promo) @max(0, max_non_promo - top.score + 1e-3) else 0;
        var added: std.ArrayList(Candidate) = .empty;
        const merged_stable = try arena.alloc(bool, merger.merged.items.len);
        for (merger.merged.items, merged_stable) |existing, *st| st.* = unicode.canonicalStable(existing.text);
        var added_stable: [recovery_room]bool = undefined;
        for (found) |c| {
            const c_stable = unicode.canonicalStable(c.text);
            if (hasText(merger.merged.items, merged_stable, c.text, c_stable) or
                hasText(added.items, added_stable[0..added.items.len], c.text, c_stable)) continue;
            var moved = c;
            const promo = promote_mode and c.unresolved == 0 and c.repairs <= top.repairs +| 1 and
                ((c.syllables.len == top.syllables.len and c.utf16_len == top.utf16_len) or
                    (active and c.syllables.len + 1 == top.syllables.len and c.utf16_len + 1 == top.utf16_len));
            moved.recovered = true;
            moved.promotable = promo;
            if (!promo) moved.score -= shift;
            added_stable[added.items.len] = c_stable;
            try added.append(arena, moved);
            if (added.items.len == recovery_room) break;
        }
        try merger.insert(split, added.items, merger.merged.items.len -| beam_width + recovery_room, false);
    }

    /// Resolve promotable recovery candidates after trigram and neural reranking:
    /// promote when the full LM score clears `best_clean + recover_promote_margin`,
    /// otherwise clamp below `best_clean` preserving the recovery-lane invariant.
    fn finalizeRecovered(self: *const Lexicon, out: []Candidate, active: bool) void {
        var any_promotable = false;
        var best_clean: f64 = -std.math.inf(f64);
        var best_clean_len: u32 = 0;
        var any_clean = false;
        for (out) |c| {
            if (c.promotable) any_promotable = true;
            if (!c.recovered) {
                any_clean = true;
                if (c.score > best_clean) {
                    best_clean = c.score;
                    best_clean_len = c.utf16_len;
                }
            }
        }
        if (!any_promotable) return;
        if (!any_clean) {
            for (out) |*c| c.promotable = false;
            return;
        }
        const all_toned = for (out) |c| {
            if (!c.recovered) {
                break for (c.syllables) |s| {
                    if (s.tone == null) break false;
                } else true;
            }
        } else true;
        const margin = if (active) self.slip_promote_margin else self.recover_promote_margin + if (all_toned) @as(f64, 0.0) else @as(f64, 4.0);
        var max_unpromoted: f64 = -std.math.inf(f64);
        var any_unpromoted = false;
        var promoted_flags: [beam_width + recovery_room]bool = @splat(false);
        for (out, 0..) |*c, idx| {
            if (!c.recovered) continue;
            // A shorter-by-1 candidate (joined stray syllable) has one fewer
            // character log-prob term in lattice, trigram and neural scoring;
            // offset that inherent length bias so clean sentences are not shortened.
            const c_margin = margin + if (active and c.utf16_len < best_clean_len) @as(f64, 6.0) else @as(f64, 0.0);
            if (c.promotable and c.score - c_margin > best_clean) {
                c.score -= c_margin;
                c.promotable = false;
                if (idx < promoted_flags.len) promoted_flags[idx] = true;
            } else {
                c.promotable = false;
                any_unpromoted = true;
                if (c.score > max_unpromoted) max_unpromoted = c.score;
            }
        }
        if (any_unpromoted and max_unpromoted > best_clean - 1e-3) {
            const shift = max_unpromoted - (best_clean - 1e-3);
            for (out, 0..) |*c, idx| {
                if (c.recovered and !(idx < promoted_flags.len and promoted_flags[idx])) {
                    c.score -= shift;
                }
            }
        }
        std.mem.sort(Candidate, out, {}, struct {
            fn lt(_: void, a: Candidate, b: Candidate) bool {
                return candidate_mod.better(a, b);
            }
        }.lt);
    }

    fn hasText(candidates: []const Candidate, stable: []const bool, text: []const u8, text_stable: bool) bool {
        for (candidates, stable) |c, c_stable| if (sameText(c.text, c_stable, text, text_stable)) return true;
        return false;
    }

    /// A syllable of one final key (ㄢ, ㄤ, ㄟ…).
    fn loneFinal(syllable: Syllable) bool {
        return syllable.keys.len == 1 and keyboard.slot(syllable.keys[0]) == 2;
    }

    /// Whether syllable `index` is a one-syllable word of its own.
    fn loneWord(words: []const Span, index: usize) bool {
        for (words) |w| if (w.syllables.contains(index)) return w.syllables.len() == 1;
        return false;
    }

    /// Decode an ordered mixed span: Zhuyin runs convert, punctuation and
    /// Latin pass through in place.
    pub fn decodeSegments(self: *const Lexicon, arena: Allocator, segments: []const Segment, pending: []const u8, opts: DecodeOptions) ![]Candidate {
        var runs: std.ArrayList(std.ArrayList(Syllable)) = .empty;
        try runs.append(arena, .empty);
        var seps: std.ArrayList([]const u8) = .empty;
        var latin_before: std.ArrayList(bool) = .empty;
        try latin_before.append(arena, false);
        var latin_after: std.ArrayList(After) = .empty;
        for (segments) |segment| switch (segment) {
            .syllable => |s| try runs.items[runs.items.len - 1].append(arena, s),
            .punct, .latin => |mark| {
                const is_latin_word = segment == .latin and latinWord(mark);
                try latin_after.append(arena, if (is_latin_word) .latin else if (segment == .punct) .punct else .none);
                try runs.append(arena, .empty);
                try seps.append(arena, mark);
                try latin_before.append(arena, is_latin_word);
            },
        };
        try latin_after.append(arena, .none);
        const run_tops = try arena.alloc([]const Candidate, runs.items.len);
        var non_empty_runs: usize = 0;
        var single_syllable_run = false;
        var key_buf: std.ArrayList(u8) = .empty;
        for (runs.items, 0..) |run, index| {
            const trailing = index == runs.items.len - 1;
            var run_opts = opts;
            run_opts.pure_run = seps.items.len == 0;
            run_opts.before = if (index == 0) opts.before else if (latin_before.items[index]) .latin else .start;
            run_opts.after = if (trailing) opts.after else latin_after.items[index];
            run_opts.beam_cache = if (trailing) opts.beam_cache else null;
            run_opts.lane_beam_cache = if (trailing) opts.lane_beam_cache else null;
            run_opts.variant_beam_caches = if (trailing) opts.variant_beam_caches else null;
            run_opts.beam_run_index = index;
            if (opts.splits.len > 0) {
                var own: std.ArrayList(Split) = .empty;
                for (opts.splits) |split| if (split.run == index) try own.append(arena, split);
                run_opts.splits = own.items;
            }
            var pins: ?UserLexicon = null;
            if (opts.locked) |locked| pins = try locked.pinsForRun(index);
            defer if (pins) |*p| p.deinit();
            run_opts.locked = if (pins) |*p| p else null;
            const run_pending = if (trailing) pending else &.{};
            const syl_enc_here = opts.use_syl_enc and self.syl_enc_w > 0 and (self.syl_enc_cur != null or self.syl_enc != null);
            const can_cache = opts.run_cache != null and !run_opts.recover and run_opts.locked == null and run_opts.splits.len == 0 and run_opts.before != .word and !syl_enc_here;
            var tops: []const Candidate = &.{};
            var cache_hit = false;
            if (can_cache) {
                key_buf.clearRetainingCapacity();
                const flags: u8 = @as(u8, @intFromBool(run_opts.pure_run)) |
                    (@as(u8, @intFromBool(run_opts.rerank_neural)) << 1) |
                    (@as(u8, @intFromBool(run_opts.before == .latin)) << 2) |
                    (@as(u8, @backingInt(run_opts.after)) << 3) |
                    (@as(u8, @intFromBool(run_opts.rerank_electra)) << 5);
                try key_buf.append(arena, flags);
                for (run.items) |s| {
                    try key_buf.append(arena, @intCast(s.keys.len));
                    try key_buf.appendSlice(arena, s.keys);
                    try key_buf.append(arena, s.tone orelse 0);
                }
                try key_buf.append(arena, 0xFF);
                try key_buf.appendSlice(arena, run_pending);
                if (opts.run_cache.?.map.get(key_buf.items)) |hit| {
                    tops = hit;
                    cache_hit = true;
                }
            }
            if (!cache_hit) {
                const decoded_run = try self.decodeComposition(arena, run.items, run_pending, run_opts);
                tops = decoded_run;
                if (can_cache and decoded_run.len <= beam_width + recovery_room) {
                    const rc = opts.run_cache.?;
                    if (rc.map.count() < RunCache.max_entries) {
                        const ca = rc.arena.allocator();
                        const keep_n = if (rc.max_cands_per_run > 0) @min(decoded_run.len, rc.max_cands_per_run) else decoded_run.len;
                        if (ca.dupe(u8, key_buf.items)) |kcopy| {
                            if (ca.alloc(Candidate, keep_n)) |ccopy| {
                                var ok = true;
                                for (decoded_run[0..keep_n], ccopy) |c, *dst| {
                                    dst.* = c.deepCopy(ca) catch {
                                        ok = false;
                                        break;
                                    };
                                }
                                if (ok) rc.map.put(ca, kcopy, ccopy) catch {};
                            } else |_| {}
                        } else |_| {}
                    }
                }
            }
            run_tops[index] = if (tops.len == 0) try arena.dupe(Candidate, &.{Candidate.empty()}) else tops;
            if (run.items.len > 0 or (trailing and pending.len > 0)) {
                non_empty_runs += 1;
                if (run_tops[index].len > beam_width) single_syllable_run = true;
            }
        }
        const keep_all = non_empty_runs == 1 and single_syllable_run;
        const base = try arena.alloc(Candidate, run_tops.len);
        for (run_tops, base) |tops, *b| b.* = tops[0];
        var out: std.ArrayList(Candidate) = .empty;
        try out.append(arena, try render(arena, base, seps.items));
        var room: usize = 0;
        outer: for (run_tops, 0..) |tops, index| {
            for (tops) |t| room += @intFromBool(t.recovered);
            const limit = if (keep_all) tops.len else @min(tops.len, beam_width + recovery_room);
            for (tops[1..limit]) |alt| {
                const picks = try arena.dupe(Candidate, base);
                picks[index] = alt;
                try out.append(arena, try render(arena, picks, seps.items));
                if (!keep_all and out.items.len >= 64) break :outer;
            }
        }
        std.mem.sort(Candidate, out.items, {}, struct {
            fn lt(_: void, a: Candidate, b: Candidate) bool {
                return candidate_mod.better(a, b);
            }
        }.lt);
        // The recovery lane's candidates come with room of their own.
        return if (keep_all) out.items else out.items[0..@min(out.items.len, @as(usize, beam_width) + @min(room, recovery_room))];
    }

    fn render(arena: Allocator, picks: []const Candidate, seps: []const []const u8) !Candidate {
        var text: std.ArrayList(u8) = .empty;
        var utf16_len: u32 = 0;
        var score: f64 = 0;
        var repairs_: i32 = 0;
        var unresolved: i32 = 0;
        var alignment: std.ArrayList(Span) = .empty;
        var syllables: std.ArrayList(Syllable) = .empty;
        var runs: std.ArrayList(Range) = .empty;
        var syl_base: u32 = 0;
        var recovered = false;
        for (picks, 0..) |pick, index| {
            recovered = recovered or pick.recovered;
            const char_base = utf16_len;
            for (pick.alignment) |span| {
                try alignment.append(arena, .{
                    .syllables = .{ .start = span.syllables.start + syl_base, .end = span.syllables.end + syl_base },
                    .chars = .{ .start = span.chars.start + char_base, .end = span.chars.end + char_base },
                    .node = span.node,
                    .lm = span.lm,
                });
            }
            const consumed: u32 = if (pick.alignment.len > 0) pick.alignment[pick.alignment.len - 1].syllables.end else 0;
            try runs.append(arena, .{ .start = syl_base, .end = syl_base + consumed });
            syl_base += consumed;
            try syllables.appendSlice(arena, pick.syllables);
            try text.appendSlice(arena, pick.text);
            utf16_len += pick.utf16_len;
            score += pick.score;
            repairs_ += pick.repairs;
            unresolved += pick.unresolved;
            if (index < seps.len) {
                try text.appendSlice(arena, seps[index]);
                utf16_len += unicode.utf16Len(seps[index]);
            }
        }
        return .{
            .text = text.items,
            .utf16_len = utf16_len,
            .score = score,
            .repairs = repairs_,
            .unresolved = unresolved,
            .alignment = alignment.items,
            .syllables = syllables.items,
            .runs = runs.items,
            .recovered = recovered,
        };
    }

    fn decodeRaw(self: *const Lexicon, arena: Allocator, syllables: []const Syllable, opts: DecodeOptions) ![]Candidate {
        return self.decodeRawCached(arena, arena, syllables, opts, null, null, null);
    }

    fn decodeRawCached(self: *const Lexicon, arena: Allocator, alt_arena: Allocator, syllables: []const Syllable, opts: DecodeOptions, prefix_cache: ?*PrefixBeamCache, alt_cache: ?*AltCache, session_bc: ?*BeamCache) ![]Candidate {
        if (syllables.len == 0) return &.{};
        const syl_enc_len_ok = if (self.syl_enc != null)
            (self.syl_enc_cur != null and syllables.len == self.syl_enc_cur.?.len)
        else
            (self.syl_enc_cur != null and syllables.len <= self.syl_enc_cur.?.len);
        const syl_enc_active = opts.use_syl_enc and self.syl_enc_w > 0 and syl_enc_len_ok;
        const use_pc = if (syl_enc_active) null else prefix_cache;
        const use_bc = if (syl_enc_active) null else session_bc;
        const fill_mask = self.computeFillMask(syllables);
        const match: PrefixMatch = if (use_pc) |pc| pc.bestMatch(syllables) else .{};
        const bc_opt_k: usize = if ((self.slip_recovery_cache or !self.slip_lane) and self.channel == null and (!self.slip_lane or syllables.len <= BeamCache.max_syllables))
            (if (use_bc) |bc| bc.optionPrefixLen(opts.beam_run_index, opts.beam_stamp, self.repair_valid_readings, self.max_alternatives, syllables, fill_mask) else 0)
        else
            0;
        const options = try arena.alloc([]Option, syllables.len);
        var search = self.*;
        for (syllables, options, 0..) |syllable, *out, i| {
            if (match.snap) |snap| if (i < match.prefix_len) {
                out.* = snap.options[i];
                continue;
            };
            if (i < bc_opt_k) {
                out.* = session_bc.?.options[i];
                continue;
            }
            // A missing key may itself leave a valid bare reading. Only
            // probe slot completions on isolated 1-char words in the winning split.
            search.fill_slot = self.slip_lane and loneWord(self.slip_alignment, i) and syllable.keys.len < 3;
            if (!search.fill_slot) if (alt_cache) |ac| {
                if (ac.get(syllable)) |hit| {
                    out.* = hit;
                    continue;
                }
                const computed = try search.alternatives(alt_arena, syllable, opts.fuzzy, opts.tone_tolerance);
                try ac.items.append(alt_arena, .{ .keys = syllable.keys, .tone = syllable.tone, .opts = computed });
                out.* = computed;
                continue;
            };
            out.* = try search.alternatives(arena, syllable, opts.fuzzy, opts.tone_tolerance);
        }
        search.fill_slot = false;
        return search.decodeOptionsCached(arena, syllables, options, opts.user_lexicon, opts.locked, opts.before, use_pc, match.snap, match.prefix_len, use_bc, opts.beam_run_index, opts.beam_stamp, opts.use_syl_enc);
    }

    /// Top candidates for syllables, best first.
    pub fn decode(self: *const Lexicon, arena: Allocator, syllables: []const Syllable, opts: DecodeOptions) ![]Candidate {
        var run_lex = self.*;
        const ts_active = self.tonelessSearchEligible(syllables, opts);
        if (ts_active) {
            run_lex.applyTonelessSearch();
            if (self.toneless_prune_cap > 0) run_lex.decode_clean_toneless_cap = self.toneless_prune_cap;
        }
        const out = try run_lex.decodeRaw(arena, syllables, opts);
        if (run_lex.prune_active) {
            std.mem.sort(Candidate, out, {}, struct {
                fn lt(_: void, a: Candidate, b: Candidate) bool {
                    return candidate_mod.better(a, b);
                }
            }.lt);
            run_lex.prune_active = false;
        }
        run_lex.rerankTrigrams(out, opts.before, opts.after);
        if (opts.rerank_neural) run_lex.rerankNeural(out, opts.before, opts.after);
        if (opts.rerank_electra) run_lex.rerankElectra(out, opts.before, opts.after);
        return out;
    }

    /// A latin separator that reads as a word or number (not spaces alone).
    fn latinWord(mark: []const u8) bool {
        for (mark) |c| if (std.ascii.isAlphanumeric(c)) return true;
        return false;
    }

    /// Canonical text equality, by bytes when both texts are known to be
    /// canonically stable (`unicode.canonicalStable`): the decoder's texts
    /// nearly always are, and its dedupes compare them by the thousand.
    fn sameText(a: []const u8, a_stable: bool, b: []const u8, b_stable: bool) bool {
        if (a_stable and b_stable) {
            // Same-length texts in one beam share their head and differ
            // near the end: look there first.
            if (a.len != b.len) return false;
            if (a.len >= 8 and std.mem.readInt(u64, a[a.len - 8 ..][0..8], .little) != std.mem.readInt(u64, b[b.len - 8 ..][0..8], .little)) return false;
            return std.mem.eql(u8, a, b);
        }
        return unicode.equal(a, b);
    }

    fn candBetter(a: Candidate, b: Candidate, by_prune: bool) bool {
        if (!by_prune) return candidate_mod.better(a, b);
        if (a.prune_score != b.prune_score) return a.prune_score > b.prune_score;
        return candidate_mod.better(a, b);
    }

    fn lessThanConcat(prefix: []const u8, word: []const u8, b: []const u8) bool {
        const pn = @min(prefix.len, b.len);
        const ord1 = std.mem.order(u8, prefix[0..pn], b[0..pn]);
        if (ord1 != .eq) return ord1 == .lt;
        if (b.len <= prefix.len) return false;
        return std.mem.order(u8, word, b[prefix.len..]) == .lt;
    }

    const Beam = struct {
        items: [beam_width]Candidate = undefined,
        /// Sorted rank -> slot index in `items` (avoids memmoving 128B Candidates).
        order: [beam_width]u8 = undefined,
        /// Cached sort key (`prune_score` or `score`) in sorted rank order.
        keys: [beam_width]f64 = undefined,
        /// Per slot: its text is canonically stable (see `sameText`).
        stable: [beam_width]bool = undefined,
        /// Per slot: `items[slot].text.len` cached beside metadata.
        text_lens: [beam_width]u32 = undefined,
        len: usize = 0,
        by_prune: bool = false,

        inline fn atPtr(beam: *const Beam, rank: usize) *const Candidate {
            return &beam.items[beam.order[rank]];
        }

        inline fn atStable(beam: *const Beam, rank: usize) bool {
            return beam.stable[beam.order[rank]];
        }

        inline fn admits(beam: *const Beam, key: f64) bool {
            return beam.len < beam_width or key >= beam.keys[beam_width - 1];
        }

        /// Zero-allocation pre-check for `prefix ++ word` before calling `extend`.
        /// Provably returns false only when `add` would drop the candidate.
        fn mayInsertConcat(beam: *const Beam, prefix_text: []const u8, word: []const u8, p_stable: bool, w_stable: bool, score: f64, prune_score: f64) bool {
            const key = if (beam.by_prune) prune_score else score;
            const n = beam.len;
            if (n == beam_width) {
                const last_key = beam.keys[beam_width - 1];
                if (key < last_key) return false;
                if (key == last_key) {
                    const last = &beam.items[beam.order[beam_width - 1]];
                    if (beam.by_prune) {
                        if (score < last.score) return false;
                        if (score == last.score and !lessThanConcat(prefix_text, word, last.text)) return false;
                    } else {
                        if (!lessThanConcat(prefix_text, word, last.text)) return false;
                    }
                }
            }
            if (!(p_stable and w_stable)) return true;
            const total_len: u32 = @intCast(prefix_text.len + word.len);
            for (0..n) |rank| {
                const slot = beam.order[rank];
                if (beam.text_lens[slot] != total_len or !beam.stable[slot]) continue;
                const et = beam.items[slot].text;
                if (!std.mem.eql(u8, et[prefix_text.len..], word)) continue;
                if (!std.mem.eql(u8, et[0..prefix_text.len], prefix_text)) continue;
                const exist_key = beam.keys[rank];
                if (exist_key > key or (exist_key == key and beam.items[slot].score >= score)) return false;
                return true;
            }
            return true;
        }

        fn add(beam: *Beam, candidate: Candidate, stable: bool) void {
            const bp = beam.by_prune;
            const cand_key = if (bp) candidate.prune_score else candidate.score;
            var free_slot: ?u8 = null;
            for (0..beam.len) |rank| {
                const slot = beam.order[rank];
                const existing = &beam.items[slot];
                if (beam.stable[slot] and stable and beam.text_lens[slot] != candidate.text.len) continue;
                if (!sameText(existing.text, beam.stable[slot], candidate.text, stable)) continue;
                const exist_key = beam.keys[rank];
                if (exist_key > cand_key or (exist_key == cand_key and existing.score >= candidate.score)) return;
                free_slot = slot;
                std.mem.copyForwards(u8, beam.order[rank .. beam.len - 1], beam.order[rank + 1 .. beam.len]);
                std.mem.copyForwards(f64, beam.keys[rank .. beam.len - 1], beam.keys[rank + 1 .. beam.len]);
                beam.len -= 1;
                break;
            }
            var position = beam.len;
            for (0..beam.len) |rank| {
                const exist_key = beam.keys[rank];
                if (cand_key > exist_key or (cand_key == exist_key and candBetter(candidate, beam.items[beam.order[rank]], bp))) {
                    position = rank;
                    break;
                }
            }
            if (position == beam_width) return;
            const slot: u8 = free_slot orelse if (beam.len < beam_width) @intCast(beam.len) else beam.order[beam_width - 1];
            const last: usize = @min(beam.len, beam_width - 1);
            std.mem.copyBackwards(u8, beam.order[position + 1 .. last + 1], beam.order[position..last]);
            std.mem.copyBackwards(f64, beam.keys[position + 1 .. last + 1], beam.keys[position..last]);
            beam.items[slot] = candidate;
            beam.stable[slot] = stable;
            beam.text_lens[slot] = @intCast(candidate.text.len);
            beam.order[position] = slot;
            beam.keys[position] = cand_key;
            beam.len = last + 1;
        }
    };

    const State = struct {
        node: u32,
        penalty: f64,
        repairs: i32,
        depth: u8,
        readings: [max_word_syllables]ReadingId,
        learning_tones_match: bool = true,
        /// Some syllable is a repair of a reading that was already valid.
        valid_repair: bool = false,
    };

    /// Learned keys omit tones, but an explicit tone must still constrain
    /// their bonus. Key repairs with the requested tone remain learnable.
    fn learningToneMatches(syllable: Syllable, reading: []const u8) bool {
        const key = syllable.tone orelse return true;
        const mark = keyboard.tone(key) orelse return true;
        if (mark.len > 0) return std.mem.endsWith(u8, reading, mark);
        // First tone has no mark; every other tone ends in U+02xx (CB xx).
        return reading.len < 2 or reading[reading.len - 2] != 0xcb;
    }

    fn addUnbounded(arena: Allocator, items: *std.ArrayList(Candidate), by_text: *std.StringHashMapUnmanaged(usize), candidate: Candidate) !void {
        const slot = try by_text.getOrPut(arena, candidate.text);
        if (slot.found_existing) {
            const existing = &items.items[slot.value_ptr.*];
            if (candidate_mod.better(candidate, existing.*)) existing.* = candidate;
        } else {
            slot.value_ptr.* = items.items.len;
            try items.append(arena, candidate);
        }
    }

    const no_unit = std.math.maxInt(u32);

    /// Settled units by offset in an array (`no_unit` where none), for the
    /// per-character lookups of every (entry, prefix); null when an offset
    /// is too large to index, and the map is used as before. Negative
    /// offsets never match (texts start at 0).
    fn denseUnits(arena: Allocator, units: std.AutoHashMapUnmanaged(i64, u16)) !?[]const u32 {
        var end: i64 = 0;
        var it = units.iterator();
        while (it.next()) |e| end = @max(end, e.key_ptr.* + 1);
        if (end > 1 << 16) return null;
        const dense = try arena.alloc(u32, @intCast(end));
        @memset(dense, no_unit);
        it = units.iterator();
        while (it.next()) |e| if (e.key_ptr.* >= 0) {
            dense[@intCast(e.key_ptr.*)] = e.value_ptr.*;
        };
        return dense;
    }

    /// Pins (`locked`) resolved once per dictionary span instead of once per
    /// (entry, prefix). Settled pins make `locked` non-empty on nearly every
    /// key, and a non-empty `locked` lifts the per-node entry cap, so the
    /// old per-entry `contains`/`hasPin` calls formatted and hashed the same
    /// keys hundreds of times per span. Same answers, same order.
    const PinLookup = struct {
        locked: *const UserLexicon,
        /// Keys holding '@': the only keys `hasPin`'s suffix rule can match.
        at_keys: []const AtKey,
        /// Every key is canonically stable, so a key canonically equal to a
        /// stable "N@readings" is byte-equal to it.
        stable: bool,
        has_plain_keys: bool,
        has_non_positional_at: bool,
        max_at_offset: u32,
        /// Per span: the texts of `span` and `input` (`contains`) and every
        /// map `hasPin(span|input)` would consult past the entry cap.
        exact: ?*const user_lexicon.Texts = null,
        beyond: std.ArrayList(*const user_lexicon.Texts) = .empty,
        /// Per prefix: the positional maps "len@span" and "len@input".
        positional_span: [beam_width]?*const user_lexicon.Texts = @splat(null),
        positional_input: [beam_width]?*const user_lexicon.Texts = @splat(null),
        any_active: bool = false,

        const AtKey = struct { key: []const u8, texts: *const user_lexicon.Texts };

        fn isAllDigits(s: []const u8) bool {
            if (s.len == 0) return false;
            for (s) |ch| if (ch < '0' or ch > '9') return false;
            return true;
        }

        fn init(arena: Allocator, locked: *const UserLexicon) !PinLookup {
            var at_keys: std.ArrayList(AtKey) = .empty;
            var stable = true;
            var has_plain_keys = false;
            var has_non_positional_at = false;
            var max_at_offset: u32 = 0;
            for (locked.entries.keys(), locked.entries.values()) |key, *texts| {
                // Settled character pins ("@0", "@1", ...) are already indexed in
                // `settled_dense`/`settled_units` and never match Bopomofo readings
                // or positional "N@readings" keys.
                if (key.len >= 2 and key[0] == '@' and isAllDigits(key[1..])) continue;
                stable = stable and unicode.canonicalStable(key);
                if (std.mem.indexOfScalar(u8, key, '@')) |at| {
                    try at_keys.append(arena, .{ .key = key, .texts = texts });
                    if (std.fmt.parseInt(u32, key[0..at], 10)) |off| {
                        if (off > max_at_offset) max_at_offset = off;
                    } else |_| {
                        has_non_positional_at = true;
                    }
                } else {
                    has_plain_keys = true;
                }
            }
            return .{
                .locked = locked,
                .at_keys = at_keys.items,
                .stable = stable,
                .has_plain_keys = has_plain_keys,
                .has_non_positional_at = has_non_positional_at,
                .max_at_offset = max_at_offset,
            };
        }

        fn canMatchFrom(p: *const PinLookup, min_prefix_u16: u32) bool {
            if (p.has_plain_keys or p.has_non_positional_at) return true;
            if (p.at_keys.len == 0) return false;
            return min_prefix_u16 <= p.max_at_offset;
        }

        /// `hasPin`'s suffix rule: a key "…@readings".
        fn suffixPins(p: *PinLookup, arena: Allocator, readings: []const u8) !bool {
            var found = false;
            for (p.at_keys) |k| {
                if (k.key.len > readings.len and k.key[k.key.len - readings.len - 1] == '@' and std.mem.endsWith(u8, k.key, readings)) {
                    try p.beyond.append(arena, k.texts);
                    found = true;
                }
            }
            return found;
        }

        fn positional(p: *const PinLookup, arena: Allocator, key: *std.ArrayList(u8), readings: []const u8, possible: bool, prefixes: []const Candidate, out: *[beam_width]?*const user_lexicon.Texts) !bool {
            var any = false;
            for (prefixes, 0..) |prefix, i| {
                out[i] = null;
                if (!possible) continue;
                key.clearRetainingCapacity();
                try key.print(arena, "{d}@{s}", .{ prefix.utf16_len, readings });
                const hit = p.locked.entries.getPtr(key.items);
                out[i] = hit;
                if (hit != null) any = true;
            }
            return any;
        }

        /// Resolve every lookup one span makes. `input` is the captured
        /// input's key (only kept when `locked` is non-empty).
        fn forSpan(p: *PinLookup, arena: Allocator, key: *std.ArrayList(u8), span: []const u8, input: []const u8, nonempty: bool, prefixes: []const Candidate) !void {
            p.exact = p.locked.entries.getPtr(span);
            p.beyond.clearRetainingCapacity();
            var span_suffix = true;
            var input_suffix = true;
            if (nonempty) {
                if (p.exact) |t| try p.beyond.append(arena, t);
                if (p.locked.entries.getPtr(input)) |t| try p.beyond.append(arena, t);
                span_suffix = try p.suffixPins(arena, span);
                input_suffix = try p.suffixPins(arena, input);
            }
            // A positional key that matches is byte-equal to "N@span" when
            // everything is stable, and then also a suffix match.
            const any_span = try p.positional(arena, key, span, span_suffix or !p.stable or !unicode.canonicalStable(span), prefixes, &p.positional_span);
            const other = !std.mem.eql(u8, span, input);
            const any_input = try p.positional(arena, key, input, other and (input_suffix or !p.stable or !unicode.canonicalStable(input)), prefixes, &p.positional_input);
            p.any_active = p.exact != null or any_span or any_input;
        }

        fn anyBeyond(p: *const PinLookup, text: []const u8) bool {
            for (p.beyond.items) |t| if (t.contains(text)) return true;
            return false;
        }
    };

    /// Decode with caller-supplied reading options per syllable.
    pub fn decodeOptions(self: *const Lexicon, arena: Allocator, syllables: []const Syllable, options: []const []Option, user_lexicon_: ?*const UserLexicon, locked: ?*const UserLexicon, before: Before) ![]Candidate {
        return self.decodeOptionsCached(arena, syllables, options, user_lexicon_, locked, before, null, null, 0, null, 0, .{}, false);
    }

    fn decodeOptionsCached(
        self: *const Lexicon,
        arena: Allocator,
        syllables: []const Syllable,
        options: []const []Option,
        user_lexicon_: ?*const UserLexicon,
        locked: ?*const UserLexicon,
        before: Before,
        prefix_cache: ?*PrefixBeamCache,
        reuse_snap: ?*const PrefixSnapshot,
        reuse_k_in: usize,
        session_bc: ?*BeamCache,
        beam_run_index: usize,
        beam_stamp: RunCache.Stamp,
        use_syl_enc: bool,
    ) ![]Candidate {
        if (syllables.len == 0 or options.len != syllables.len) return &.{};
        const context_rules = if (user_lexicon_) |u| try u.contextRules(arena) else null;
        const settled_units = if (locked) |l| try l.settledUnits(arena) else null;
        const settled_dense = if (settled_units) |units| try denseUnits(arena, units) else null;
        const locked_nonempty = if (locked) |l| !l.isEmpty() else false;
        const user_nonempty = if (user_lexicon_) |u| !u.isEmpty() else false;
        const no_boost = !user_nonempty and !locked_nonempty and context_rules == null and settled_dense == null and settled_units == null;
        const single = syllables.len == 1;
        var single_items: std.ArrayList(Candidate) = .empty;
        var single_index: std.StringHashMapUnmanaged(usize) = .empty;
        // Word model: histories resolved once per span start, targets once per entry.
        const model: ?word_model.Table = if (self.word_model != null and self.word_model_weight > 0) self.word_model.? else null;
        const use_prune = !single and self.prune_active and model != null and self.toneless_prune_lm > 0;
        const prune_alpha: f64 = if (use_prune) self.toneless_prune_lm else self.word_model_weight;
        const prune_tri: ?trigram_lm.Table = if (use_prune and self.toneless_prune_trigram and self.rerank_model == null)
            model.?.trigramTable()
        else
            null;
        var pins: ?PinLookup = if (locked) |l| try PinLookup.init(arena, l) else null;
        const has_explicit_pins = if (pins) |p|
            (p.has_plain_keys or p.has_non_positional_at or p.at_keys.len > 0)
        else
            false;
        const syl_enc_len_ok = if (self.syl_enc != null)
            (self.syl_enc_cur != null and syllables.len == self.syl_enc_cur.?.len)
        else
            (self.syl_enc_cur != null and syllables.len <= self.syl_enc_cur.?.len);
        const syl_enc_active = use_syl_enc and self.syl_enc_w > 0 and syl_enc_len_ok;
        const syl_enc_offset: usize = if (syl_enc_active) self.syl_enc_cur.?.len - syllables.len else 0;
        const bc_eligible = session_bc != null and !syl_enc_active and !single and !has_explicit_pins and (settled_units == null or settled_dense != null) and syllables.len <= BeamCache.max_syllables and (self.slip_recovery_cache or !self.slip_lane) and self.channel == null;
        const fill_mask = self.computeFillMask(syllables);
        const bc_key: BeamCache.DecoderKey = .{
            .has_model = model != null,
            .word_model_weight = self.word_model_weight,
            .toneless_prune_lm = self.toneless_prune_lm,
            .word_penalty = self.word_penalty,
            .learned_scale = self.learned_scale,
            .homophone_in_search = if (self.homophone != null) self.homophone_in_search else 0,
            .committed_boundary = self.committed_boundary,
            .repair_valid_readings = self.repair_valid_readings,
            .max_alternatives = self.max_alternatives,
            .prefix_cfg = .{
                .prune_active = self.prune_active,
                .prune_tri = self.toneless_prune_trigram,
                .cap = self.decode_clean_toneless_cap,
                .slip_max = self.slip_max_repairs,
            },
        };
        var reuse_k: usize = if (!single and reuse_snap != null) @min(reuse_k_in, syllables.len) else 0;
        var reuse_src_paths: ?[]Beam = if (reuse_k > 0) reuse_snap.?.paths else null;
        var bc_reuse_k: usize = 0;
        if (bc_eligible) {
            bc_reuse_k = session_bc.?.matchBeam(beam_run_index, beam_stamp, bc_key, before, settled_dense, syllables, fill_mask, self.maxEntryU16Extra());
            if (bc_reuse_k > reuse_k) {
                reuse_k = bc_reuse_k;
                reuse_src_paths = session_bc.?.paths;
            }
        }
        var paths = try arena.alloc(Beam, syllables.len + 1);
        if (reuse_k > 0) {
            @memcpy(paths[0 .. reuse_k + 1], reuse_src_paths.?[0 .. reuse_k + 1]);
            for (paths[reuse_k + 1 ..]) |*beam| beam.* = .{ .by_prune = use_prune };
        } else {
            for (paths) |*beam| beam.* = .{ .by_prune = use_prune };
            paths[0].add(Candidate.empty(), true);
        }
        var states: std.ArrayList(State) = .empty;
        var next: std.ArrayList(State) = .empty;
        var span_key: std.ArrayList(u8) = .empty;
        var pin_key: std.ArrayList(u8) = .empty;
        var input_key: std.ArrayList(u8) = .empty;
        var previous_words: [beam_width][]const u8 = undefined;
        var prefixes_for_pins: [beam_width]Candidate = undefined;
        const unk_id: u32 = if (model) |m| m.unknownId() else Entry.no_lm_id;
        var model_history: [beam_width]u32 = undefined;
        var uniq_h: [beam_width]u32 = undefined;
        var hist_slot: [beam_width]u8 = undefined;
        var uniq_tri_h2: [beam_width]u32 = undefined;
        var uniq_tri_h1: [beam_width]u32 = undefined;
        var uniq_tri_ctx: [beam_width]?trigram_lm.Table.CtxHandle = @splat(null);
        var tri_slot: [beam_width]u8 = undefined;
        const no_tri_slot: u8 = 255;
        // Models built with a `<latin>` symbol (tools/word_lm.py) start a run
        // that follows English or digits there; older models keep sentence
        // start. A committed word the model has no record of keeps sentence
        // start too: its UNK history says less than `<s>` does.
        const first_history: ?u32 = if (model) |m| switch (before) {
            .start => null,
            .latin => if (m.knows("<latin>")) m.history("<latin>") else null,
            .word => |w| if (w.len > 0 and m.knows(w)) m.history(w) else null,
        } else null;
        // After a committed word, the chance it ended a sentence
        // (`committed_boundary`): first words mix in P(w | <s>) by it.
        const boundary: ?f64 = if (model) |m| (if (self.committed_boundary and before == .word and first_history != null)
            m.conditional(first_history.?, m.target("</s>"))
        else
            null) else null;
        const start_history: u32 = if (model) |m| m.history("") else 0;
        const start_from: usize = if (reuse_k == syllables.len)
            syllables.len
        else if (reuse_k > 0)
            reuse_k -| (max_word_syllables - 1)
        else
            0;
        for (start_from..syllables.len) |start| {
            const beam_start = &paths[start];
            if (beam_start.len == 0) continue;
            const prefix_count = beam_start.len;
            if (start >= reuse_k) {
                // Unresolved: the raw reading stands in, at a heavy cost.
                var raw_buf: [Syllable.max_reading_bytes]u8 = undefined;
                const raw = syllables[start].reading(&raw_buf);
                const raw_stable = unicode.canonicalStable(raw);
                const raw_units = unicode.utf16Len(raw);
                const raw_history: u32 = if (model) |m| m.history(raw) else 0;
                for (0..prefix_count) |index| {
                    const prefix = beam_start.atPtr(index);
                    const prefix_stable = beam_start.atStable(index);
                    const raw_key = (if (use_prune) prefix.prune_score else prefix.score) - 100;
                    if (single) {
                        try addUnbounded(arena, &single_items, &single_index, try extendWithUnits(arena, prefix.*, raw, raw_units, prefix.score - 100, prefix.repairs, prefix.unresolved + 1, start, start + 1, Span.no_node, Span.no_lm));
                    } else if (paths[start + 1].admits(raw_key)) {
                        var raw_candidate = try extendWithUnits(arena, prefix.*, raw, raw_units, prefix.score - 100, prefix.repairs, prefix.unresolved + 1, start, start + 1, Span.no_node, Span.no_lm);
                        raw_candidate.lm_history = raw_history;
                        raw_candidate.prune_score = prefix.prune_score - 100;
                        paths[start + 1].add(raw_candidate, prefix_stable and raw_stable);
                    }
                }
            }
            var start_meta_ready = false;
            var max_prefix_score: f64 = -std.math.inf(f64);
            var min_prefix_u16_saved: u32 = 0;
            var same_prefix_u16 = false;
            var pins_active = false;
            var settled_possible = false;
            var start_need_span_key = false;

            states.clearRetainingCapacity();
            try states.append(arena, .{ .node = 0, .penalty = 0, .repairs = 0, .depth = 0, .readings = undefined });
            for (start..@min(syllables.len, start + max_word_syllables)) |end| {
                const skip_emit = end < reuse_k;
                if (!skip_emit and !start_meta_ready) {
                    start_meta_ready = true;
                    if (context_rules != null or self.homophoneInSearch()) {
                        for (0..prefix_count) |i| {
                            const prefix = beam_start.atPtr(i);
                            previous_words[i] = "";
                            if (prefix.alignment.len == 0) continue;
                            const last = prefix.alignment[prefix.alignment.len - 1];
                            if (last.chars.end > prefix.utf16_len) continue;
                            previous_words[i] = try unicode.utf16Slice(arena, prefix.text, last.chars.start, last.chars.end);
                        }
                    }
                    max_prefix_score = beam_start.keys[0];
                    var min_prefix_u16: u32 = std.math.maxInt(u32);
                    var max_prefix_u16: u32 = 0;
                    for (0..prefix_count) |i| {
                        const prefix = beam_start.atPtr(i);
                        if (prefix.utf16_len < min_prefix_u16) min_prefix_u16 = prefix.utf16_len;
                        if (prefix.utf16_len > max_prefix_u16) max_prefix_u16 = prefix.utf16_len;
                    }
                    min_prefix_u16_saved = min_prefix_u16;
                    same_prefix_u16 = min_prefix_u16 == max_prefix_u16;
                    pins_active = locked_nonempty and if (pins) |*p| p.canMatchFrom(min_prefix_u16) else false;
                    if (pins_active) {
                        for (0..prefix_count) |i| prefixes_for_pins[i] = beam_start.atPtr(i).*;
                    }
                    settled_possible = if (settled_dense) |dense|
                        min_prefix_u16 < dense.len
                    else
                        settled_units != null;
                    start_need_span_key = user_nonempty or pins_active or context_rules != null;
                    if (model) |m| {
                        var uniq_h_n: usize = 0;
                        var uniq_tri_n: usize = 0;
                        for (0..prefix_count) |i| {
                            const prefix = beam_start.atPtr(i);
                            const first = prefix.alignment.len == 0;
                            const h = if (first and first_history != null)
                                first_history.?
                            else if (first or prefix.alignment[prefix.alignment.len - 1].chars.end > prefix.utf16_len)
                                m.history("")
                            else
                                prefix.lm_history;
                            model_history[i] = h;
                            var hs: usize = uniq_h_n;
                            for (uniq_h[0..uniq_h_n], 0..) |uh, ui| {
                                if (uh == h) {
                                    hs = ui;
                                    break;
                                }
                            }
                            if (hs == uniq_h_n) {
                                uniq_h[uniq_h_n] = h;
                                uniq_h_n += 1;
                            }
                            hist_slot[i] = @intCast(hs);
                            if (prune_tri) |tri| {
                                if (first) {
                                    tri_slot[i] = no_tri_slot;
                                } else {
                                    const spans = prefix.alignment;
                                    const h2: u32 = if (spans.len == 1)
                                        (first_history orelse start_history)
                                    else blk: {
                                        const prev = spans[spans.len - 2].lm;
                                        break :blk if (prev == Span.no_lm) unk_id else prev;
                                    };
                                    var ts: usize = uniq_tri_n;
                                    for (0..uniq_tri_n) |ti| {
                                        if (uniq_tri_h2[ti] == h2 and uniq_tri_h1[ti] == h) {
                                            ts = ti;
                                            break;
                                        }
                                    }
                                    if (ts == uniq_tri_n) {
                                        uniq_tri_h2[uniq_tri_n] = h2;
                                        uniq_tri_h1[uniq_tri_n] = h;
                                        uniq_tri_ctx[uniq_tri_n] = tri.resolveCtx(h2, h);
                                        uniq_tri_n += 1;
                                    }
                                    tri_slot[i] = @intCast(ts);
                                }
                            }
                        }
                    }
                }
                if (!skip_emit and pins_active) {
                    input_key.clearRetainingCapacity();
                    try candidate_mod.appendKey(&input_key, arena, syllables[start .. end + 1]);
                }
                next.clearRetainingCapacity();
                for (states.items) |state| {
                    if (!self.hasChildren(state.node)) continue;
                    for (options[end]) |option| {
                        if (state.repairs + option.correction > self.slip_max_repairs) continue;
                        const child_node = self.child(state.node, option.reading) orelse continue;
                        var grown = State{ .node = child_node, .penalty = state.penalty + option.cost, .repairs = state.repairs + option.correction, .depth = state.depth + 1, .readings = state.readings };
                        grown.learning_tones_match = if (user_nonempty or context_rules != null)
                            (state.learning_tones_match and learningToneMatches(syllables[end], self.readingName(option.reading)))
                        else
                            true;
                        grown.valid_repair = state.valid_repair or option.on_valid;
                        grown.readings[state.depth] = option.reading;
                        try next.append(arena, grown);
                        if (skip_emit) continue;
                        if (option.word_only and end == start) continue;
                        // Single-syllable inputs ARE homophone browsing: walk
                        // the full node. Longer spans pay per extra entry.
                        const entries = self.nodeEntries(child_node, end == start and syllables[start].tone == null);
                        const entry_len = entries.len();
                        // An inner trie node (a word's leading syllables) holds no words.
                        if (entry_len == 0) continue;
                        const cap: usize = if (syllables.len == 1)
                            entry_len
                        else if (model != null and end == start and option.correction == 0)
                            (if (syllables[start].tone != null) decode_clean_single_cap else self.decode_clean_toneless_cap)
                        else
                            decode_entries_per_node;
                        if (start_need_span_key) {
                            span_key.clearRetainingCapacity();
                            for (grown.readings[0..grown.depth]) |id| {
                                const s = span_key.items.len;
                                try span_key.appendSlice(arena, self.readingName(id));
                                span_key.shrinkRetainingCapacity(s + keyboard.withoutTone(span_key.items[s..], span_key.items[s..]).len);
                            }
                        }
                        const rules: ?[]const user_lexicon.ContextRule = if (grown.learning_tones_match) (if (context_rules) |cr| (if (cr.get(span_key.items)) |list| list.items else null) else null) else null;
                        if (pins_active) try pins.?.forSpan(arena, &pin_key, span_key.items, input_key.items, true, prefixes_for_pins[0..prefix_count]);
                        const span_pins_active = pins_active and pins.?.any_active;
                        const span_no_boost = no_boost or (!user_nonempty and rules == null and !settled_possible and !span_pins_active);
                        const span_settled_only = !span_no_boost and !user_nonempty and rules == null and !span_pins_active and settled_possible and settled_dense != null and same_prefix_u16;
                        const edge_penalty = state.penalty + option.cost + self.word_penalty;
                        const dest_beam = &paths[end + 1];
                        for (0..entry_len) |rank| {
                            // The cap trims the beam, never a user's pick (or Part 94A encoder top single-char).
                            if (rank >= cap) {
                                if (!pins_active and !(syl_enc_active and end == start)) break;
                                // Nothing past the cap is pinned: the rest would all be skipped.
                                if (!(syl_enc_active and end == start) and pins.?.beyond.items.len == 0) break;
                            }
                            const entry = entries.get(self, rank);
                            if (grown.valid_repair and entry.is_user) continue;
                            const enc_keep = syl_enc_active and end == start and sylEncAllowsBeyondCap(self.syl_enc_cur.?, syl_enc_offset + start, entry.text);
                            if (rank >= cap and !enc_keep and !(pins_active and pins.?.anyBeyond(entry.text))) continue;
                            const enc_bonus: f64 = if (syl_enc_active)
                                self.syl_enc_w * sylEncWordLogP(self.syl_enc_cur.?, syl_enc_offset + start, entry.text, end - start + 1)
                            else
                                0;
                            if (span_no_boost and !single and !self.homophoneInSearch()) {
                                const mono_upper = if (model != null)
                                    @max(entry.score, (1 - prune_alpha) * entry.score) + 1e-9
                                else
                                    entry.score;
                                if (!dest_beam.admits(max_prefix_score + mono_upper - edge_penalty)) break;
                                if (model != null and entry.lm == unk_id and
                                    !dest_beam.admits(max_prefix_score + entry.score + enc_bonus + 1e-9 - edge_penalty)) continue;
                            }
                            const entry_ceiling: f64 = (if (model != null)
                                (if (entry.lm == unk_id)
                                    entry.score
                                else
                                    @max(entry.score, (1 - prune_alpha) * entry.score)) + 1e-9
                            else
                                entry.score) + enc_bonus;
                            var common_settled_boost: f64 = 0;
                            if (span_settled_only) {
                                const dense = settled_dense.?;
                                var offset: usize = min_prefix_u16_saved;
                                var it = Utf16Iterator{ .text = entry.text };
                                var hits: f64 = 0;
                                while (it.next()) |unit| : (offset += 1) {
                                    if (offset >= dense.len) break;
                                    if (dense[offset] == unit) hits += 1;
                                }
                                common_settled_boost = hits * user_lexicon.pin_bonus;
                                if (!single and !self.homophoneInSearch() and
                                    !dest_beam.admits(max_prefix_score + entry_ceiling - edge_penalty + common_settled_boost)) continue;
                            }
                            const legacy_pinned = if (span_pins_active) (if (pins.?.exact) |t| t.contains(entry.text) else false) else false;
                            const learned: f64 = if (user_nonempty and grown.learning_tones_match and (end > start or syllables.len == 1))
                                user_lexicon_.?.bonus(span_key.items, entry.text)
                            else
                                0;
                            var target_id: ?u32 = null;
                            var entry_stable: ?bool = null;
                            var entry_units: ?u32 = null;
                            var entry_bi: [beam_width]f64 = undefined;
                            var entry_bi_mask: u16 = 0;
                            var entry_tri: [beam_width]f64 = undefined;
                            var entry_tri_mask: u16 = 0;
                            for (0..prefix_count) |index| {
                                const prefix = beam_start.atPtr(index);
                                if (prefix.repairs + grown.repairs > self.slip_max_repairs) continue;
                                var boost: f64 = 0;
                                if (span_settled_only) {
                                    boost = common_settled_boost;
                                } else if (!span_no_boost) {
                                    var pinned = legacy_pinned;
                                    // Positional picks ("len@readings") name the span or the
                                    // captured input, which can differ from this repaired path.
                                    if (!pinned and span_pins_active) {
                                        if (pins.?.positional_span[index]) |t| pinned = t.contains(entry.text);
                                        if (!pinned) if (pins.?.positional_input[index]) |t| {
                                            pinned = t.contains(entry.text);
                                        };
                                    }
                                    var contextual: f64 = 0;
                                    if (rules) |list| {
                                        for (list) |rule| {
                                            if (unicode.equal(rule.text, entry.text) and unicode.equal(rule.previous, previous_words[index])) {
                                                contextual = rule.bonus;
                                                break;
                                            }
                                        }
                                    }
                                    var settled_hits: f64 = 0;
                                    if (settled_possible) {
                                        if (settled_dense) |dense| {
                                            var offset: usize = prefix.utf16_len;
                                            var it = Utf16Iterator{ .text = entry.text };
                                            while (it.next()) |unit| : (offset += 1) {
                                                if (offset >= dense.len) break;
                                                if (dense[offset] == unit) settled_hits += 1;
                                            }
                                        } else if (settled_units) |units| {
                                            var offset: i64 = prefix.utf16_len;
                                            var it = Utf16Iterator{ .text = entry.text };
                                            while (it.next()) |unit| : (offset += 1) {
                                                if (units.get(offset)) |want| {
                                                    if (want == unit) settled_hits += 1;
                                                }
                                            }
                                        }
                                    }
                                    const pin_term: f64 = if (pinned) user_lexicon.pin_bonus else 0;
                                    boost = self.learned_scale * (learned + contextual) + pin_term + settled_hits * user_lexicon.pin_bonus;
                                }
                                const pkey = beam_start.keys[index];
                                if (!single and !self.homophoneInSearch() and
                                    !dest_beam.admits(pkey + entry_ceiling - edge_penalty + boost))
                                {
                                    // `prefixes` is sorted by key descending; with constant boost, no later prefix can pass.
                                    if (span_no_boost or span_settled_only) break;
                                    continue;
                                }
                                var language_score = entry.score;
                                var prune_lang = entry.score;
                                if (model) |m| {
                                    if (target_id == null) target_id = if (entry.lm != Entry.no_lm_id) entry.lm else m.target(entry.text);
                                    if (target_id.? == unk_id) {
                                        language_score = entry.score;
                                        prune_lang = entry.score;
                                    } else {
                                        const hs = hist_slot[index];
                                        const hbit: u16 = @as(u16, 1) << @intCast(hs);
                                        const log_p = if ((entry_bi_mask & hbit) != 0)
                                            entry_bi[hs]
                                        else blk: {
                                            const h_id = model_history[index];
                                            const lp = if (boundary != null and start == 0)
                                                fmath.log(m.conditional(h_id, target_id.?) + boundary.? * m.conditional(start_history, target_id.?))
                                            else if (self.word_model_cache) |cache|
                                                cache.logConditional(m, h_id, target_id.?)
                                            else
                                                fmath.log(m.conditional(h_id, target_id.?));
                                            entry_bi[hs] = lp;
                                            entry_bi_mask |= hbit;
                                            break :blk lp;
                                        };
                                        language_score = entry.score + self.word_model_weight * (log_p - entry.score);
                                        if (use_prune) {
                                            const lm_lp = if (prune_tri) |tri| blk_tri: {
                                                const ts = tri_slot[index];
                                                if (ts == no_tri_slot) break :blk_tri log_p;
                                                const tbit: u16 = @as(u16, 1) << @intCast(ts);
                                                if ((entry_tri_mask & tbit) != 0) break :blk_tri entry_tri[ts];
                                                const v = tri.logTriWithCtx(uniq_tri_ctx[ts], target_id.?, log_p);
                                                entry_tri[ts] = v;
                                                entry_tri_mask |= tbit;
                                                break :blk_tri v;
                                            } else log_p;
                                            prune_lang = entry.score + prune_alpha * (lm_lp - entry.score);
                                        }
                                    }
                                }
                                if (self.homophoneInSearch() and previous_words[index].len > 0)
                                    language_score += self.homophone_in_search * self.homophone.?.bonus(previous_words[index], entry.text);
                                const score = prefix.score + language_score + enc_bonus - edge_penalty + boost;
                                const prune_score = if (use_prune) prefix.prune_score + prune_lang + enc_bonus - edge_penalty + boost else score;
                                if (!single) {
                                    if (!dest_beam.admits(if (use_prune) prune_score else score)) continue;
                                    if (entry_stable == null) entry_stable = unicode.canonicalStable(entry.text);
                                    const p_stable = beam_start.atStable(index);
                                    if (!dest_beam.mayInsertConcat(prefix.text, entry.text, p_stable, entry_stable.?, score, prune_score)) continue;
                                }
                                if (entry_units == null) entry_units = unicode.utf16Len(entry.text);
                                var grown_candidate = try extendWithUnits(arena, prefix.*, entry.text, entry_units.?, score, prefix.repairs + state.repairs + option.correction, prefix.unresolved, start, end + 1, child_node, target_id orelse Span.no_lm);
                                grown_candidate.learned = prefix.learned + learned;
                                grown_candidate.prune_score = prune_score;
                                if (model) |m| {
                                    grown_candidate.lm_history = if (entry.text.len == 0) m.history("") else target_id.?;
                                }
                                if (single) {
                                    try addUnbounded(arena, &single_items, &single_index, grown_candidate);
                                } else {
                                    dest_beam.add(grown_candidate, beam_start.atStable(index) and entry_stable.?);
                                }
                            }
                        }
                    }
                }
                // Cheapest 32 partial words, arrival order on ties (stable).
                std.mem.sort(State, next.items, {}, struct {
                    fn lessThan(_: void, x: State, y: State) bool {
                        return x.penalty < y.penalty;
                    }
                }.lessThan);
                std.mem.swap(std.ArrayList(State), &states, &next);
                states.shrinkRetainingCapacity(@min(states.items.len, max_states));
                if (states.items.len == 0) break;
            }
        }
        var snap_syls = syllables;
        var snap_opts = options;
        if (bc_eligible) {
            const bc = session_bc.?;
            if (bc.store(beam_run_index, beam_stamp, bc_key, before, settled_dense, syllables, fill_mask, options, paths, bc_reuse_k)) |_| {
                paths = bc.paths;
                snap_syls = bc.syllables;
                snap_opts = bc.options;
            } else |_| {
                bc.valid = false;
            }
        }
        if (!single) if (prefix_cache) |pc| {
            if (pc.len < pc.snapshots.len) {
                pc.snapshots[pc.len] = .{ .syllables = snap_syls, .options = snap_opts, .paths = paths };
                pc.len += 1;
            }
        };
        const out_len = if (single) single_items.items.len else paths[syllables.len].len;
        if (single) {
            std.mem.sort(Candidate, single_items.items, {}, struct {
                fn lt(_: void, a: Candidate, b: Candidate) bool {
                    return candidate_mod.better(a, b);
                }
            }.lt);
        }
        const out = try arena.alloc(Candidate, out_len);
        const runs = try arena.alloc(Range, 1);
        runs[0] = Range.of(0, syllables.len);
        if (single) {
            for (single_items.items, out) |c, *o| {
                o.* = c;
                o.syllables = syllables;
                o.runs = runs;
            }
        } else {
            const final_beam = &paths[syllables.len];
            for (0..out_len) |rank| {
                var c = final_beam.items[final_beam.order[rank]];
                c.syllables = syllables;
                c.runs = runs;
                out[rank] = c;
            }
        }
        if (self.homophone != null and !(self.word_model != null and self.word_model_weight > 0) and !self.homophoneInSearch()) self.rerankHomophones(arena, out);
        return out;
    }

    /// Re-scores the top-`beam_width` candidates with a Kneser-Ney word
    /// trigram model (either a separate `rerank_model` or the trigrams inside
    /// an MSTL `word_model`), replacing the lattice's bigram LM contribution
    /// `w * S_lattice` with `w * S_trigram` (plus optional `rerank_eos_weight`
    /// term, default 0). Keeps the recovery-lane invariant: a candidate with
    /// more repairs than the current top-1 (or flagged `recovered`) never
    /// moves above top-1.
    fn rerankTrigrams(self: *const Lexicon, out: []Candidate, before: Before, after: After) void {
        if (out.len < 2 or self.word_model == null or self.word_model_weight <= 0) return;
        const lat = self.word_model.?;
        const same_bigram = self.rerank_model == null;
        const tri = self.rerank_model orelse (lat.trigramTable() orelse return);
        const w = self.word_model_weight;
        const w_eos = self.rerank_eos_weight;
        const want_after_latin = after == .latin and tri.knows("<latin>");
        const want_after_punct = after == .punct;
        if (same_bigram and w_eos == 0 and !want_after_latin and !want_after_punct and out[0].syllables.len <= 1) return;

        const lat_first_h: ?u32 = switch (before) {
            .start => null,
            .latin => if (lat.knows("<latin>")) lat.history("<latin>") else null,
            .word => |bw| if (bw.len > 0 and lat.knows(bw)) lat.history(bw) else null,
        };
        const lat_boundary: ?f64 = if (self.committed_boundary and before == .word and lat_first_h != null)
            lat.conditional(lat_first_h.?, lat.target("</s>"))
        else
            null;
        const lat_start_h: u32 = lat.history("");

        const tri_first_h: ?u32 = switch (before) {
            .start => null,
            .latin => if (tri.knows("<latin>")) tri.historyId("<latin>") else null,
            .word => |bw| if (bw.len > 0 and tri.knows(bw)) tri.historyId(bw) else null,
        };
        const tri_bos: u32 = @intCast(tri.bos);
        const tri_eos: u32 = @intCast(tri.eos);
        const tri_latin: u32 = if (want_after_latin) tri.targetId("<latin>") else 0;
        const lat_unk: u32 = lat.unknownId();
        const triBi = struct {
            fn f(t: trigram_lm.Table, l: word_model.Table, h: u32, target: u32) f64 {
                return if (t.m_bi > 0) t.biConditional(h, target) else l.conditional(h, target);
            }
        }.f;
        const triProb = struct {
            fn f(t: trigram_lm.Table, l: word_model.Table, w1: u32, w2: u32, w3: u32) f64 {
                return t.triConditionalWithBi(w1, w2, w3, triBi(t, l, w2, w3));
            }
        }.f;
        const tri_boundary: ?f64 = if (self.committed_boundary and before == .word and tri_first_h != null)
            triBi(tri, lat, tri_first_h.?, tri_eos)
        else
            null;

        const top_rep = for (out) |c| {
            if (!c.recovered) break c.repairs;
        } else out[0].repairs;
        var best_eligible: f64 = -std.math.inf(f64);
        var best_before_right: f64 = -std.math.inf(f64);
        var min_eligible: f64 = std.math.inf(f64);
        var any_eligible = false;
        var any_right = false;
        var max_guarded: f64 = -std.math.inf(f64);
        var any_guarded = false;
        var max_tail: f64 = -std.math.inf(f64);
        var any_tail = false;
        var best_orig_eligible: f64 = -std.math.inf(f64);
        const separate_rec_lift = self.toneless_order_active and !self.toneless_order_apply_recovered;

        for (out, 0..) |*c, idx| {
            const guarded = (c.recovered and !c.promotable) or (!c.recovered and c.repairs > top_rep);
            if (guarded) {
                any_guarded = true;
                if (c.score > max_guarded) max_guarded = c.score;
                continue;
            }
            if (!c.promotable and idx >= beam_width) {
                any_tail = true;
                if (c.score > max_tail) max_tail = c.score;
                continue;
            }
            if (!c.recovered) any_eligible = true;
            const spans = c.alignment;
            var base_score = c.score;
            var orig_score = c.score;
            const order_adj = self.toneless_order_active and (!c.recovered or self.toneless_order_apply_recovered);
            if (spans.len > 0 and !(same_bigram and w_eos == 0 and !want_after_latin and !want_after_punct and !order_adj and spans.len == 1)) {
                var lat_h: u32 = lat_first_h orelse lat_start_h;
                var tri_prev2: u32 = tri_first_h orelse tri_bos;
                var tri_prev1: u32 = tri_bos;
                var s_lat: f64 = 0;
                var s_tri: f64 = 0;
                var s_entry_adj: f64 = 0;
                const w_lat_e = 1.0 - w;
                const d_uni = self.toneless_order_uni - w_lat_e;
                const d_rp = self.toneless_order_rp - w_lat_e;
                var p0_same: f64 = 0;
                var p0_new: f64 = 0;
                var use_mix_second = false;
                var cur_u16: u32 = 0;
                var cur_byte: usize = 0;
                for (spans, 0..) |span, wi| {
                    if (span.node == Span.no_node) {
                        const word_text = utf16SpanSlice(c.text, span.chars.start, span.chars.end, &cur_u16, &cur_byte);
                        // Raw unresolved syllable: lattice added -100 (no word-LM term)
                        // and advanced history to the raw text.
                        lat_h = lat.history(word_text);
                        const rh = tri.historyId(word_text);
                        if (wi == 0) {
                            tri_prev1 = rh;
                            use_mix_second = false;
                        } else {
                            tri_prev2 = tri_prev1;
                            tri_prev1 = rh;
                        }
                        continue;
                    }
                    const need_text = order_adj or span.lm == Span.no_lm or !same_bigram;
                    const word_text = if (need_text) utf16SpanSlice(c.text, span.chars.start, span.chars.end, &cur_u16, &cur_byte) else "";
                    const lat_wid = if (span.lm != Span.no_lm) span.lm else lat.target(word_text);
                    const tri_wid = if (same_bigram) lat_wid else tri.targetId(word_text);
                    const empty_word = span.chars.isEmpty();
                    if (lat_wid == lat_unk) {
                        lat_h = if (empty_word) lat_start_h else lat_wid;
                        if (wi == 0) {
                            tri_prev1 = tri_wid;
                            use_mix_second = false;
                        } else {
                            tri_prev2 = tri_prev1;
                            tri_prev1 = tri_wid;
                        }
                        continue;
                    }
                    if (order_adj and !empty_word) {
                        if (self.spanEntryScore(span.node, span.syllables.len() == 1, word_text)) |e_sc| {
                            if (d_uni == d_rp) {
                                s_entry_adj += d_uni * e_sc;
                            } else {
                                const best_u = self.bestWordScore(word_text, e_sc);
                                const rp = e_sc - best_u;
                                s_entry_adj += d_uni * best_u + d_rp * rp;
                            }
                        }
                    }
                    const lat_lp = if (wi == 0 and lat_boundary != null)
                        fmath.log(lat.conditional(lat_first_h.?, lat_wid) + lat_boundary.? * lat.conditional(lat_start_h, lat_wid))
                    else if (self.word_model_cache) |cache|
                        cache.logConditional(lat, lat_h, lat_wid)
                    else
                        fmath.log(lat.conditional(lat_h, lat_wid));
                    s_lat += lat_lp;
                    lat_h = if (empty_word) lat_start_h else lat_wid;

                    const tri_lp = if (wi == 0) blk: {
                        if (tri_boundary) |b_tri| {
                            p0_same = triBi(tri, lat, tri_first_h.?, tri_wid);
                            p0_new = b_tri * triBi(tri, lat, tri_bos, tri_wid);
                            use_mix_second = (p0_same + p0_new) > 0;
                            tri_prev1 = tri_wid;
                            break :blk fmath.log(p0_same + p0_new);
                        } else {
                            tri_prev1 = tri_wid;
                            break :blk fmath.log(triBi(tri, lat, tri_prev2, tri_wid));
                        }
                    } else if (wi == 1 and use_mix_second) blk: {
                        const p1_same = triProb(tri, lat, tri_first_h.?, tri_prev1, tri_wid);
                        const p1_new = triProb(tri, lat, tri_bos, tri_prev1, tri_wid);
                        tri_prev2 = tri_prev1;
                        tri_prev1 = tri_wid;
                        break :blk fmath.log((p0_same * p1_same + p0_new * p1_new) / (p0_same + p0_new));
                    } else blk: {
                        const lp = fmath.log(triProb(tri, lat, tri_prev2, tri_prev1, tri_wid));
                        tri_prev2 = tri_prev1;
                        tri_prev1 = tri_wid;
                        break :blk lp;
                    };
                    s_tri += tri_lp;
                }
                const w_tri_orig = if (self.rerank_trigram_weight > 0 and before != .latin) self.rerank_trigram_weight else w;
                const base_w_tri = if (order_adj and self.toneless_order_tri > 0) self.toneless_order_tri else self.rerank_trigram_weight;
                const w_tri = if (base_w_tri > 0 and before != .latin) base_w_tri else w;
                base_score += w * (s_tri - s_lat);
                var extra_right: f64 = 0;
                var orig_extra: f64 = 0;
                if (s_entry_adj != 0) {
                    extra_right += s_entry_adj;
                    any_right = true;
                }
                if (w_tri != w) {
                    extra_right += (w_tri - w) * s_tri;
                    any_right = true;
                }
                if (w_tri_orig != w) {
                    orig_extra += (w_tri_orig - w) * s_tri;
                }
                if (want_after_latin) {
                    const lp_lat = fmath.log(triProb(tri, lat, tri_prev2, tri_prev1, tri_latin));
                    extra_right += w_tri * lp_lat;
                    orig_extra += w_tri_orig * lp_lat;
                    any_right = true;
                } else if (want_after_punct) {
                    const lp_eos = fmath.log(triProb(tri, lat, tri_prev2, tri_prev1, tri_eos));
                    extra_right += w_tri * lp_eos;
                    orig_extra += w_tri_orig * lp_eos;
                    any_right = true;
                } else if (w_eos != 0) {
                    const lp_eos = fmath.log(triProb(tri, lat, tri_prev2, tri_prev1, tri_eos));
                    extra_right += w_eos * lp_eos;
                    orig_extra += w_eos * lp_eos;
                    any_right = true;
                }
                orig_score = base_score + orig_extra;
                c.score = base_score + extra_right;
            }
            if (!c.recovered) {
                if (base_score > best_before_right) best_before_right = base_score;
                if (orig_score > best_orig_eligible) best_orig_eligible = orig_score;
                if (c.score > best_eligible) best_eligible = c.score;
                if (c.score < min_eligible) min_eligible = c.score;
            }
        }
        if (!any_eligible) return;

        // Right-boundary terms (<latin>, </s>) rerank candidates within this
        // run without lowering the run's top score against competing mixed-
        // English segmentations (which pay no extra boundary term).
        if (any_right) {
            const lift = best_before_right - best_eligible;
            const rec_lift = if (separate_rec_lift) (best_before_right - best_orig_eligible) else lift;
            if (lift != 0 or rec_lift != 0) {
                for (out, 0..) |*c, idx| {
                    const guarded = (c.recovered and !c.promotable) or (!c.recovered and c.repairs > top_rep);
                    if (guarded or (!c.promotable and idx >= beam_width)) continue;
                    c.score += if (c.promotable) rec_lift else lift;
                }
                best_eligible += lift;
                min_eligible += lift;
            }
        }

        // Preserve recovery-lane / repair-guard invariant: guarded candidates
        // stay below the winning eligible candidate in their original order.
        if (any_guarded and max_guarded > best_eligible - 1e-3) {
            const shift = max_guarded - (best_eligible - 1e-3);
            for (out) |*c| {
                const guarded = (c.recovered and !c.promotable) or (!c.recovered and c.repairs > top_rep);
                if (guarded) c.score -= shift;
            }
        }
        // Keep unrescored tail candidates (index >= beam_width) below rescored ones.
        if (any_tail and max_tail >= min_eligible) {
            const shift = max_tail - min_eligible + 1e-6;
            for (out[beam_width..]) |*c| {
                const guarded = (c.recovered and !c.promotable) or (!c.recovered and c.repairs > top_rep);
                if (!guarded and !c.promotable) c.score -= shift;
            }
        }
        std.mem.sort(Candidate, out, {}, struct {
            fn lt(_: void, a: Candidate, b: Candidate) bool {
                return candidate_mod.better(a, b);
            }
        }.lt);
    }

    /// Re-scores competitive top candidates with the character causal neural LM
    /// (`MSNM v1`), preserving the recovery-lane guard and the winning run's top
    /// score (so mixed Chinese/English splitting stays invariant).
    fn rerankNeural(self: *const Lexicon, out: []Candidate, before: Before, after: After) void {
        if (out.len < 2 or self.neural_model == null or self.neural_eval == null or self.neural_weight <= 0) return;
        // A 1-syllable run with no committed left word has no reliable char-LM
        // context before `<latin>` either (corpus `<latin>` is dominated by
        // digits, flipping `先backup` to `限backup` from `限100`); let the word LM decide.
        if (out[0].syllables.len <= 1 and before != .word and after != .punct) return;
        // A 2-syllable tail right after an English word (`review一下`) has no
        // reliable left context in a char LM (both `<bos>` and `<latin>` favor
        // `以下` from `以下為…` / `100以下`); let the word LM decide.
        if (before == .latin and out[0].syllables.len <= 2) return;
        const table = self.neural_model.?;
        const eval = self.neural_eval.?;
        const w_nn = self.neural_weight;
        const w_eos = self.neural_eos_weight;

        const clean_top = for (out) |c| {
            if (!c.recovered) break c;
        } else return;
        const top_rep = clean_top.repairs;
        const top_score = clean_top.score;
        const min_score = top_score - self.neural_margin;
        const promo_min_score = top_score - @min(self.neural_margin, 2.0);
        const max_cands = @min(out.len, @min(beam_width, self.neural_max_cands));
        const max_mask = beam_width + recovery_room;
        const scan_len = @min(out.len, max_mask);

        // Count how many eligible candidates (clean or promotable recovery) are
        // within the competitive margin.
        var elig_count: usize = 0;
        var clean_seen: usize = 0;
        for (out[0..scan_len]) |c| {
            if (c.promotable) {
                if (c.score >= promo_min_score) elig_count += 1;
                continue;
            }
            if (c.recovered or c.repairs > top_rep) continue;
            if (clean_seen >= max_cands or c.score < min_score) continue;
            clean_seen += 1;
            elig_count += 1;
        }
        if (elig_count < 2) return;

        // Build left-context prefix tokens: [<bos>, ...before...]
        // Note: treat `.latin` left-context as `<bos>` because corpus `<latin>`
        // left-context is dominated by digits/units (`100以下`, `5%以上`) rather
        // than English words (`review一下`).
        var prefix_buf: [16]u16 = undefined;
        prefix_buf[0] = neural_lm.bos_id;
        var prefix_len: usize = 1;
        switch (before) {
            .start, .latin => {},
            .word => |bw| {
                if (bw.len > 0) {
                    var tmp: [32]u16 = undefined;
                    const n = eval.encodeUtf8(bw, &tmp);
                    const take = @min(n, 12);
                    @memcpy(prefix_buf[1..][0..take], tmp[n - take ..][0..take]);
                    prefix_len = 1 + take;
                }
            },
        }
        const right_tok: ?u16 = switch (after) {
            .latin => neural_lm.latin_id,
            .punct => neural_lm.eos_id,
            .none => if (w_eos > 0) neural_lm.eos_id else null,
        };
        const right_w: f64 = switch (after) {
            .latin, .punct => w_nn,
            .none => w_eos,
        };

        var rescored_mask: [max_mask]bool = @splat(false);
        var best_before: f64 = -std.math.inf(f64);
        var best_after: f64 = -std.math.inf(f64);
        var min_after: f64 = std.math.inf(f64);
        var any_rescored = false;
        var max_guarded: f64 = -std.math.inf(f64);
        var any_guarded = false;
        var max_tail: f64 = -std.math.inf(f64);
        var any_tail = false;

        // Pass 1: score body log-probs in a batched prefix-trie pass (`right_tok = null`,
        // avoiding Transformer forward passes on candidate leaf characters).
        var cand_bufs: [max_mask][neural_lm.max_seq]u16 = undefined;
        var cand_slices: [max_mask][]const u16 = undefined;
        var batch_idxs: [max_mask]usize = undefined;
        var batch_n: usize = 0;
        clean_seen = 0;
        for (out, 0..) |c, idx| {
            const guarded = (c.recovered and !c.promotable) or (!c.recovered and c.repairs > top_rep);
            if (guarded) {
                any_guarded = true;
                if (c.score > max_guarded) max_guarded = c.score;
                continue;
            }
            if (c.promotable) {
                if (idx >= max_mask or c.score < promo_min_score) continue;
            } else {
                if (clean_seen >= max_cands or idx >= max_mask or c.score < min_score) {
                    any_tail = true;
                    if (c.score > max_tail) max_tail = c.score;
                    continue;
                }
                clean_seen += 1;
            }
            const c_len = eval.encodeUtf8(c.text, cand_bufs[batch_n][0 .. neural_lm.max_seq - prefix_len]);
            if (c_len == 0) continue;
            cand_slices[batch_n] = cand_bufs[batch_n][0..c_len];
            batch_idxs[batch_n] = idx;
            batch_n += 1;
        }
        if (batch_n == 0) return;
        var batch_res: [max_mask]neural_lm.Evaluator.ScoreResult = undefined;
        eval.scoreBatch(table, prefix_buf[0..prefix_len], cand_slices[0..batch_n], null, batch_res[0..batch_n]);
        for (0..batch_n) |bi| {
            const idx = batch_idxs[bi];
            const c = &out[idx];
            if (!c.recovered and c.score > best_before) best_before = c.score;
            c.score += w_nn * batch_res[bi].body_logp;
            rescored_mask[idx] = true;
            if (!c.recovered) {
                any_rescored = true;
                if (c.score > best_after) best_after = c.score;
                if (c.score < min_after) min_after = c.score;
            }
        }
        if (!any_rescored) return;

        // Pass 2: add right-boundary log-prob (<eos>/<latin>) only when at least
        // two rescored candidates remain competitive after Pass 1.
        if (right_tok) |rt| {
            if (right_w > 0) {
                const right_margin: f64 = if (after == .none) self.neural_right_margin else 3.0;
                const floor = best_after - right_margin;
                var close_slices: [max_mask][]const u16 = undefined;
                var close_idxs: [max_mask]usize = undefined;
                var close_n: usize = 0;
                for (0..batch_n) |bi| {
                    const idx = batch_idxs[bi];
                    if (rescored_mask[idx] and out[idx].score >= floor) {
                        close_slices[close_n] = cand_slices[bi];
                        close_idxs[close_n] = idx;
                        close_n += 1;
                    }
                }
                if (close_n >= 2) {
                    var best2: f64 = -std.math.inf(f64);
                    var min2: f64 = std.math.inf(f64);
                    var max_right_lp: f64 = -std.math.inf(f64);
                    var right_applied: [max_mask]bool = @splat(false);
                    var right_lps: [max_mask]f64 = @splat(0);
                    var close_res: [max_mask]neural_lm.Evaluator.ScoreResult = undefined;
                    eval.scoreBatch(table, prefix_buf[0..prefix_len], close_slices[0..close_n], rt, close_res[0..close_n]);
                    for (0..close_n) |ci| {
                        const idx = close_idxs[ci];
                        right_applied[idx] = true;
                        right_lps[idx] = close_res[ci].right_logp;
                        if (close_res[ci].right_logp > max_right_lp) max_right_lp = close_res[ci].right_logp;
                    }
                    // Shift right terms relative to max_right_lp so un-evaluated
                    // far-behind candidates cannot overtake close candidates.
                    for (out[0..scan_len], 0..) |*c, idx| {
                        if (!rescored_mask[idx]) continue;
                        if (right_applied[idx]) {
                            c.score += right_w * (right_lps[idx] - max_right_lp);
                        } else {
                            // Far-behind candidate stays strictly below close group.
                            c.score -= right_w * 2.0;
                        }
                        if (!c.recovered) {
                            if (c.score > best2) best2 = c.score;
                            if (c.score < min2) min2 = c.score;
                        }
                    }
                    best_after = best2;
                    min_after = min2;
                }
            }
        }

        // Score-preserving lift: top clean rescored candidate keeps `best_before`
        // so mixed-English splitting stays invariant.
        const lift = best_before - best_after;
        if (lift != 0) {
            for (out[0..scan_len], 0..) |*c, idx| {
                if (rescored_mask[idx]) c.score += lift;
            }
            best_after += lift;
            min_after += lift;
        }
        if (any_guarded and max_guarded > best_after - 1e-3) {
            const shift = max_guarded - (best_after - 1e-3);
            for (out) |*c| {
                const guarded = (c.recovered and !c.promotable) or (!c.recovered and c.repairs > top_rep);
                if (guarded) c.score -= shift;
            }
        }
        if (any_tail and max_tail >= min_after) {
            const shift = max_tail - min_after + 1e-6;
            for (out, 0..) |*c, idx| {
                const guarded = (c.recovered and !c.promotable) or (!c.recovered and c.repairs > top_rep);
                if (!guarded and !c.promotable and (idx >= scan_len or !rescored_mask[idx])) {
                    c.score -= shift;
                }
            }
        }
        std.mem.sort(Candidate, out, {}, struct {
            fn lt(_: void, a: Candidate, b: Candidate) bool {
                return candidate_mod.better(a, b);
            }
        }.lt);
    }

    /// Re-scores ambiguous top candidates with the bidirectional ELECTRA
    /// discriminator (`MSED v1`) over a padded local diff-window around
    /// disagreement positions, preserving exact-reading/recovery guards and
    /// score-preserving lift.
    pub fn rerankElectra(self: *const Lexicon, out: []Candidate, before: Before, after: After) void {
        if (out.len < 2 or self.electra_model == null or self.electra_eval == null or self.electra_weight <= 0) return;
        if (self.toneless_order_active) return;
        if (out[0].syllables.len <= 1 and before != .word and after != .punct) return;
        if (before == .latin and out[0].syllables.len <= 2) return;
        // Skip toneless / partial-tone runs so Return-time revision never flips
        // live-previewed toneless phrases (e.g. 他/她, 得/的) behind the user's back.
        for (out[0].syllables) |s| if (s.tone == null) return;
        const table = self.electra_model.?;
        const eval = self.electra_eval.?;
        const w_el = self.electra_weight;

        const clean_top = for (out) |c| {
            if (!c.recovered) break c;
        } else return;
        const top_rep = clean_top.repairs;
        const top_score = clean_top.score;
        const min_score = top_score - self.electra_margin;
        const max_cands = @min(out.len, @min(electra_rerank.max_cands, self.electra_max_cands));
        if (max_cands < 2) return;
        const max_mask = beam_width + recovery_room;
        const scan_len = @min(out.len, max_mask);

        var batch_idxs: [electra_rerank.max_cands]usize = undefined;
        var batch_n: usize = 0;
        var max_guarded: f64 = -std.math.inf(f64);
        var any_guarded = false;
        var max_tail: f64 = -std.math.inf(f64);
        var any_tail = false;

        for (out, 0..) |c, idx| {
            const guarded = c.recovered or c.repairs > top_rep;
            if (guarded) {
                if (!c.promotable) {
                    any_guarded = true;
                    if (c.score > max_guarded) max_guarded = c.score;
                }
                continue;
            }
            if (batch_n < max_cands and idx < scan_len and c.score >= min_score) {
                batch_idxs[batch_n] = idx;
                batch_n += 1;
            } else {
                any_tail = true;
                if (c.score > max_tail) max_tail = c.score;
            }
        }
        if (batch_n < 2) return;

        // Optional short left-context prefix from committed previous word.
        var prefix_buf: [8]u16 = undefined;
        var prefix_len: usize = 0;
        switch (before) {
            .word => |bw| {
                if (bw.len > 0) {
                    var tmp: [32]u16 = undefined;
                    const n = eval.encodeUtf8(bw, &tmp);
                    const take = @min(n, @min(self.electra_pad, prefix_buf.len));
                    @memcpy(prefix_buf[0..take], tmp[n - take ..][0..take]);
                    prefix_len = take;
                }
            },
            .start, .latin => {},
        }

        const max_len_cap = @min(table.max_seq - 2, electra_rerank.max_pos - 2);
        var full_bufs: [electra_rerank.max_cands][electra_rerank.max_pos]u16 = undefined;
        var full_lens: [electra_rerank.max_cands]usize = undefined;
        for (0..batch_n) |bi| {
            const c = out[batch_idxs[bi]];
            if (prefix_len > 0) @memcpy(full_bufs[bi][0..prefix_len], prefix_buf[0..prefix_len]);
            const c_len = eval.encodeUtf8(c.text, full_bufs[bi][prefix_len..max_len_cap]);
            if (c_len == 0) return;
            full_lens[bi] = prefix_len + c_len;
        }

        // Compute padded local diff-window; shrink batch_n if total tokens exceed budget.
        const max_toks = @min(self.electra_max_toks, electra_rerank.max_batch_toks);
        const pad = self.electra_pad;
        var win_start: usize = 0;
        var win_ends: [electra_rerank.max_cands]usize = undefined;

        while (true) {
            var min_len = full_lens[0];
            var all_same_len = true;
            for (1..batch_n) |bi| {
                if (full_lens[bi] < min_len) min_len = full_lens[bi];
                if (full_lens[bi] != full_lens[0]) all_same_len = false;
            }
            var diff_lo: usize = 0;
            while (diff_lo < min_len) : (diff_lo += 1) {
                const ref = full_bufs[0][diff_lo];
                var same = true;
                for (1..batch_n) |bi| {
                    if (full_bufs[bi][diff_lo] != ref) {
                        same = false;
                        break;
                    }
                }
                if (!same) break;
            }
            if (diff_lo == min_len and all_same_len) return;

            var suf_same: usize = 0;
            const rem_lim = min_len - diff_lo;
            while (suf_same < rem_lim) : (suf_same += 1) {
                const ref = full_bufs[0][full_lens[0] - 1 - suf_same];
                var same = true;
                for (1..batch_n) |bi| {
                    if (full_bufs[bi][full_lens[bi] - 1 - suf_same] != ref) {
                        same = false;
                        break;
                    }
                }
                if (!same) break;
            }

            win_start = diff_lo -| pad;
            var total_toks: usize = 0;
            for (0..batch_n) |bi| {
                const diff_end = full_lens[bi] - suf_same;
                win_ends[bi] = @min(full_lens[bi], diff_end + pad);
                if (win_ends[bi] <= win_start) win_ends[bi] = @min(full_lens[bi], win_start + 1);
                total_toks += (win_ends[bi] - win_start) + 2;
            }

            if (total_toks <= max_toks or batch_n <= 2) {
                if (total_toks > electra_rerank.max_batch_toks) {
                    const per_cap = (electra_rerank.max_batch_toks / batch_n) -| 2;
                    for (0..batch_n) |bi| {
                        win_ends[bi] = @min(win_ends[bi], win_start + @max(per_cap, 1));
                    }
                }
                break;
            }
            // Drop weakest candidate into tail and re-tighten the diff window.
            const dropped = out[batch_idxs[batch_n - 1]];
            any_tail = true;
            if (dropped.score > max_tail) max_tail = dropped.score;
            batch_n -= 1;
        }

        var slices: [electra_rerank.max_cands][]const u16 = undefined;
        var scores: [electra_rerank.max_cands]f64 = undefined;
        for (0..batch_n) |bi| {
            slices[bi] = full_bufs[bi][win_start..win_ends[bi]];
        }
        if (!self.commit_reuse or !eval.recall(slices[0..batch_n], scores[0..batch_n])) {
            eval.scoreBatchThreads(table, slices[0..batch_n], scores[0..batch_n], self.electra_threads);
            if (self.commit_reuse) eval.remember(slices[0..batch_n], scores[0..batch_n]);
        }

        var rescored_mask: [max_mask]bool = @splat(false);
        var best_before: f64 = -std.math.inf(f64);
        var best_after: f64 = -std.math.inf(f64);
        var min_after: f64 = std.math.inf(f64);
        for (0..batch_n) |bi| {
            const idx = batch_idxs[bi];
            const c = &out[idx];
            if (c.score > best_before) best_before = c.score;
            c.score += w_el * scores[bi];
            rescored_mask[idx] = true;
            if (c.score > best_after) best_after = c.score;
            if (c.score < min_after) min_after = c.score;
        }

        const lift = best_before - best_after;
        if (lift != 0) {
            for (0..batch_n) |bi| {
                out[batch_idxs[bi]].score += lift;
            }
            best_after += lift;
            min_after += lift;
        }
        if (any_guarded and max_guarded > best_after - 1e-3) {
            const shift = max_guarded - (best_after - 1e-3);
            for (out) |*c| {
                const guarded = (c.recovered and !c.promotable) or (!c.recovered and c.repairs > top_rep);
                if (guarded) c.score -= shift;
            }
        }
        if (any_tail and max_tail >= min_after) {
            const shift = max_tail - min_after + 1e-6;
            for (out, 0..) |*c, idx| {
                const guarded = c.recovered or c.repairs > top_rep;
                if (!guarded and (idx >= scan_len or !rescored_mask[idx])) {
                    c.score -= shift;
                }
            }
        }
        std.mem.sort(Candidate, out, {}, struct {
            fn lt(_: void, a: Candidate, b: Candidate) bool {
                return candidate_mod.better(a, b);
            }
        }.lt);
    }

    fn utf16SpanSlice(text: []const u8, start: u32, end: u32, cur_u16: *u32, cur_byte: *usize) []const u8 {
        if (start < cur_u16.*) {
            cur_u16.* = 0;
            cur_byte.* = 0;
        }
        while (cur_byte.* < text.len and cur_u16.* < start) {
            const seq = std.unicode.utf8ByteSequenceLength(text[cur_byte.*]) catch 1;
            const step = @min(seq, text.len - cur_byte.*);
            cur_byte.* += step;
            cur_u16.* += if (step == 4) 2 else 1;
        }
        const b_start = cur_byte.*;
        while (cur_byte.* < text.len and cur_u16.* < end) {
            const seq = std.unicode.utf8ByteSequenceLength(text[cur_byte.*]) catch 1;
            const step = @min(seq, text.len - cur_byte.*);
            cur_byte.* += step;
            cur_u16.* += if (step == 4) 2 else 1;
        }
        return text[b_start..cur_byte.*];
    }

    /// Reorders the top candidate's homophone class by the table: candidates
    /// that differ from it only by homophones (same syllable spans, every
    /// word from the same trie node) gain `weight * (their bonus - its
    /// bonus)`. Over syllables typed without a tone, words that differ only
    /// by tone (another trie node, no extra repair) are in the class too,
    /// with `toneless_homophone_weight`. Everything else keeps its score, so
    /// syllable segmentation and repairs are never overridden. Best effort:
    /// an allocation failure leaves the order untouched.
    fn rerankHomophones(self: *const Lexicon, arena: Allocator, out: []Candidate) void {
        const table = self.homophone orelse return;
        if (out.len < 2) return;
        const base = pairBonus(table, arena, out[0]) catch return;
        var changed = false;
        for (out[1..]) |*c| {
            const class = homophoneClass(out[0], c.*);
            const weight = switch (class) {
                .none => continue,
                .same_reading => self.homophone_weight,
                .toneless => self.toneless_homophone_weight,
                .toneless_segments => self.toneless_segment_weight,
            };
            if (weight == 0) continue;
            const bonus = pairBonus(table, arena, c.*) catch return;
            if (bonus == base) continue;
            c.score += weight * (bonus - base);
            changed = true;
        }
        if (changed) std.mem.sort(Candidate, out, {}, struct {
            fn lessThan(_: void, a: Candidate, b: Candidate) bool {
                return candidate_mod.better(a, b);
            }
        }.lessThan);
    }

    const HomophoneClass = enum { none, same_reading, toneless, toneless_segments };

    fn homophoneClass(top: Candidate, other: Candidate) HomophoneClass {
        if (top.alignment.len != other.alignment.len or !sameSpans(top, other)) return resegmented(top, other);
        var class: HomophoneClass = .same_reading;
        for (top.alignment, other.alignment) |a, b| {
            if (!a.syllables.eql(b.syllables) or !a.chars.eql(b.chars)) return .none;
            if (a.node == Span.no_node or b.node == Span.no_node) return .none;
            if (a.node == b.node) continue;
            // Another reading: only where no tone was typed, at no extra cost.
            if (other.repairs != top.repairs or other.unresolved != top.unresolved) return .none;
            if (a.syllables.end > top.syllables.len) return .none;
            for (top.syllables[a.syllables.start..a.syllables.end]) |syllable| {
                if (syllable.tone != null) return .none;
            }
            class = .toneless;
        }
        return class;
    }

    fn sameSpans(top: Candidate, other: Candidate) bool {
        for (top.alignment, other.alignment) |a, b| {
            if (!a.syllables.eql(b.syllables) or !a.chars.eql(b.chars)) return false;
        }
        return true;
    }

    /// Another split of the same syllables into words: a class member only
    /// when every syllable whose word differs was typed without a tone, the
    /// text has the same length, and no repair or unresolved syllable was
    /// added.
    fn resegmented(top: Candidate, other: Candidate) HomophoneClass {
        if (other.repairs != top.repairs or other.unresolved != top.unresolved) return .none;
        if (top.utf16_len != other.utf16_len or top.syllables.len == 0) return .none;
        for (top.alignment) |a| if (a.node == Span.no_node or a.syllables.end > top.syllables.len) return .none;
        for (other.alignment) |b| if (b.node == Span.no_node) return .none;
        for (top.alignment) |a| {
            const kept = for (other.alignment) |b| {
                if (a.syllables.eql(b.syllables) and a.chars.eql(b.chars) and a.node == b.node) break true;
            } else false;
            if (kept) continue;
            for (top.syllables[a.syllables.start..a.syllables.end]) |syllable| {
                if (syllable.tone != null) return .none;
            }
        }
        return .toneless_segments;
    }

    fn pairBonus(table: homophone.Table, arena: Allocator, c: Candidate) !f64 {
        var total: f64 = 0;
        if (c.alignment.len < 2) return total;
        var previous = try unicode.utf16Slice(arena, c.text, c.alignment[0].chars.start, c.alignment[0].chars.end);
        for (c.alignment[1..]) |span| {
            const current = try unicode.utf16Slice(arena, c.text, span.chars.start, span.chars.end);
            total += table.bonus(previous, current);
            previous = current;
        }
        return total;
    }

    fn extend(arena: Allocator, prefix: Candidate, word: []const u8, score: f64, repairs_: i32, unresolved: i32, syllable_start: usize, syllable_end: usize, node: u32, lm: u32) !Candidate {
        return extendWithUnits(arena, prefix, word, unicode.utf16Len(word), score, repairs_, unresolved, syllable_start, syllable_end, node, lm);
    }

    fn extendWithUnits(arena: Allocator, prefix: Candidate, word: []const u8, word_units: u32, score: f64, repairs_: i32, unresolved: i32, syllable_start: usize, syllable_end: usize, node: u32, lm: u32) !Candidate {
        const alignment = try arena.alloc(Span, prefix.alignment.len + 1);
        @memcpy(alignment[0..prefix.alignment.len], prefix.alignment);
        alignment[prefix.alignment.len] = .{
            .syllables = Range.of(syllable_start, syllable_end),
            .chars = .{ .start = prefix.utf16_len, .end = prefix.utf16_len + word_units },
            .node = node,
            .lm = lm,
        };
        const text = try arena.alloc(u8, prefix.text.len + word.len);
        @memcpy(text[0..prefix.text.len], prefix.text);
        @memcpy(text[prefix.text.len..], word);
        return .{
            .text = text,
            .utf16_len = prefix.utf16_len + word_units,
            .score = score,
            .repairs = repairs_,
            .unresolved = unresolved,
            .alignment = alignment,
        };
    }

    // MARK: - User dictionary overlay

    /// Replaces the user overlay: added words become trie entries (new
    /// paths and readings included), excluded words disappear from their
    /// node. Empty restores the built-in lexicon exactly. Readings a word
    /// introduced stay in `reading_ids`, as in Swift.
    pub fn applyUserDictionary(self: *Lexicon, added: []const UserWord, excluded: []const UserWord) !void {
        _ = self.user_arena.reset(.retain_capacity);
        self.user_dict_revision +%= 1;
        self.has_user_overlay = false;
        self.user_next_node = self.base_node_count;
        self.user_children = .empty;
        self.user_nodes = .empty;
        self.user_word_count = 0;
        self.user_max_u16_extra = 0;
        if (added.len == 0 and excluded.len == 0) return;
        self.has_user_overlay = true;
        const u = self.user_arena.allocator();
        for (added) |word| {
            var node_id: u32 = 0;
            var syl_count: u32 = 0;
            var it = std.mem.tokenizeScalar(u8, word.reading, '-');
            while (it.next()) |p| {
                syl_count += 1;
                const id = try self.intern(p);
                if (self.child(node_id, id)) |next_id| {
                    node_id = next_id;
                } else {
                    const created = self.user_next_node;
                    self.user_next_node += 1;
                    try self.user_children.put(u, (@as(u64, node_id) << 32) | id, created);
                    node_id = created;
                }
            }
            const node = try self.touchUserNode(node_id);
            const text = try u.dupe(u8, word.text);
            const u16_len = unicode.utf16Len(text);
            if (u16_len > syl_count) self.user_max_u16_extra = @max(self.user_max_u16_extra, u16_len - syl_count);
            removeText(&node.entries, text);
            const lm = self.modelId(text);
            try node.entries.append(u, .{ .text = text, .score = word.weight, .lm = lm, .is_user = true });
            std.mem.sort(Entry, node.entries.items, {}, Entry.better);
            if (node.toneless_entries) |*t| {
                removeText(t, text);
                try t.append(u, .{ .text = text, .score = word.weight, .lm = lm, .is_user = true });
                std.mem.sort(Entry, t.items, {}, Entry.better);
            }
            self.user_word_count += 1;
        }
        for (excluded) |word| {
            var node_id: ?u32 = 0;
            var it = std.mem.tokenizeScalar(u8, word.reading, '-');
            while (it.next()) |p| {
                node_id = if (node_id) |n| self.childNamed(n, p) else null;
            }
            const n = node_id orelse continue;
            const current = self.nodeEntries(n, false);
            const has = for (0..current.len()) |i| {
                if (unicode.equal(current.get(self, i).text, word.text)) break true;
            } else false;
            if (!has) continue;
            const node = try self.touchUserNode(n);
            removeText(&node.entries, word.text);
            if (node.toneless_entries) |*t| removeText(t, word.text);
        }
    }

    fn touchUserNode(self: *Lexicon, node_id: u32) !*UserNode {
        const u = self.user_arena.allocator();
        const slot = try self.user_nodes.getOrPut(u, node_id);
        if (slot.found_existing) return slot.value_ptr;
        var unode: UserNode = .{};
        if (node_id < self.base_node_count) {
            const e_start = self.entry_start[node_id];
            const e_end = self.entry_start[node_id + 1];
            if (e_start < e_end) {
                try unode.entries.ensureTotalCapacity(u, e_end - e_start);
                for (e_start..e_end) |idx_usize| {
                    const idx: u32 = @intCast(idx_usize);
                    unode.entries.appendAssumeCapacity(.{
                        .text = self.baseEntryText(idx),
                        .score = self.entry_score[idx],
                        .lm = if (self.entry_lm) |lms| lms[idx] else Entry.no_lm_id,
                        .is_user = false,
                    });
                }
            }
            if (node_id >= 1 and node_id <= self.root_degree and self.toneless_start.len > 0) {
                const ts = self.toneless_start[node_id - 1];
                const te = self.toneless_start[node_id];
                if (ts < te) {
                    var tl: std.ArrayList(Entry) = try .initCapacity(u, te - ts);
                    for (ts..te) |j| {
                        const idx = self.toneless_entry[j];
                        tl.appendAssumeCapacity(.{
                            .text = self.baseEntryText(idx),
                            .score = self.toneless_score[j],
                            .lm = if (self.entry_lm) |lms| lms[idx] else Entry.no_lm_id,
                            .is_user = false,
                        });
                    }
                    unode.toneless_entries = tl;
                }
            }
        }
        slot.value_ptr.* = unode;
        return slot.value_ptr;
    }

    fn removeText(list: *std.ArrayList(Entry), text: []const u8) void {
        var i: usize = 0;
        while (i < list.items.len) {
            if (unicode.equal(list.items[i].text, text)) {
                _ = list.orderedRemove(i);
            } else i += 1;
        }
    }
};

/// UTF-16 units of UTF-8 text.
pub const Utf16Iterator = struct {
    text: []const u8,
    i: usize = 0,
    low: ?u16 = null,

    pub fn next(self: *Utf16Iterator) ?u16 {
        if (self.low) |l| {
            self.low = null;
            return l;
        }
        if (self.i >= self.text.len) return null;
        const width = unicode.seqLen(self.text[self.i]);
        const end = @min(self.i + width, self.text.len);
        const scalar = std.unicode.utf8Decode(self.text[self.i..end]) catch 0xFFFD;
        self.i = end;
        if (scalar >= 0x10000) {
            const v = scalar - 0x10000;
            self.low = @intCast(0xDC00 + (v & 0x3FF));
            return @intCast(0xD800 + (v >> 10));
        }
        return @intCast(scalar);
    }
};

const testing = std.testing;

const fixture =
    "ㄋㄧˇ\t你\t-5.0\n" ++
    "ㄋㄧˇ\t妳\t-6.0\n" ++
    "ㄏㄠˇ\t好\t-4.0\n" ++
    "ㄋㄧˇ-ㄏㄠˇ\t你好\t-6.0\n" ++
    "ㄏㄠˋ\t號\t-5.5\n" ++
    "ㄕㄥ\t生\t-5.0\n";

test "exact syllables prefer the word" {
    const lexicon = try Lexicon.create(testing.allocator, &.{fixture}, "");
    defer lexicon.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try lexicon.decode(arena.allocator(), &.{ .{ .keys = "su", .tone = '3' }, .{ .keys = "cl", .tone = '3' } }, .{ .fuzzy = false });
    try testing.expectEqualStrings("你好", out[0].text);
    try testing.expectEqual(@as(f64, -6.0), out[0].score);
    try testing.expectEqual(@as(usize, 1), out[0].alignment.len);
    // 你+好 (-9) shares the text and loses to the word; next is 妳好.
    try testing.expectEqualStrings("妳好", out[1].text);
}

test "toneless input reaches every tone at 0.5" {
    const lexicon = try Lexicon.create(testing.allocator, &.{fixture}, "ㄏㄠˋ\t號\t-1.0\n");
    defer lexicon.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try lexicon.decode(arena.allocator(), &.{.{ .keys = "cl", .tone = null }}, .{ .fuzzy = false });
    try testing.expectEqualStrings("號", out[0].text);
    try testing.expectEqual(@as(f64, -1.5), out[0].score);
    const toned = try lexicon.decode(arena.allocator(), &.{.{ .keys = "cl", .tone = '3' }}, .{ .fuzzy = false });
    try testing.expectEqualStrings("好", toned[0].text);
}

test "pending keys segment and decode" {
    const lexicon = try Lexicon.create(testing.allocator, &.{fixture}, "");
    defer lexicon.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try lexicon.decodeComposition(arena.allocator(), &.{}, "sucl", .{});
    try testing.expectEqualStrings("你好", out[0].text);
}

test "unknown tone-terminated run keeps fallback tails without overflow" {
    const lexicon = try Lexicon.create(testing.allocator, &.{fixture}, "");
    defer lexicon.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const options = try lexicon.repairComplete(arena.allocator(), .{ .keys = "suqqq", .tone = '3' }, true, true, .{});
    try testing.expect(options.len > 0);
    try testing.expectEqualStrings("qqq", options[options.len - 1][options[options.len - 1].len - 1].keys);
}

test "user dictionary overlay restores" {
    const lexicon = try Lexicon.create(testing.allocator, &.{fixture}, "");
    defer lexicon.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try lexicon.applyUserDictionary(&.{.{ .reading = "ㄋㄧˇ-ㄏㄠˇ", .text = "擬好", .weight = 0 }}, &.{});
    const out = try lexicon.decode(arena.allocator(), &.{ .{ .keys = "su", .tone = '3' }, .{ .keys = "cl", .tone = '3' } }, .{});
    try testing.expectEqualStrings("擬好", out[0].text);
    try lexicon.applyUserDictionary(&.{}, &.{});
    const back = try lexicon.decode(arena.allocator(), &.{ .{ .keys = "su", .tone = '3' }, .{ .keys = "cl", .tone = '3' } }, .{});
    try testing.expectEqualStrings("你好", back[0].text);
}

test "empty lexicon and unattested-only readings stay valid" {
    const empty = try Lexicon.create(testing.allocator, &.{}, "");
    defer empty.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const raw = try empty.decode(arena.allocator(), &.{.{ .keys = "su", .tone = '3' }}, .{ .fuzzy = false });
    try testing.expectEqual(@as(usize, 1), raw.len);
    try testing.expectEqual(@as(i32, 1), raw[0].unresolved);

    const only_unattested = try Lexicon.create(testing.allocator, &.{"# unattested\tㄋㄧˇ\n"}, "ㄋㄧˇ\t你\t-1.0\n");
    defer only_unattested.destroy();
    try testing.expectEqual(@as(usize, 0), only_unattested.entry_count);
    try only_unattested.applyUserDictionary(&.{.{ .reading = "ㄋㄧˇ-ㄏㄠˇ", .text = "你好", .weight = 0 }}, &.{});
    const added = try only_unattested.decode(arena.allocator(), &.{ .{ .keys = "su", .tone = '3' }, .{ .keys = "cl", .tone = '3' } }, .{ .fuzzy = false });
    try testing.expectEqualStrings("你好", added[0].text);
    try only_unattested.applyUserDictionary(&.{}, &.{});
    const cleared = try only_unattested.decode(arena.allocator(), &.{ .{ .keys = "su", .tone = '3' }, .{ .keys = "cl", .tone = '3' } }, .{ .fuzzy = false });
    try testing.expectEqual(@as(i32, 2), cleared[0].unresolved);
}

test "user overlay on toneless-overridden node restores cleanly" {
    const lexicon = try Lexicon.create(testing.allocator, &.{fixture}, "ㄏㄠˋ\t號\t-1.0\n");
    defer lexicon.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try lexicon.applyUserDictionary(&.{.{ .reading = "ㄏㄠˋ", .text = "耗", .weight = 0 }}, &.{});
    const with_user = try lexicon.decode(arena.allocator(), &.{.{ .keys = "cl", .tone = null }}, .{ .fuzzy = false });
    try testing.expectEqualStrings("耗", with_user[0].text);
    try lexicon.applyUserDictionary(&.{}, &.{});
    const restored = try lexicon.decode(arena.allocator(), &.{.{ .keys = "cl", .tone = null }}, .{ .fuzzy = false });
    try testing.expectEqualStrings("號", restored[0].text);
}
