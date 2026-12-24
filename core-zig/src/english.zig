//! English words in bare keys: the word list and the mixed pass (port of
//! Sources/MisstypeCore/MixedDecode.swift).
//!
//! Where Swift's ordering is unspecified (dictionary iteration feeding a
//! score-only sort), this port uses file order; the two agree unless two
//! English matches tie exactly on score.

const std = @import("std");
const keyboard = @import("keyboard.zig");
const unicode = @import("unicode.zig");
const candidate_mod = @import("candidate.zig");
const composition_mod = @import("composition.zig");
const lexicon_mod = @import("lexicon.zig");
const user_lexicon = @import("user_lexicon.zig");
const Candidate = candidate_mod.Candidate;
const Range = candidate_mod.Range;
const Composition = composition_mod.Composition;
const Key = composition_mod.Key;
const Lexicon = lexicon_mod.Lexicon;
const Allocator = std.mem.Allocator;

pub const fuzzy_min_length = 5;
pub const default_switch_penalty = 4.0;
pub const default_min_word_length = 3;
pub const default_english_edit_cost = 6.0;
pub const max_span_length = 14;
pub const max_spans = 8;
pub const max_spans_per_hypothesis = 3;
pub const auto_margin = 3.0;
pub const suggest_window = 8.0;
pub const max_keys = 48;
pub const raw_key_cost = 5.0;

