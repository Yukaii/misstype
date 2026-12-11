//! Lexicon trie and decoder: port of LexiconDecoder
//! (Sources/MisstypeCore/Lexicon.swift). Output must match Swift bit for
//! bit (core-zig/bench/compare.sh, tests/replay).
//!
//! Every decode function allocates its results in the caller's `arena`.
//! Not ported: the dev-only bigram overlay (MISSTYPE_BIGRAM).

const std = @import("std");
const keyboard = @import("keyboard.zig");
const unicode = @import("unicode.zig");
const candidate_mod = @import("candidate.zig");
const composition_mod = @import("composition.zig");
const user_lexicon = @import("user_lexicon.zig");
const channel_mod = @import("channel.zig");
const homophone = @import("homophone.zig");
const word_model = @import("word_model.zig");
const storage = @import("storage.zig");
const Syllable = keyboard.Syllable;
const Candidate = candidate_mod.Candidate;
const Span = candidate_mod.Span;
const Range = candidate_mod.Range;
const UserLexicon = user_lexicon.UserLexicon;
const Segment = composition_mod.Segment;
const Allocator = std.mem.Allocator;

pub const Entry = struct {
    text: []const u8,
    score: f64,
    /// Word-model target ID of `text`, resolved when a model is loaded
    /// (`no_lm_id` = not resolved: looked up on use).
    lm: u32 = no_lm_id,

    pub const no_lm_id = std.math.maxInt(u32);

    /// Best score first, text ascending (UTF-8 bytes) on ties, as in Swift.
    fn better(_: void, a: Entry, b: Entry) bool {
        return if (a.score == b.score) unicode.lessThan(a.text, b.text) else a.score > b.score;
    }
};

const Node = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// Single-syllable nodes only: entries rescored for toneless input
    /// (null = same as `entries`).
    toneless_entries: ?std.ArrayList(Entry) = null,

    fn tonelessOrEntries(self: *const Node) []const Entry {
        return if (self.toneless_entries) |t| t.items else self.entries.items;
    }
};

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

pub const WordOption = struct { text: []const u8, score: f64 };

pub const beam_width = 16;
/// Decode-time entries per node for multi-syllable input.
const decode_entries_per_node = 4;
const max_word_syllables = 8;
const max_states = 32;
/// Longest symbol-only run that can form one syllable.
const max_syllable_keys = 4;

/// A user dictionary word (see user_dictionary.zig).
pub const UserWord = struct { reading: []const u8, text: []const u8, weight: f64 };