pub const EnglishLexicon = struct {
    gpa: Allocator,
    /// Flat UTF-8 bytes of all distinct words in file order.
    word_buf: []u8 = &.{},
    /// Byte offsets into `word_buf` (`word_count + 1`).
    word_off: []u32 = &.{},
    /// Score of each word in file order (`word_count`).
    word_score: []f64 = &.{},
    /// Word IDs sorted lexicographically by word text (`word_count`), for
    /// exact lookup without hash-map overhead.
    word_by_lex: []u32 = &.{},
    /// Symmetric-delete index: sorted 64-bit hashes of every unique delete
    /// key (`key_count`), their posting slices in `postings`, and the deleted
    /// byte offset (`no_del` = full word) within the first posted word so no
    /// separate 2+ MB key-string buffer is needed.
    del_hash: []u64 = &.{},
    del_post_start: []u32 = &.{},
    del_pos: []u8 = &.{},
    /// Word IDs in ascending file order per delete key.
    postings: []u32 = &.{},

    const no_del: u8 = std.math.maxInt(u8);

    const ParsedRow = struct {
        word: []const u8,
        score: f64,
        order: u32,
    };

    const DelPair = struct {
        hash: u64,
        wid: u32,
        pos: u8,
    };

    fn hashBytes(s: []const u8) u64 {
        var h: u64 = 0xcbf29ce484222325;
        for (s) |b| h = (h ^ b) *% 0x100000001b3;
        return h;
    }

    fn hashDelete(w: []const u8, pos: u8) u64 {
        if (pos == no_del) return hashBytes(w);
        var h: u64 = 0xcbf29ce484222325;
        for (w[0..pos]) |b| h = (h ^ b) *% 0x100000001b3;
        for (w[pos + 1 ..]) |b| h = (h ^ b) *% 0x100000001b3;
        return h;
    }

    fn deleteKeyLen(w: []const u8, pos: u8) usize {
        return if (pos == no_del) w.len else w.len - 1;
    }

    inline fn deleteKeyByte(w: []const u8, pos: u8, i: usize) u8 {
        return if (pos == no_del or i < pos) w[i] else w[i + 1];
    }

    fn deleteKeyOrder(a_w: []const u8, a_pos: u8, b_w: []const u8, b_pos: u8) std.math.Order {
        const a_len = deleteKeyLen(a_w, a_pos);
        const b_len = deleteKeyLen(b_w, b_pos);
        const n = @min(a_len, b_len);
        for (0..n) |i| {
            const ac = deleteKeyByte(a_w, a_pos, i);
            const bc = deleteKeyByte(b_w, b_pos, i);
            if (ac != bc) return std.math.order(ac, bc);
        }
        return std.math.order(a_len, b_len);
    }

    fn deleteKeyEql(key: []const u8, w: []const u8, pos: u8) bool {
        if (pos == no_del) return std.mem.eql(u8, key, w);
        if (key.len + 1 != w.len) return false;
        return std.mem.eql(u8, key[0..pos], w[0..pos]) and std.mem.eql(u8, key[pos..], w[pos + 1 ..]);
    }

    pub inline fn wordText(self: *const EnglishLexicon, wid: u32) []const u8 {
        return self.word_buf[self.word_off[wid]..self.word_off[wid + 1]];
    }

    pub fn wordCount(self: *const EnglishLexicon) usize {
        return self.word_score.len;
    }

    pub fn deleteKeyCount(self: *const EnglishLexicon) usize {
        return self.del_hash.len;
    }

    pub fn compactBytes(self: *const EnglishLexicon) usize {
        return self.word_buf.len +
            self.word_off.len * @sizeOf(u32) +
            self.word_score.len * @sizeOf(f64) +
            self.word_by_lex.len * @sizeOf(u32) +
            self.del_hash.len * @sizeOf(u64) +
            self.del_post_start.len * @sizeOf(u32) +
            self.del_pos.len * @sizeOf(u8) +
            self.postings.len * @sizeOf(u32);
    }

    pub fn scoreOf(self: *const EnglishLexicon, typed: []const u8) ?f64 {
        var lo: usize = 0;
        var hi = self.word_by_lex.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const wid = self.word_by_lex[mid];
            switch (std.mem.order(u8, self.wordText(wid), typed)) {
                .eq => return self.word_score[wid],
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return null;
    }

    /// `word<TAB>ln p` rows.
    pub fn create(gpa: Allocator, tsv: []const u8) !*EnglishLexicon {
        const self = try gpa.create(EnglishLexicon);
        self.* = .{ .gpa = gpa };
        errdefer self.destroy();

        const est_rows = if (tsv.len > 0) std.mem.count(u8, tsv, "\n") + 1 else 0;
        var rows: std.ArrayList(ParsedRow) = try .initCapacity(gpa, est_rows);
        defer rows.deinit(gpa);
        var lines = std.mem.tokenizeScalar(u8, tsv, '\n');
        var ord: u32 = 0;
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeScalar(u8, line, '\t');
            const word = fields.next() orelse continue;
            const value = fields.next() orelse continue;
            if (fields.next() != null) continue;
            const score = std.fmt.parseFloat(f64, value) catch continue;
            try rows.append(gpa, .{ .word = word, .score = score, .order = ord });
            ord += 1;
        }
        if (rows.items.len == 0) return self;

        // Deduplicate: keep first-seen file order and last-seen score.
        std.mem.sortUnstable(ParsedRow, rows.items, {}, struct {
            fn lt(_: void, a: ParsedRow, b: ParsedRow) bool {
                const c = std.mem.order(u8, a.word, b.word);
                return if (c == .eq) a.order < b.order else c == .lt;
            }
        }.lt);
        var unique_count: usize = 0;
        var total_word_bytes: usize = 0;
        for (rows.items) |row| {
            if (unique_count > 0 and std.mem.eql(u8, rows.items[unique_count - 1].word, row.word)) {
                rows.items[unique_count - 1].score = row.score;
            } else {
                rows.items[unique_count] = row;
                unique_count += 1;
                total_word_bytes += row.word.len;
            }
        }
        rows.shrinkRetainingCapacity(unique_count);
        std.mem.sortUnstable(ParsedRow, rows.items, {}, struct {
            fn lt(_: void, a: ParsedRow, b: ParsedRow) bool {
                return a.order < b.order;
            }
        }.lt);

        self.word_buf = try gpa.alloc(u8, total_word_bytes);
        self.word_off = try gpa.alloc(u32, unique_count + 1);
        self.word_score = try gpa.alloc(f64, unique_count);
        self.word_by_lex = try gpa.alloc(u32, unique_count);
        var off: u32 = 0;
        for (rows.items, 0..) |row, i| {
            self.word_off[i] = off;
            @memcpy(self.word_buf[off..][0..row.word.len], row.word);
            off += @intCast(row.word.len);
            self.word_score[i] = row.score;
            self.word_by_lex[i] = @intCast(i);
        }
        self.word_off[unique_count] = off;
        std.mem.sortUnstable(u32, self.word_by_lex, self, struct {
            fn lt(lex: *const EnglishLexicon, a: u32, b: u32) bool {
                return std.mem.order(u8, lex.wordText(a), lex.wordText(b)) == .lt;
            }
        }.lt);
        rows.clearAndFree(gpa);

        // Count delete pairs first so the temporary pair array never reallocs.
        var total_pairs: usize = 0;
        for (0..unique_count) |i| {
            const w = self.wordText(@intCast(i));
            if (unicode.characterCount(w) < fuzzy_min_length or w.len >= no_del) continue;
            total_pairs += 1;
            for (0..w.len) |pos| {
                if (pos > 0 and w[pos] == w[pos - 1]) continue;
                total_pairs += 1;
            }
        }
        if (total_pairs == 0) return self;

        var pairs = try gpa.alloc(DelPair, total_pairs);
        defer gpa.free(pairs);
        var p_idx: usize = 0;
        for (0..unique_count) |i| {
            const wid: u32 = @intCast(i);
            const w = self.wordText(wid);
            if (unicode.characterCount(w) < fuzzy_min_length or w.len >= no_del) continue;
            pairs[p_idx] = .{ .hash = hashDelete(w, no_del), .wid = wid, .pos = no_del };
            p_idx += 1;
            for (0..w.len) |pos| {
                if (pos > 0 and w[pos] == w[pos - 1]) continue;
                const dpos: u8 = @intCast(pos);
                pairs[p_idx] = .{ .hash = hashDelete(w, dpos), .wid = wid, .pos = dpos };
                p_idx += 1;
            }
        }
        std.mem.sortUnstable(DelPair, pairs, self, struct {
            fn lt(lex: *const EnglishLexicon, a: DelPair, b: DelPair) bool {
                if (a.hash != b.hash) return a.hash < b.hash;
                const c = deleteKeyOrder(lex.wordText(a.wid), a.pos, lex.wordText(b.wid), b.pos);
                return if (c == .eq) a.wid < b.wid else c == .lt;
            }
        }.lt);

        var key_count: usize = 1;
        for (1..pairs.len) |i| {
            const prev = pairs[i - 1];
            const cur = pairs[i];
            if (prev.hash != cur.hash or deleteKeyOrder(self.wordText(prev.wid), prev.pos, self.wordText(cur.wid), cur.pos) != .eq) {
                key_count += 1;
            }
        }
        self.del_hash = try gpa.alloc(u64, key_count);
        self.del_post_start = try gpa.alloc(u32, key_count + 1);
        self.del_pos = try gpa.alloc(u8, key_count);
        self.postings = try gpa.alloc(u32, pairs.len);

        var k_idx: usize = 0;
        for (pairs, 0..) |cur, i| {
            const new_key = i == 0 or
                pairs[i - 1].hash != cur.hash or
                deleteKeyOrder(self.wordText(pairs[i - 1].wid), pairs[i - 1].pos, self.wordText(cur.wid), cur.pos) != .eq;
            if (new_key) {
                self.del_hash[k_idx] = cur.hash;
                self.del_post_start[k_idx] = @intCast(i);
                self.del_pos[k_idx] = cur.pos;
                k_idx += 1;
            }
            self.postings[i] = cur.wid;
        }
        self.del_post_start[key_count] = @intCast(pairs.len);
        return self;
    }

    /// Word IDs indexed under a symmetric-delete key, in file order.
    pub fn indexedIds(self: *const EnglishLexicon, key: []const u8) []const u32 {
        if (self.del_hash.len == 0) return &.{};
        const h = hashBytes(key);
        var lo: usize = 0;
        var hi = self.del_hash.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.del_hash[mid] < h) lo = mid + 1 else hi = mid;
        }
        while (lo < self.del_hash.len and self.del_hash[lo] == h) : (lo += 1) {
            const start = self.del_post_start[lo];
            if (deleteKeyEql(key, self.wordText(self.postings[start]), self.del_pos[lo])) {
                return self.postings[start..self.del_post_start[lo + 1]];
            }
        }
        return &.{};
    }

    pub fn destroy(self: *EnglishLexicon) void {
        const gpa = self.gpa;
        gpa.free(self.word_buf);
        gpa.free(self.word_off);
        gpa.free(self.word_score);
        gpa.free(self.word_by_lex);
        gpa.free(self.del_hash);
        gpa.free(self.del_post_start);
        gpa.free(self.del_pos);
        gpa.free(self.postings);
        gpa.destroy(self);
    }

    pub fn isEmpty(self: *const EnglishLexicon) bool {
        return self.word_score.len == 0;
    }

    pub const Match = struct { word: []const u8, score: f64, edits: u8 };

    /// Exact word, or words one edit away, best score first.
    pub fn matches(self: *const EnglishLexicon, arena: Allocator, typed: []const u8, fuzzy: bool) ![]Match {
        if (self.scoreOf(typed)) |score| {
            const out = try arena.alloc(Match, 1);
            out[0] = .{ .word = typed, .score = score, .edits = 0 };
            return out;
        }
        if (!fuzzy or typed.len < fuzzy_min_length - 1) return &.{};
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        var out: std.ArrayList(Match) = .empty;
        for (self.indexedIds(typed)) |wid| {
            if ((try seen.getOrPut(arena, wid)).found_existing) continue;
            const word = self.wordText(wid);
            if (withinOneEdit(typed, word)) {
                try out.append(arena, .{ .word = word, .score = self.word_score[wid], .edits = 1 });
            }
        }
        var var_buf: [max_span_length]u8 = undefined;
        const variant_slice = if (typed.len <= var_buf.len) var_buf[0 .. typed.len - 1] else try arena.alloc(u8, typed.len - 1);
        for (0..typed.len) |i| {
            if (i > 0 and typed[i] == typed[i - 1]) continue;
            @memcpy(variant_slice[0..i], typed[0..i]);
            @memcpy(variant_slice[i..], typed[i + 1 ..]);
            for (self.indexedIds(variant_slice)) |wid| {
                if ((try seen.getOrPut(arena, wid)).found_existing) continue;
                const word = self.wordText(wid);
                if (withinOneEdit(typed, word)) {
                    try out.append(arena, .{ .word = word, .score = self.word_score[wid], .edits = 1 });
                }
            }
        }
        std.mem.sort(Match, out.items, {}, struct {
            fn lt(_: void, a: Match, b: Match) bool {
                return a.score > b.score;
            }
        }.lt);
        return out.items;
    }

    /// Optimal-string-alignment distance 1 (ASCII words).
    fn withinOneEdit(a: []const u8, b: []const u8) bool {
        if (std.mem.eql(u8, a, b)) return true;
        if (@max(a.len, b.len) - @min(a.len, b.len) > 1) return false;
        if (a.len == b.len) {
            var diffs: [3]usize = undefined;
            var n: usize = 0;
            for (a, b, 0..) |x, y, i| if (x != y) {
                if (n < 3) diffs[n] = i;
                n += 1;
            };
            if (n == 1) return true;
            return n == 2 and diffs[1] == diffs[0] + 1 and a[diffs[0]] == b[diffs[1]] and a[diffs[1]] == b[diffs[0]];
        }
        const long = if (a.len > b.len) a else b;
        const short = if (a.len > b.len) b else a;
        var skip: usize = 0;
        while (skip < short.len and long[skip] == short[skip]) skip += 1;
        return std.mem.eql(u8, long[skip + 1 ..], short[skip..]);
    }
};

pub const MixedCandidate = struct {
    sentence: Candidate,
    score: f64,
};

const SpanWord = struct { range: Range, word: []const u8, score: f64, exact: bool };

const Letter = struct { char: u8, latin: bool };

/// A bare Zhuyin-position letter, or a letter typed as Latin.
fn letter(key: Key) ?Letter {
    return switch (key) {
        .key => |k| if (std.ascii.isLower(k)) .{ .char = k, .latin = false } else null,
        .latin => |c| if (std.ascii.isAlphabetic(c)) .{ .char = std.ascii.toLower(c), .latin = true } else null,
        .literal, .gap => null,
    };
}

pub const Pass = struct { candidates: []MixedCandidate, plain_score: ?f64 };

pub const PassOptions = struct {
    switch_penalty: f64 = default_switch_penalty,
    min_word_length: usize = default_min_word_length,
    include_plain: bool = true,
    prune_window: f64 = suggest_window,
    fuzzy_english: bool = true,
    english_edit_cost: f64 = default_english_edit_cost,
    live_tail: bool = false,
    fuzzy: bool = true,
    tone_tolerance: bool = true,
    user_lexicon: ?*const user_lexicon.UserLexicon = null,
    run_cache: ?*Lexicon.RunCache = null,
};

/// Every non-overlapping subset of English spans decoded through the
/// shipping path; spans priced `wordScore - switchPenalty`.
pub fn mixedPass(decoder: *const Lexicon, arena: Allocator, keys: []const Key, english: *const EnglishLexicon, opts: PassOptions) !Pass {
    if (keys.len == 0) return .{ .candidates = &.{}, .plain_score = null };
    var spans: std.ArrayList(SpanWord) = .empty;
    var start: usize = 0;
    while (start < keys.len) {
        if (letter(keys[start]) == null) {
            start += 1;
            continue;
        }
        var end = start;
        while (end < keys.len and letter(keys[end]) != null) end += 1;
        var from = start;
        while (from + opts.min_word_length <= end) : (from += 1) {
            var to = from + opts.min_word_length;
            while (to <= @min(end, from + max_span_length)) : (to += 1) {
                // Latin keys only lead a span (a capital); at least one is bare.
                var seen_bare = false;
                var valid = true;
                for (keys[from..to]) |k| {
                    if (letter(k).?.latin) {
                        if (seen_bare) {
                            valid = false;
                            break;
                        }
                    } else seen_bare = true;
                }
                if (!valid or !seen_bare) continue;
                const typed = try arena.alloc(u8, to - from);
                for (keys[from..to], typed) |k, *c| c.* = letter(k).?.char;
                const capital = keys[from] == .latin and std.ascii.isUpper(keys[from].latin);
                for (try english.matches(arena, typed, opts.fuzzy_english)) |match| {
                    if (unicode.characterCount(match.word) < opts.min_word_length) continue;
                    // A different extra letter right after a whole word is the
                    // next Chinese syllable starting, not a typo.
                    if (match.edits == 1 and typed.len == match.word.len + 1 and
                        std.mem.startsWith(u8, typed, match.word) and
                        typed[typed.len - 1] != typed[typed.len - 2]) continue;
                    const word = if (capital) blk: {
                        const w = try arena.dupe(u8, match.word);
                        w[0] = std.ascii.toUpper(w[0]);
                        break :blk w;
                    } else match.word;
                    try spans.append(arena, .{ .range = Range.of(from, to), .word = word, .score = match.score - opts.english_edit_cost * @as(f64, @floatFromInt(match.edits)), .exact = match.edits == 0 });
                }
            }
        }
        start = end;
    }
    std.mem.sort(SpanWord, spans.items, {}, struct {
        fn lt(_: void, a: SpanWord, b: SpanWord) bool {
            return if (a.score == b.score) a.range.start < b.range.start else a.score > b.score;
        }
    }.lt);
    const chosen_spans = spans.items[0..@min(spans.items.len, max_spans)];

    defer _ = decoder.mixed_scratch.reset(.{ .retain_with_limit = 64 * 1024 });
    var local_cache: Lexicon.RunCache = undefined;
    var active_cache: ?*Lexicon.RunCache = opts.run_cache;
    if (active_cache == null) {
        local_cache = Lexicon.RunCache.init(arena);
        active_cache = &local_cache;
    }
    defer if (opts.run_cache == null) local_cache.deinit();
    var h: Hypotheses = .{ .decoder = decoder, .arena = arena, .scratch = decoder.mixed_scratch, .keys = keys, .spans = chosen_spans, .opts = opts, .run_cache = active_cache };
    if (chosen_spans.len == 0) {
        return .{ .candidates = if (opts.include_plain) try h.get(&.{}) else &.{}, .plain_score = null };
    }
    const plain = try h.get(&.{});
    const plain_score = if (plain.len > 0) plain[0].score else -std.math.inf(f64);
    var survivors: std.ArrayList(usize) = .empty;
    for (chosen_spans, 0..) |_, i| {
        const alone = try h.get(&.{i});
        const score = if (alone.len > 0) alone[0].score else -std.math.inf(f64);
        if (score > plain_score - opts.prune_window) try survivors.append(arena, i);
    }
    var subsets: std.ArrayList([]const usize) = .empty;
    if (opts.include_plain) try subsets.append(arena, &.{});
    try extendSubsets(arena, &subsets, chosen_spans, survivors.items, &.{}, 0);

    const Entry = struct { cand: MixedCandidate, subset: []const usize };
    var best: std.StringArrayHashMapUnmanaged(Entry) = .empty;
    for (subsets.items) |subset| {
        for (try h.get(subset)) |c| {
            const slot = try best.getOrPut(arena, c.sentence.text);
            if (slot.found_existing and slot.value_ptr.cand.score >= c.score) continue;
            slot.value_ptr.* = .{ .cand = c, .subset = subset };
        }
    }
    const entries = try arena.dupe(Entry, best.values());
    std.mem.sort(Entry, entries, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return if (a.cand.score == b.cand.score) unicode.lessThan(a.cand.sentence.text, b.cand.sentence.text) else a.cand.score > b.cand.score;
        }
    }.lt);

    // Since neural reranking is score-preserving on the top candidate, all split
    // probes ran with `.rerank_neural = false` without affecting split selection.
    // Rerank only the surviving winning subset(s).
    const need_rerank = entries.len > 0 and
        (opts.include_plain or entries[0].cand.score >= plain_score - suggest_window) and
        decoder.neural_model != null and decoder.neural_weight > 0;
    if (need_rerank) {
        var rr_best: std.StringArrayHashMapUnmanaged(MixedCandidate) = .empty;
        var seen_subs: [4][]const usize = undefined;
        var seen_n: usize = 0;
        const lim = @min(entries.len, 4);
        for (entries[0..lim]) |e| {
            if (seen_n > 0 and !opts.include_plain and entries[0].cand.score - e.cand.score >= suggest_window) break;
            const dup_sub = for (seen_subs[0..seen_n]) |s| {
                if (std.mem.eql(usize, s, e.subset)) break true;
            } else false;
            if (dup_sub) continue;
            seen_subs[seen_n] = e.subset;
            seen_n += 1;
            for (try h.compute(e.subset, true)) |c| {
                const slot = try rr_best.getOrPut(arena, c.sentence.text);
                if (slot.found_existing and slot.value_ptr.score >= c.score) continue;
                slot.value_ptr.* = c;
            }
        }
        const rr_out = try arena.dupe(MixedCandidate, rr_best.values());
        std.mem.sort(MixedCandidate, rr_out, {}, struct {
            fn lt(_: void, a: MixedCandidate, b: MixedCandidate) bool {
                return if (a.score == b.score) unicode.lessThan(a.sentence.text, b.sentence.text) else a.score > b.score;
            }
        }.lt);
        return .{ .candidates = rr_out[0..@min(rr_out.len, 16)], .plain_score = plain_score };
    }
    const out = try arena.alloc(MixedCandidate, @min(entries.len, 16));
    for (entries[0..out.len], out) |e, *o| o.* = e.cand;
    return .{ .candidates = out, .plain_score = plain_score };
}