pub const Lexicon = struct {
    arena: std.heap.ArenaAllocator,
    /// User dictionary texts and the pristine copies of touched nodes;
    /// reset by every `applyUserDictionary`.
    user_arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(Node) = .empty,
    /// (parent node << 32 | reading) -> child node. Node 0 is the root.
    children: std.AutoHashMapUnmanaged(u64, u32) = .empty,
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
    /// Touched nodes and what they held before the user overlay.
    pristine: std.ArrayList(Pristine) = .empty,
    user_word_count: usize = 0,
    /// Text addresses of user dictionary entries (each text is its own
    /// copy). Their weight ranks them on their own reading; a repair of a
    /// valid reading must not land on them, or weight 0 alone outweighs
    /// the exact input (不識之無 for ㄅㄨ ㄕ ㄓㄜ, docs/development.md).
    user_texts: std.AutoHashMapUnmanaged(usize, void) = .empty,

    const Pristine = struct { node: u32, entries: []Entry, toneless: ?[]Entry };

    fn homophoneInSearch(self: *const Lexicon) bool {
        return self.homophone != null and self.homophone_in_search > 0;
    }

    fn isUserWord(self: *const Lexicon, entry: Entry) bool {
        return self.user_texts.count() != 0 and self.user_texts.contains(@intFromPtr(entry.text.ptr));
    }

    /// `tsv` parts are concatenated (lexicon.tsv, local_phrases.tsv); rows
    /// are `reading-reading<TAB>text<TAB>score`. `toneless` rows override a
    /// single char's score when its syllable is typed without a tone.
    pub fn create(gpa: Allocator, tsv: []const []const u8, toneless: []const u8) !*Lexicon {
        const self = try gpa.create(Lexicon);
        self.* = .{ .arena = .init(gpa), .user_arena = .init(gpa) };
        errdefer self.destroy();
        const a = self.arena.allocator();
        try self.nodes.append(a, .{});
        for (tsv) |part| try self.addRows(part);
        for (self.nodes.items) |*node| std.mem.sort(Entry, node.entries.items, {}, Entry.better);
        try self.applyToneless(toneless);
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
        const owned = try a.dupe(u8, bytes);
        self.installWordModel(table.rebase(bytes, owned), try a.create(word_model.LogCache), null, null);
    }

    /// Takes `bytes` (allocated with the lexicon's allocator, freed with
    /// it, even when this fails) and `table`, already parsed from them: a
    /// file-backed model needs neither a second copy nor a second pass.
    pub fn adoptWordModel(self: *Lexicon, table: word_model.Table, bytes: []u8) !void {
        const cache = self.arena.allocator().create(word_model.LogCache) catch |err| {
            self.arena.child_allocator.free(bytes);
            return err;
        };
        self.installWordModel(table, cache, bytes, null);
    }

    /// As `adoptWordModel`, for a file mapping (`storage.mapBytes`): the
    /// model's pages stay file-backed instead of a heap copy. Unmaps
    /// `mapped`, even when this fails.
    pub fn adoptMappedWordModel(self: *Lexicon, table: word_model.Table, mapped: storage.Mapped) !void {
        const cache = self.arena.allocator().create(word_model.LogCache) catch |err| {
            storage.unmap(mapped);
            return err;
        };
        self.installWordModel(table, cache, null, mapped);
    }

    /// Switches to `table` (over `owned` or `mapped` when adopted, else over
    /// the arena) only once nothing can fail, then releases an earlier
    /// adopted model.
    fn installWordModel(self: *Lexicon, table: word_model.Table, cache: *word_model.LogCache, owned: ?[]u8, mapped: ?storage.Mapped) void {
        cache.* = .{};
        const previous = self.word_model_owned;
        const previous_mapped = self.word_model_mapped;
        self.word_model = table;
        self.word_model_cache = cache;
        self.word_model_owned = owned;
        self.word_model_mapped = mapped;
        if (previous) |old| self.arena.child_allocator.free(old);
        if (previous_mapped) |old| storage.unmap(old);
        self.resolveModelIds();
    }

    /// Every entry's word-model ID (`Entry.lm`), including the saved
    /// pristine copies a user dictionary overlay restores, so the IDs hold
    /// whichever of model and user dictionary comes first.
    fn resolveModelIds(self: *Lexicon) void {
        const m = self.word_model orelse return;
        for (self.nodes.items) |*node| {
            for (node.entries.items) |*e| e.lm = m.target(e.text);
            if (node.toneless_entries) |t| for (t.items) |*e| {
                e.lm = m.target(e.text);
            };
        }
        for (self.pristine.items) |saved| {
            for (saved.entries) |*e| e.lm = m.target(e.text);
            if (saved.toneless) |t| for (t) |*e| {
                e.lm = m.target(e.text);
            };
        }
    }

    fn modelId(self: *const Lexicon, text: []const u8) u32 {
        return if (self.word_model) |m| m.target(text) else Entry.no_lm_id;
    }

    pub fn destroy(self: *Lexicon) void {
        const gpa = self.arena.child_allocator;
        if (self.word_model_owned) |bytes| gpa.free(bytes);
        if (self.word_model_mapped) |bytes| storage.unmap(bytes);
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

    fn addRows(self: *Lexicon, tsv: []const u8) !void {
        const a = self.arena.allocator();
        var lines = std.mem.tokenizeScalar(u8, tsv, '\n');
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
            const fits = while (syllables.next()) |part| : (n += 1) {
                if (n == max_word_syllables) break false;
                parts[n] = part;
            } else true;
            if (!fits or n == 0) continue;
            const node = try self.walkCreate(parts[0..n]);
            try self.nodes.items[node].entries.append(a, .{ .text = try a.dupe(u8, fields[1]), .score = score });
            self.entry_count += 1;
        }
    }

    /// Trie node for a reading path, created (with its readings) on demand.
    fn walkCreate(self: *Lexicon, parts: []const []const u8) !u32 {
        const a = self.arena.allocator();
        var node: u32 = 0;
        for (parts) |reading| {
            const id = try self.intern(reading);
            const key = (@as(u64, node) << 32) | id;
            const slot = try self.children.getOrPut(a, key);
            if (!slot.found_existing) {
                slot.value_ptr.* = @intCast(self.nodes.items.len);
                try self.nodes.append(a, .{});
            }
            node = slot.value_ptr.*;
        }
        return node;
    }

    fn intern(self: *Lexicon, reading: []const u8) !ReadingId {
        const a = self.arena.allocator();
        if (self.reading_ids.get(reading)) |id| return id;
        const name = try a.dupe(u8, reading);
        const id: ReadingId = @intCast(self.reading_names.items.len);
        try self.reading_names.append(a, name);
        try self.reading_ids.put(a, name, id);
        const base = keyboard.withoutTone(name, try a.alloc(u8, name.len));
        const slot = try self.toneless.getOrPut(a, base);
        if (!slot.found_existing) {
            slot.value_ptr.* = .empty;
            var end: usize = 0;
            while (end < base.len) {
                end += std.unicode.utf8ByteSequenceLength(base[end]) catch 1;
                try self.reading_prefixes.put(a, base[0..@min(end, base.len)], {});
            }
        }
        try slot.value_ptr.append(a, id);
        return id;
    }

    fn applyToneless(self: *Lexicon, tsv: []const u8) !void {
        const a = self.arena.allocator();
        // reading -> text -> score, last row wins (Swift dictionary assignment).
        var overrides: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(f64)) = .empty;
        var lines = std.mem.tokenizeScalar(u8, tsv, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "#")) continue;
            var fields: [3][]const u8 = undefined;
            if (!splitFields(line, &fields)) continue;
            const score = std.fmt.parseFloat(f64, fields[2]) catch continue;
            if (!std.math.isFinite(score)) continue;
            const slot = try overrides.getOrPut(a, fields[0]);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            try slot.value_ptr.put(a, fields[1], score);
        }
        var groups = overrides.iterator();
        while (groups.next()) |group| {
            const id = self.reading_ids.get(group.key_ptr.*) orelse continue;
            const child_id = self.children.get(id) orelse continue; // root << 32 == 0
            const node = &self.nodes.items[child_id];
            var rescored: std.ArrayList(Entry) = try .initCapacity(a, node.entries.items.len);
            for (node.entries.items) |entry| {
                rescored.appendAssumeCapacity(.{ .text = entry.text, .score = group.value_ptr.get(entry.text) orelse entry.score });
            }
            std.mem.sort(Entry, rescored.items, {}, Entry.better);
            node.toneless_entries = rescored;
        }
    }

    pub fn readingName(self: *const Lexicon, id: ReadingId) []const u8 {
        return self.reading_names.items[id];
    }

    fn child(self: *const Lexicon, node: u32, reading: ReadingId) ?u32 {
        return self.children.get((@as(u64, node) << 32) | reading);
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
        // Snapshot before phonetic confusions: the edit tiers stay gated on
        // no clean reading, phonetic confusions ride along always.
        const clean_empty = scored.list.items.len == 0;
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
            var ordered_buf: [3]u8 = undefined;
            if (!toneless_probe) if (keyboard.slotOrdered(base, &ordered_buf)) |ordered| {
                try r.consider(ordered, 4, true, word_only, false);
            };
            for (base, 0..) |typed, index| {
                for (keyboard.neighbors(typed)) |replacement| {
                    @memcpy(keys[0..base.len], base);
                    keys[index] = replacement;
                    try r.consider(keys[0..base.len], 5, true, word_only, false);
                }
                if (index + 1 < base.len) {
                    @memcpy(keys[0..base.len], base);
                    std.mem.swap(u8, &keys[index], &keys[index + 1]);
                    try r.consider(keys[0..base.len], 4, true, word_only, false);
                }
                if (base.len > 1) {
                    @memcpy(keys[0..index], base[0..index]);
                    @memcpy(keys[index .. base.len - 1], base[index + 1 ..]);
                    try r.consider(keys[0 .. base.len - 1], 6, true, word_only, false);
                }
            }
        }
        // Dropped key that still spells a valid reading (toned only).
        if (!clean_empty and !toneless_probe) {
            for (try keyboard.slotCompletions(arena, base)) |completed| {
                try r.consider(completed, 6, true, true, false);
            }
        }
        // Insertion: the most speculative class, only on no clean reading.
        if (clean_empty and base.len < max_syllable_keys) {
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
                const slice = keys[start .. start + len];
                const all_symbols = for (slice) |k| {
                    if (!keyboard.isSymbol(k)) break false;
                } else true;
                if (!all_symbols) continue;
                const probe = Syllable{ .keys = slice, .tone = null };
                const options = try self.alternativesWith(arena, probe, fuzzy, tone_tolerance, len == keys.len);
                if (options.len == 0) continue;
                const best = options[0].cost;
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
    /// one syllable, else 16).
    pub fn segmentOptions(self: *const Lexicon, arena: Allocator, syllables: []const Syllable, span: Range, fuzzy: bool, tone_tolerance: bool) ![]WordOption {
        if (span.isEmpty() or span.len() > 8 or span.end > syllables.len) return &.{};
        const options = try arena.alloc([]Option, syllables.len);
        for (span.start..span.end) |i| options[i] = try self.alternatives(arena, syllables[i], fuzzy, tone_tolerance);
        var found: std.StringArrayHashMapUnmanaged(f64) = .empty;
        const Walker = struct {
            lexicon: *const Lexicon,
            arena: Allocator,
            options: []const []Option,
            span: Range,
            found: *std.StringArrayHashMapUnmanaged(f64),

            fn walk(w: @This(), node: u32, index: usize, penalty: f64, valid_repair: bool) !void {
                if (index == w.span.end) {
                    for (w.lexicon.nodes.items[node].entries.items) |entry| {
                        if (valid_repair and w.lexicon.isUserWord(entry)) continue;
                        const score = entry.score - penalty;
                        const slot = try w.found.getOrPut(w.arena, entry.text);
                        if (slot.found_existing and slot.value_ptr.* >= score) continue;
                        slot.value_ptr.* = score;
                    }
                    return;
                }
                for (w.options[index]) |o| {
                    if (o.word_only and w.span.len() == 1) continue;
                    const next = w.lexicon.child(node, o.reading) orelse continue;
                    try w.walk(next, index + 1, penalty + o.cost, valid_repair or o.on_valid);
                }
            }
        };
        try (Walker{ .lexicon = self, .arena = arena, .options = options, .span = span, .found = &found }).walk(0, span.start, 0, false);
        const out = try arena.alloc(WordOption, found.count());
        for (found.keys(), found.values(), out) |text, score, *o| o.* = .{ .text = text, .score = score };
        std.mem.sort(WordOption, out, {}, struct {
            fn lt(_: void, a: WordOption, b: WordOption) bool {
                return if (a.score == b.score) unicode.lessThan(a.text, b.text) else a.score > b.score;
            }
        }.lt);
        return if (span.len() == 1) out else out[0..@min(out.len, 16)];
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
                    const has = for (w.lexicon.nodes.items[node].entries.items) |e| {
                        if (unicode.equal(e.text, w.text)) break true;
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
    fn repairComplete(self: *const Lexicon, arena: Allocator, syllable: Syllable, tone_tolerance: bool) ![]const []const Syllable {
        var out: std.ArrayList([]const Syllable) = .empty;
        // Swift passes no toneTolerance here: the default (true) applies.
        if ((try self.alternatives(arena, syllable, false, true)).len > 0) {
            try out.append(arena, try one(arena, syllable));
            // An apical initial can be a complete syllable before a vowel
            // in a valid tone-closed run (十 + 五 / 屬). Explore this only
            // when an exact dictionary word supports the two syllables;
            // arbitrary char splits crowd the beam and cost every later key.
            if (!self.split_valid_tone_runs or syllable.keys.len < 2 or
                std.mem.indexOfScalar(u8, "5tgbyhn", syllable.keys[0]) == null)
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
                    if (self.nodes.items[word].entries.items.len == 0) continue;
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
            const tail = Syllable{ .keys = keys[keys.len - tail_len ..], .tone = syllable.tone };
            if ((try self.alternativesWith(arena, tail, false, tone_tolerance, false)).len == 0) continue;
            const leads = try self.segmentations(arena, keys[0 .. keys.len - tail_len], false, tone_tolerance);
            const options = try arena.alloc([]const Syllable, @min(leads.len, 6));
            for (leads[0..options.len], options) |lead, *o| o.* = try concat(arena, lead, &.{tail});
            try by_tail.append(arena, options);
        }
        const reordered = try self.slotReorderable(arena, syllable, tone_tolerance);
        const cap: usize = if (reordered) 11 else 12;
        ranks: for (0..6) |rank| {
            for (by_tail.items) |options| {
                if (rank >= options.len) continue;
                try out.append(arena, options[rank]);
                if (out.items.len >= cap) break :ranks;
            }
        }
        if (out.items.len == 0) {
            if (keys.len <= max_syllable_keys) try out.append(arena, try one(arena, syllable));
            const max_tail: usize = @min(3, keys.len - 1);
            for (1..max_tail + 1) |tail_len| {
                const leads = try self.segmentations(arena, keys[0 .. keys.len - tail_len], false, tone_tolerance);
                if (leads.len == 0) continue;
                try out.append(arena, try concat(arena, leads[0], &.{.{ .keys = keys[keys.len - tail_len ..], .tone = syllable.tone }}));
            }
        }
        if (reordered) {
            const has = for (out.items) |o| {
                if (o.len == 1 and o[0].eql(syllable)) break true;
            } else false;
            if (!has) try out.append(arena, try one(arena, syllable));
        }
        return out.items;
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

    pub const DecodeOptions = struct {
        fuzzy: bool = true,
        tone_tolerance: bool = true,
        user_lexicon: ?*const UserLexicon = null,
        locked: ?*const UserLexicon = null,
        /// What precedes the first run: the session's last committed word
        /// (`.word`), English or digits (`.latin`), or nothing (`.start`).
        /// Later runs of a mixed span get `.latin` after an English word or
        /// number in the same clause and `.start` after punctuation. Only a
        /// word model reads it: its first word is scored after this
        /// instead of after sentence start.
        before: Before = .start,
        /// Run the recovery lane (`recover`): typo readings one pick away
        /// in the candidate list. Off where scores are compared across
        /// hypotheses (the English pass), since the lane's are placed, not
        /// earned.
        recover: bool = true,
    };

    /// Decode tone-terminated syllables plus an unsegmented pending key run.
    pub fn decodeComposition(self: *const Lexicon, arena: Allocator, complete: []const Syllable, pending: []const u8, opts: DecodeOptions) ![]Candidate {
        const tone_tolerance = opts.tone_tolerance;
        var expanded: std.ArrayList([]const Syllable) = .empty;
        var expanded_cost: std.ArrayList(f64) = .empty;
        try expanded.append(arena, &.{});
        try expanded_cost.append(arena, 0);
        const Next = struct { syllables: []const Syllable, cost: f64, order: usize };
        for (complete) |syllable| {
            const options = try self.repairComplete(arena, syllable, tone_tolerance);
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
        if (pending.len > 0) {
            segment_options = try self.segmentations(arena, pending, false, tone_tolerance);
            if (segment_options.len == 0 and opts.fuzzy) {
                segment_options = try self.segmentations(arena, pending, true, tone_tolerance);
            }
            if (segment_options.len == 0) {
                return self.decode(arena, try concat(arena, complete, &.{.{ .keys = pending, .tone = null }}), opts);
            }
        }
        var merger: Merger = .{ .lexicon = self, .arena = arena, .opts = opts };
        for (expanded.items) |prefix| {
            for (segment_options) |segmentation| {
                if (merger.budget <= 0) break;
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
            for (try self.segmentations(arena, pending, true, tone_tolerance)) |segmentation| {
                if (extra >= 6 or merger.budget <= 0) break;
                if (clean_forms.contains(try form(arena, segmentation))) continue;
                extra += 1;
                for (expanded.items[0..@min(expanded.items.len, 3)]) |prefix| {
                    if (merger.budget <= 0) break;
                    try merger.merge(try concat(arena, prefix, segmentation));
                }
            }
        }
        // The experimental gate keeps all repair search off while a clean
        // candidate exists; the recovery lane is repair search too.
        if (opts.fuzzy and opts.recover and !(self.repair_requires_no_clean and has_clean))
            try self.recover(arena, &merger, tone_tolerance);
        return merger.finish();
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

    const Merger = struct {
        lexicon: *const Lexicon,
        arena: Allocator,
        opts: DecodeOptions,
        merged: std.ArrayList(Candidate) = .empty,
        by_text: std.StringHashMapUnmanaged(usize) = .empty,
        unbounded: bool = false,
        budget: i32 = 12,
        /// Best score without learned picks, and the split it came from.
        plain_best: ?f64 = null,
        plain_split: []const Syllable = &.{},

        fn best(m: *const Merger) ?Candidate {
            const items = m.merged.items;
            if (items.len == 0) return null;
            if (!m.unbounded) return items[0];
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

        pub fn sameSplit(a: []const Syllable, b: []const Syllable) bool {
            if (a.len != b.len) return false;
            for (a, b) |x, y| {
                if (!std.mem.eql(u8, x.keys, y.keys) or x.tone != y.tone) return false;
            }
            return true;
        }

        fn merge(m: *Merger, syllables: []const Syllable) !void {
            const decoded = try m.lexicon.decode(m.arena, syllables, m.opts);
            for (decoded) |c| {
                const plain = c.score - c.learned;
                if (m.plain_best == null or plain > m.plain_best.?) {
                    m.plain_best = plain;
                    m.plain_split = syllables;
                }
            }
            try m.insert(syllables.len, decoded, 0);
            m.budget -= 1;
        }

        /// `room`: beam slots beyond `beam_width` (the recovery lane's, so
        /// its candidates never evict the decoder's own).
        fn insert(m: *Merger, syllable_count: usize, decoded: []const Candidate, room: usize) !void {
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
                        if (candidate_mod.better(c, existing.*)) existing.* = c;
                    } else {
                        slot.value_ptr.* = m.merged.items.len;
                        try m.merged.append(m.arena, c);
                    }
                }
            } else {
                // Stability per merged text, kept in step with `merged` (see `sameText`).
                var stable: std.ArrayList(bool) = .empty;
                for (m.merged.items) |existing| try stable.append(m.arena, unicode.canonicalStable(existing.text));
                for (decoded) |c| {
                    const c_stable = unicode.canonicalStable(c.text);
                    var skip = false;
                    for (m.merged.items, 0..) |existing, i| {
                        if (!sameText(existing.text, stable.items[i], c.text, c_stable)) continue;
                        if (existing.score >= c.score) {
                            skip = true;
                        } else {
                            _ = m.merged.orderedRemove(i);
                            _ = stable.orderedRemove(i);
                        }
                        break;
                    }
                    if (skip) continue;
                    try m.merged.append(m.arena, c);
                    try stable.append(m.arena, c_stable);
                }
                std.mem.sort(Candidate, m.merged.items, {}, struct {
                    fn lt(_: void, a: Candidate, b: Candidate) bool {
                        return candidate_mod.better(a, b);
                    }
                }.lt);
                m.merged.shrinkRetainingCapacity(@min(m.merged.items.len, beam_width + room));
            }
        }
    };

    const recovery_room: usize = 3;
    /// Reading options per syllable in the recovery lane (`max_alternatives`).
    const recovery_alternatives = 32;
    const recovery_joins = 3;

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
    fn recover(self: *const Lexicon, arena: Allocator, merger: *Merger, tone_tolerance: bool) !void {
        const top = merger.best() orelse return;
        const split = merger.plain_split;
        var lane_lexicon = self.*;
        lane_lexicon.repair_valid_readings = true;
        lane_lexicon.max_alternatives = recovery_alternatives;
        var lane: Merger = .{ .lexicon = &lane_lexicon, .arena = arena, .opts = merger.opts };
        try lane.merge(split);
        // A stray key read as a syllable of its own (ㄅㄟ|ㄢ for ㄅㄢ,
        // ㄨㄟ|ㄤ in 為昂什麼, ㄇㄣ|ㄤ˙ for ㄇㄣ˙): join it to its neighbor and
        // let the usual repair drop it. Each join is a decode of the whole
        // run, so only where the stray is likely: a one-key syllable that is
        // a final (ㄢ, ㄤ; rarely a syllable of its own, unlike 一 or 是), or
        // a syllable the winning reading leaves as a one-character word.
        // The variants need only the usual repairs: decode them at normal cost.
        var variants: Merger = .{ .lexicon = self, .arena = arena, .opts = merger.opts };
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
        const shift = @max(0, found[0].score - top.score + 1e-3);
        var added: std.ArrayList(Candidate) = .empty;
        const merged_stable = try arena.alloc(bool, merger.merged.items.len);
        for (merger.merged.items, merged_stable) |existing, *st| st.* = unicode.canonicalStable(existing.text);
        var added_stable: [recovery_room]bool = undefined;
        for (found) |c| {
            const c_stable = unicode.canonicalStable(c.text);
            if (hasText(merger.merged.items, merged_stable, c.text, c_stable) or
                hasText(added.items, added_stable[0..added.items.len], c.text, c_stable)) continue;
            var moved = c;
            moved.score -= shift;
            moved.recovered = true;
            added_stable[added.items.len] = c_stable;
            try added.append(arena, moved);
            if (added.items.len == recovery_room) break;
        }
        try merger.insert(split.len, added.items, merger.merged.items.len -| beam_width + recovery_room);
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
        for (segments) |segment| switch (segment) {
            .syllable => |s| try runs.items[runs.items.len - 1].append(arena, s),
            .punct, .latin => |mark| {
                try runs.append(arena, .empty);
                try seps.append(arena, mark);
                try latin_before.append(arena, segment == .latin and latinWord(mark));
            },
        };
        const run_tops = try arena.alloc([]const Candidate, runs.items.len);
        var non_empty_runs: usize = 0;
        var single_syllable_run = false;
        for (runs.items, 0..) |run, index| {
            const trailing = index == runs.items.len - 1;
            var run_opts = opts;
            run_opts.before = if (index == 0) opts.before else if (latin_before.items[index]) .latin else .start;
            var pins: ?UserLexicon = null;
            if (opts.locked) |locked| pins = try locked.pinsForRun(index);
            defer if (pins) |*p| p.deinit();
            run_opts.locked = if (pins) |*p| p else null;
            const tops = try self.decodeComposition(arena, run.items, if (trailing) pending else &.{}, run_opts);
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

    /// Top candidates for syllables, best first.
    pub fn decode(self: *const Lexicon, arena: Allocator, syllables: []const Syllable, opts: DecodeOptions) ![]Candidate {
        if (syllables.len == 0) return &.{};
        const options = try arena.alloc([]Option, syllables.len);
        for (syllables, options) |syllable, *out| out.* = try self.alternatives(arena, syllable, opts.fuzzy, opts.tone_tolerance);
        return self.decodeOptions(arena, syllables, options, opts.user_lexicon, opts.locked, opts.before);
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

    const Beam = struct {
        items: [beam_width]Candidate = undefined,
        /// Per item: its text is canonically stable (see `sameText`).
        stable: [beam_width]bool = undefined,
        len: usize = 0,

        fn slice(beam: *const Beam) []const Candidate {
            return beam.items[0..beam.len];
        }

        fn admits(beam: *const Beam, score: f64) bool {
            return beam.len < beam_width or score >= beam.items[beam_width - 1].score;
        }

        fn add(beam: *Beam, candidate: Candidate, stable: bool) void {
            for (beam.slice(), 0..) |existing, i| {
                if (!sameText(existing.text, beam.stable[i], candidate.text, stable)) continue;
                if (existing.score >= candidate.score) return;
                std.mem.copyForwards(Candidate, beam.items[i .. beam.len - 1], beam.items[i + 1 .. beam.len]);
                std.mem.copyForwards(bool, beam.stable[i .. beam.len - 1], beam.stable[i + 1 .. beam.len]);
                beam.len -= 1;
                break;
            }
            var position = beam.len;
            for (beam.slice(), 0..) |existing, i| {
                if (candidate_mod.better(candidate, existing)) {
                    position = i;
                    break;
                }
            }
            if (position == beam_width) return;
            // usize, not the u4 @min would infer from beam_width - 1.
            const last: usize = @min(beam.len, beam_width - 1);
            std.mem.copyBackwards(Candidate, beam.items[position + 1 .. last + 1], beam.items[position..last]);
            std.mem.copyBackwards(bool, beam.stable[position + 1 .. last + 1], beam.stable[position..last]);
            beam.items[position] = candidate;
            beam.stable[position] = stable;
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
        /// Per span: the texts of `span` and `input` (`contains`) and every
        /// map `hasPin(span|input)` would consult past the entry cap.
        exact: ?*const user_lexicon.Texts = null,
        beyond: std.ArrayList(*const user_lexicon.Texts) = .empty,
        /// Per prefix: the positional maps "len@span" and "len@input".
        positional_span: [beam_width]?*const user_lexicon.Texts = @splat(null),
        positional_input: [beam_width]?*const user_lexicon.Texts = @splat(null),

        const AtKey = struct { key: []const u8, texts: *const user_lexicon.Texts };

        fn init(arena: Allocator, locked: *const UserLexicon) !PinLookup {
            var at_keys: std.ArrayList(AtKey) = .empty;
            var stable = true;
            for (locked.entries.keys(), locked.entries.values()) |key, *texts| {
                stable = stable and unicode.canonicalStable(key);
                if (std.mem.indexOfScalar(u8, key, '@') != null) try at_keys.append(arena, .{ .key = key, .texts = texts });
            }
            return .{ .locked = locked, .at_keys = at_keys.items, .stable = stable };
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

        fn positional(p: *const PinLookup, arena: Allocator, key: *std.ArrayList(u8), readings: []const u8, possible: bool, prefixes: []const Candidate, out: *[beam_width]?*const user_lexicon.Texts) !void {
            for (prefixes, 0..) |prefix, i| {
                out[i] = null;
                if (!possible) continue;
                key.clearRetainingCapacity();
                try key.print(arena, "{d}@{s}", .{ prefix.utf16_len, readings });
                out[i] = p.locked.entries.getPtr(key.items);
            }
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
            try p.positional(arena, key, span, span_suffix or !p.stable or !unicode.canonicalStable(span), prefixes, &p.positional_span);
            const other = !std.mem.eql(u8, span, input);
            try p.positional(arena, key, input, other and (input_suffix or !p.stable or !unicode.canonicalStable(input)), prefixes, &p.positional_input);
        }

        fn anyBeyond(p: *const PinLookup, text: []const u8) bool {
            for (p.beyond.items) |t| if (t.contains(text)) return true;
            return false;
        }
    };

    /// Decode with caller-supplied reading options per syllable.
    pub fn decodeOptions(self: *const Lexicon, arena: Allocator, syllables: []const Syllable, options: []const []Option, user_lexicon_: ?*const UserLexicon, locked: ?*const UserLexicon, before: Before) ![]Candidate {
        if (syllables.len == 0 or options.len != syllables.len) return &.{};
        const context_rules = if (user_lexicon_) |u| try u.contextRules(arena) else null;
        const settled_units = if (locked) |l| try l.settledUnits(arena) else null;
        const settled_dense = if (settled_units) |units| try denseUnits(arena, units) else null;
        const locked_nonempty = if (locked) |l| !l.isEmpty() else false;
        const single = syllables.len == 1;
        var single_items: std.ArrayList(Candidate) = .empty;
        var single_index: std.StringHashMapUnmanaged(usize) = .empty;
        const paths = try arena.alloc(Beam, syllables.len + 1);
        for (paths) |*beam| beam.* = .{};
        paths[0].add(Candidate.empty(), true);
        var states: std.ArrayList(State) = .empty;
        var next: std.ArrayList(State) = .empty;
        var span_key: std.ArrayList(u8) = .empty;
        var pin_key: std.ArrayList(u8) = .empty;
        var input_key: std.ArrayList(u8) = .empty;
        var pins: ?PinLookup = if (locked) |l| try PinLookup.init(arena, l) else null;
        var previous_words: [beam_width][]const u8 = undefined;
        // Word model: histories resolved once per span start, targets once per entry.
        const model: ?word_model.Table = if (self.word_model != null and self.word_model_weight > 0) self.word_model.? else null;
        var model_history: [beam_width]u32 = undefined;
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
        for (0..syllables.len) |start| {
            if (paths[start].len == 0) continue;
            const prefixes = paths[start].items;
            const prefix_count = paths[start].len;
            // Unresolved: the raw reading stands in, at a heavy cost.
            var raw_buf: [Syllable.max_reading_bytes]u8 = undefined;
            const raw = syllables[start].reading(&raw_buf);
            const raw_stable = unicode.canonicalStable(raw);
            const raw_history: u32 = if (model) |m| m.history(raw) else 0;
            for (prefixes[0..prefix_count], paths[start].stable[0..prefix_count]) |prefix, prefix_stable| {
                if (single) {
                    try addUnbounded(arena, &single_items, &single_index, try extend(arena, prefix, raw, prefix.score - 100, prefix.repairs, prefix.unresolved + 1, start, start + 1, Span.no_node));
                } else if (paths[start + 1].admits(prefix.score - 100)) {
                    var raw_candidate = try extend(arena, prefix, raw, prefix.score - 100, prefix.repairs, prefix.unresolved + 1, start, start + 1, Span.no_node);
                    raw_candidate.lm_history = raw_history;
                    paths[start + 1].add(raw_candidate, prefix_stable and raw_stable);
                }
            }
            if (context_rules != null or self.homophoneInSearch()) {
                for (prefixes[0..prefix_count], 0..) |prefix, i| {
                    previous_words[i] = "";
                    if (prefix.alignment.len == 0) continue;
                    const last = prefix.alignment[prefix.alignment.len - 1];
                    if (last.chars.end > prefix.utf16_len) continue;
                    previous_words[i] = try unicode.utf16Slice(arena, prefix.text, last.chars.start, last.chars.end);
                }
            }
            // The model's history is the prefix's last word, whose ID the
            // prefix carries (`lm_history`; a word's target ID is also its
            // history ID); sentence start, `<latin>` or the committed word
            // before the first.
            if (model) |m| for (prefixes[0..prefix_count], 0..) |prefix, i| {
                const first = prefix.alignment.len == 0;
                model_history[i] = if (first and first_history != null)
                    first_history.?
                else if (first or prefix.alignment[prefix.alignment.len - 1].chars.end > prefix.utf16_len)
                    m.history("")
                else
                    prefix.lm_history;
            };
            states.clearRetainingCapacity();
            try states.append(arena, .{ .node = 0, .penalty = 0, .repairs = 0, .depth = 0, .readings = undefined });
            for (start..@min(syllables.len, start + max_word_syllables)) |end| {
                if (locked_nonempty) {
                    input_key.clearRetainingCapacity();
                    try candidate_mod.appendKey(&input_key, arena, syllables[start .. end + 1]);
                }
                next.clearRetainingCapacity();
                for (states.items) |state| {
                    for (options[end]) |option| {
                        const child_node = self.child(state.node, option.reading) orelse continue;
                        var grown = State{ .node = child_node, .penalty = state.penalty + option.cost, .repairs = state.repairs + option.correction, .depth = state.depth + 1, .readings = state.readings };
                        grown.learning_tones_match = state.learning_tones_match and learningToneMatches(syllables[end], self.readingName(option.reading));
                        grown.valid_repair = state.valid_repair or option.on_valid;
                        grown.readings[state.depth] = option.reading;
                        try next.append(arena, grown);
                        if (option.word_only and end == start) continue;
                        // Single-syllable inputs ARE homophone browsing: walk
                        // the full node. Longer spans pay per extra entry.
                        const node = &self.nodes.items[child_node];
                        const entries = if (end == start and syllables[start].tone == null)
                            node.tonelessOrEntries()
                        else
                            node.entries.items;
                        // An inner trie node (a word's leading syllables) holds no words.
                        if (entries.len == 0) continue;
                        const cap: usize = if (syllables.len == 1) entries.len else decode_entries_per_node;
                        span_key.clearRetainingCapacity();
                        for (grown.readings[0..grown.depth]) |id| {
                            const s = span_key.items.len;
                            try span_key.appendSlice(arena, self.readingName(id));
                            span_key.shrinkRetainingCapacity(s + keyboard.withoutTone(span_key.items[s..], span_key.items[s..]).len);
                        }
                        const rules: ?[]const user_lexicon.ContextRule = if (grown.learning_tones_match) (if (context_rules) |cr| (if (cr.get(span_key.items)) |list| list.items else null) else null) else null;
                        if (pins) |*p| try p.forSpan(arena, &pin_key, span_key.items, input_key.items, locked_nonempty, prefixes[0..prefix_count]);
                        for (entries, 0..) |entry, rank| {
                            if (grown.valid_repair and self.isUserWord(entry)) continue;
                            // The cap trims the beam, never a user's pick.
                            if (rank >= cap) {
                                if (!locked_nonempty) break;
                                // Nothing past the cap is pinned: the rest would all be skipped.
                                if (pins.?.beyond.items.len == 0) break;
                                if (!pins.?.anyBeyond(entry.text)) continue;
                            }
                            const legacy_pinned = if (pins) |*p| (if (p.exact) |t| t.contains(entry.text) else false) else false;
                            const learned: f64 = if (grown.learning_tones_match and (end > start or syllables.len == 1))
                                (if (user_lexicon_) |u| u.bonus(span_key.items, entry.text) else 0)
                            else
                                0;
                            var target_id: ?u32 = null;
                            var entry_stable: ?bool = null;
                            for (prefixes[0..prefix_count], 0..) |prefix, index| {
                                var pinned = legacy_pinned;
                                // Positional picks ("len@readings") name the span or the
                                // captured input, which can differ from this repaired path.
                                if (!pinned) if (pins) |*p| {
                                    if (p.positional_span[index]) |t| pinned = t.contains(entry.text);
                                    if (!pinned) if (p.positional_input[index]) |t| {
                                        pinned = t.contains(entry.text);
                                    };
                                };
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
                                const pin_term: f64 = if (pinned) user_lexicon.pin_bonus else 0;
                                const boost = self.learned_scale * (learned + contextual) + pin_term + settled_hits * user_lexicon.pin_bonus;
                                var language_score = entry.score;
                                if (model) |m| {
                                    // log P <= 0, so the model can only lower this entry's score below
                                    // (1 - weight) * score: skip the lookup when even that misses the beam.
                                    const ceiling = (1 - self.word_model_weight) * entry.score + 1e-9;
                                    if (!single and !self.homophoneInSearch() and
                                        !paths[end + 1].admits(prefix.score + ceiling - state.penalty - option.cost + boost - self.word_penalty)) continue;
                                    if (target_id == null) target_id = if (entry.lm != Entry.no_lm_id) entry.lm else m.target(entry.text);
                                    const log_p = if (boundary != null and start == 0)
                                        @log(m.conditional(model_history[index], target_id.?) + boundary.? * m.conditional(start_history, target_id.?))
                                    else if (self.word_model_cache) |cache| cache.logConditional(m, model_history[index], target_id.?) else @log(m.conditional(model_history[index], target_id.?));
                                    language_score = entry.score + self.word_model_weight * (log_p - entry.score);
                                }
                                if (self.homophoneInSearch() and previous_words[index].len > 0)
                                    language_score += self.homophone_in_search * self.homophone.?.bonus(previous_words[index], entry.text);
                                const score = prefix.score + language_score - state.penalty - option.cost + boost - self.word_penalty;
                                if (!single and !paths[end + 1].admits(score)) continue;
                                var grown_candidate = try extend(arena, prefix, entry.text, score, prefix.repairs + state.repairs + option.correction, prefix.unresolved, start, end + 1, child_node);
                                grown_candidate.learned = prefix.learned + learned;
                                if (model) |m| grown_candidate.lm_history = if (entry.text.len == 0) m.history("") else target_id.?;
                                if (single) {
                                    try addUnbounded(arena, &single_items, &single_index, grown_candidate);
                                } else {
                                    if (entry_stable == null) entry_stable = unicode.canonicalStable(entry.text);
                                    paths[end + 1].add(grown_candidate, paths[start].stable[index] and entry_stable.?);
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
        const final = if (single) blk: {
            std.mem.sort(Candidate, single_items.items, {}, struct {
                fn lt(_: void, a: Candidate, b: Candidate) bool {
                    return candidate_mod.better(a, b);
                }
            }.lt);
            break :blk single_items.items;
        } else paths[syllables.len].slice();
        const out = try arena.alloc(Candidate, final.len);
        const runs = try arena.alloc(Range, 1);
        runs[0] = Range.of(0, syllables.len);
        for (final, out) |c, *o| {
            o.* = c;
            o.syllables = syllables;
            o.runs = runs;
        }
        if (self.homophone != null and !(self.word_model != null and self.word_model_weight > 0) and !self.homophoneInSearch()) self.rerankHomophones(arena, out);
        return out;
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

    fn extend(arena: Allocator, prefix: Candidate, word: []const u8, score: f64, repairs_: i32, unresolved: i32, syllable_start: usize, syllable_end: usize, node: u32) !Candidate {
        const word_units = unicode.utf16Len(word);
        const alignment = try arena.alloc(Span, prefix.alignment.len + 1);
        @memcpy(alignment[0..prefix.alignment.len], prefix.alignment);
        alignment[prefix.alignment.len] = .{
            .syllables = Range.of(syllable_start, syllable_end),
            .chars = .{ .start = prefix.utf16_len, .end = prefix.utf16_len + word_units },
            .node = node,
        };
        return .{
            .text = try std.mem.concat(arena, u8, &.{ prefix.text, word }),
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
    /// node. Empty restores the built-in lexicon exactly. Readings and nodes
    /// a word introduced stay (empty), as in Swift.
    pub fn applyUserDictionary(self: *Lexicon, added: []const UserWord, excluded: []const UserWord) !void {
        const a = self.arena.allocator();
        for (self.pristine.items) |saved| {
            const node = &self.nodes.items[saved.node];
            node.entries.clearRetainingCapacity();
            try node.entries.appendSlice(a, saved.entries);
            if (saved.toneless) |t| {
                node.toneless_entries.?.clearRetainingCapacity();
                try node.toneless_entries.?.appendSlice(a, t);
            } else node.toneless_entries = null;
        }
        self.pristine = .empty;
        _ = self.user_arena.reset(.retain_capacity);
        self.user_word_count = 0;
        self.user_texts = .empty;
        if (added.len == 0 and excluded.len == 0) return;
        const u = self.user_arena.allocator();
        var touched: std.AutoHashMapUnmanaged(u32, void) = .empty;
        for (added) |word| {
            var parts: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, word.reading, '-');
            while (it.next()) |p| try parts.append(u, p);
            const node_id = try self.walkCreate(parts.items);
            try self.touch(&touched, node_id);
            const node = &self.nodes.items[node_id];
            const text = try u.dupe(u8, word.text);
            try self.user_texts.put(u, @intFromPtr(text.ptr), {});
            removeText(&node.entries, text);
            const lm = self.modelId(text);
            try node.entries.append(a, .{ .text = text, .score = word.weight, .lm = lm });
            std.mem.sort(Entry, node.entries.items, {}, Entry.better);
            if (node.toneless_entries) |*t| {
                removeText(t, text);
                try t.append(a, .{ .text = text, .score = word.weight, .lm = lm });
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
            const node = &self.nodes.items[n];
            const has = for (node.entries.items) |e| {
                if (unicode.equal(e.text, word.text)) break true;
            } else false;
            if (!has) continue;
            try self.touch(&touched, n);
            removeText(&node.entries, word.text);
            if (node.toneless_entries) |*t| removeText(t, word.text);
        }
    }

    fn touch(self: *Lexicon, touched: *std.AutoHashMapUnmanaged(u32, void), node_id: u32) !void {
        const u = self.user_arena.allocator();
        if ((try touched.getOrPut(u, node_id)).found_existing) return;
        const node = &self.nodes.items[node_id];
        try self.pristine.append(u, .{
            .node = node_id,
            .entries = try u.dupe(Entry, node.entries.items),
            .toneless = if (node.toneless_entries) |t| try u.dupe(Entry, t.items) else null,
        });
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
    const options = try lexicon.repairComplete(arena.allocator(), .{ .keys = "suqqq", .tone = '3' }, true);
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