fn extendSubsets(arena: Allocator, subsets: *std.ArrayList([]const usize), spans: []const SpanWord, survivors: []const usize, chosen: []const usize, from: usize) !void {
    if (chosen.len >= max_spans_per_hypothesis) return;
    for (from..survivors.len) |next| {
        const candidate = survivors[next];
        const overlaps = for (chosen) |c| {
            if (spans[c].range.overlaps(spans[candidate].range)) break true;
        } else false;
        if (overlaps) continue;
        const grown = try arena.alloc(usize, chosen.len + 1);
        @memcpy(grown[0..chosen.len], chosen);
        grown[chosen.len] = candidate;
        try subsets.append(arena, grown);
        try extendSubsets(arena, subsets, spans, survivors, grown, next + 1);
    }
}

const Hypotheses = struct {
    decoder: *const Lexicon,
    arena: Allocator,
    scratch: *std.heap.ArenaAllocator,
    keys: []const Key,
    spans: []const SpanWord,
    opts: PassOptions,
    run_cache: ?*Lexicon.RunCache = null,
    memo: std.ArrayList(struct { subset: []const usize, result: []MixedCandidate }) = .empty,

    fn get(h: *Hypotheses, subset: []const usize) ![]MixedCandidate {
        for (h.memo.items) |m| if (std.mem.eql(usize, m.subset, subset)) return m.result;
        const result = try h.compute(subset, false);
        try h.memo.append(h.arena, .{ .subset = try h.arena.dupe(usize, subset), .result = result });
        return result;
    }

    fn compute(h: *Hypotheses, subset: []const usize, rerank: bool) ![]MixedCandidate {
        const sa = h.scratch.allocator();
        defer _ = h.scratch.reset(.{ .retain_with_limit = 256 * 1024 });
        const chosen = try sa.alloc(SpanWord, subset.len);
        for (subset, chosen) |i, *c| c.* = h.spans[i];
        std.mem.sort(SpanWord, chosen, {}, struct {
            fn lt(_: void, a: SpanWord, b: SpanWord) bool {
                return a.range.start < b.range.start;
            }
        }.lt);
        var c: Composition = .{};
        for (h.keys, 0..) |key, index| {
            const span: ?SpanWord = for (chosen) |s| {
                if (s.range.contains(index)) break s;
            } else null;
            if (span) |s| {
                // A typo'd span renders the corrected word, once, at its start.
                if (index == s.range.start) {
                    for (s.word) |ch| _ = try c.appendLatin(sa, &.{ch});
                }
            } else switch (key) {
                .latin => |ch| _ = try c.appendLatin(sa, &.{ch}),
                .literal => |l| _ = try c.appendLiteral(sa, @import("punctuation.zig").literals[l]),
                .gap => |g| _ = try c.appendGap(sa, g),
                .key => |k| {
                    if (k == ' ') {
                        _ = try c.appendSpace(sa);
                    } else {
                        _ = try c.append(sa, k);
                    }
                },
            }
        }
        const pending = (try c.parsed(sa)).pending;
        const cut = if (h.opts.live_tail) try h.decoder.livePendingCut(sa, pending, false, h.opts.tone_tolerance) else pending.len;
        var tail: std.ArrayList(u8) = .empty;
        for (pending[cut..]) |k| try tail.appendSlice(sa, keyboard.symbol(k).?);
        const tail_count: f64 = @floatFromInt(pending.len - cut);
        const decoded = try h.decoder.decodeSegments(sa, try c.segments(sa), pending[0..cut], .{
            .fuzzy = h.opts.fuzzy,
            .tone_tolerance = h.opts.tone_tolerance,
            .user_lexicon = h.opts.user_lexicon,
            .recover = false,
            .rerank_neural = rerank,
            .rerank_electra = false,
            .run_cache = h.run_cache,
        });
        var extra: f64 = 0;
        for (chosen) |s| extra = extra + s.score - h.opts.switch_penalty;
        extra = extra - raw_key_cost * tail_count;
        const n = @min(decoded.len, 2);
        const out = try h.arena.alloc(MixedCandidate, n);
        const english_spans = try h.arena.alloc(@import("candidate.zig").EnglishSpan, chosen.len);
        for (chosen, english_spans) |s, *span| span.* = .{ .keys = s.range, .exact = s.exact };
        for (decoded[0..n], out) |sentence, *o| {
            var shown = try sentence.deepCopy(h.arena);
            shown.english_spans = english_spans;
            if (tail.items.len > 0) {
                shown.text = try std.mem.concat(h.arena, u8, &.{ shown.text, tail.items });
                shown.utf16_len = shown.utf16_len + unicode.utf16Len(tail.items);
            }
            o.* = .{ .sentence = shown, .score = sentence.score + extra };
        }
        return out;
    }
};

pub const Application = struct {
    candidates: []Candidate,
    /// Texts of the inserted English readings.
    complete_texts: []const []const u8,
    adopted: bool,
};

/// Add the English reading to a live preview when the typed keys support
/// it. Null = leave the preview alone.
pub fn applyEnglish(decoder: *const Lexicon, arena: Allocator, live: []const Candidate, keys: []const Key, english: *const EnglishLexicon, fuzzy: bool, tone_tolerance: bool, user_lex: ?*const user_lexicon.UserLexicon) !?Application {
    return applyEnglishCached(decoder, arena, live, keys, english, fuzzy, tone_tolerance, user_lex, null);
}

pub fn applyEnglishCached(decoder: *const Lexicon, arena: Allocator, live: []const Candidate, keys: []const Key, english: *const EnglishLexicon, fuzzy: bool, tone_tolerance: bool, user_lex: ?*const user_lexicon.UserLexicon, run_cache: ?*Lexicon.RunCache) !?Application {
    const min_word_length = default_min_word_length;
    if (english.isEmpty() or keys.len < min_word_length or keys.len > max_keys or live.len == 0) return null;
    var run: usize = 0;
    var longest: usize = 0;
    var bare_in_run: usize = 0;
    var best_has_bare = false;
    for (keys) |key| {
        const bare = key == .key and std.ascii.isAlphabetic(key.key);
        const latin = key == .latin;
        if (bare or latin) {
            run += 1;
            if (bare) bare_in_run += 1;
            if (run > longest) {
                longest = run;
                best_has_bare = bare_in_run > 0;
            }
        } else {
            run = 0;
            bare_in_run = 0;
        }
    }
    if (longest < min_word_length or !best_has_bare) return null;
    const pass = try mixedPass(decoder, arena, keys, english, .{
        .include_plain = false,
        .live_tail = true,
        .fuzzy = fuzzy,
        .tone_tolerance = tone_tolerance,
        .user_lexicon = user_lex,
        .run_cache = run_cache,
    });
    if (pass.candidates.len == 0) return null;
    const plain = pass.plain_score orelse return null;
    const best = pass.candidates[0];
    const margin = best.score - plain;
    if (margin < -suggest_window) return null;
    const adopted = margin >= auto_margin;
    var inserted: std.ArrayList(Candidate) = .empty;
    try inserted.append(arena, best.sentence);
    if (pass.candidates.len > 1 and best.score - pass.candidates[1].score < suggest_window) {
        try inserted.append(arena, pass.candidates[1].sentence);
    }
    var rest: std.ArrayList(Candidate) = .empty;
    for (live) |c| {
        const dup = for (inserted.items) |i| {
            if (std.mem.eql(u8, i.text, c.text)) break true;
        } else false;
        if (!dup) try rest.append(arena, c);
    }
    var ordered: std.ArrayList(Candidate) = .empty;
    if (adopted) {
        try ordered.appendSlice(arena, inserted.items);
        try ordered.appendSlice(arena, rest.items);
    } else {
        try ordered.appendSlice(arena, rest.items[0..@min(rest.items.len, 1)]);
        try ordered.appendSlice(arena, inserted.items);
        if (rest.items.len > 1) try ordered.appendSlice(arena, rest.items[1..]);
    }
    const texts = try arena.alloc([]const u8, inserted.items.len);
    for (inserted.items, texts) |c, *t| t.* = c.text;
    return .{ .candidates = ordered.items, .complete_texts = texts, .adopted = adopted };
}

test "english matches" {
    const english = try EnglishLexicon.create(std.testing.allocator, "hello\t-5\npython\t-9\nworld\t-6\n");
    defer english.destroy();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("python", (try english.matches(arena.allocator(), "pytohn", true))[0].word);
    try std.testing.expectEqual(@as(usize, 0), (try english.matches(arena.allocator(), "pyth", true)).len);
}

test "English deletion keys survive builder scratch reuse without duplicate postings" {
    const source = try std.testing.allocator.dupe(u8, "letter\t-5\nbetter\t-6\nsetter\t-7\nletter\t-4\n");
    defer std.testing.allocator.free(source);
    const english = try EnglishLexicon.create(std.testing.allocator, source);
    defer english.destroy();
    @memset(source, 0); // Neither dictionary nor index borrows the input.
    const shared = english.indexedIds("etter");
    try std.testing.expectEqual(@as(usize, 3), shared.len);
    for (shared, [_][]const u8{ "letter", "better", "setter" }) |wid, want|
        try std.testing.expectEqualStrings(want, english.wordText(wid));
    const repeated = english.indexedIds("leter");
    try std.testing.expectEqual(@as(usize, 1), repeated.len);
    try std.testing.expectEqualStrings("letter", english.wordText(repeated[0]));
    // Every posting slot is used exactly once: no growth slack.
    try std.testing.expectEqual(english.postings.len, english.del_post_start[english.deleteKeyCount()]);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const matches = try english.matches(arena.allocator(), "leter", true);
    try std.testing.expectEqualStrings("letter", matches[0].word);
    try std.testing.expectEqual(@as(f64, -4), matches[0].score);
}
