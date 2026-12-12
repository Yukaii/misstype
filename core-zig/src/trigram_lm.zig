//! MSTL v1: compact or float32 Kneser-Ney word trigram model (tools/trigram_lm.py).
//!
//! Layout (all little-endian, no padding):
//!   Header (44 bytes):
//!     [0..4]   "MSTL"
//!     [4..8]   ver_flags: u32   (version = low 16 bits == 1; flags = high 16 bits, bit 0 = float32)
//!     [8..12]  n_vocab: u32     (3 <= n <= 2^18)
//!     [12..16] m_bi: u32        (0 = side-table using external bigram; >0 = embedded bigrams)
//!     [16..20] n_ctx: u32       (number of trigram contexts (w1, w2))
//!     [20..28] m_tri: u64       (number of trigram entries; fits in u32 offsets)
//!     [28..36] tokens: u64
//!     [36..44] discount: f64
//!   Words (n_vocab * 16 bytes): (hash: u64, p_lower_uni: f32, bo_bi: f32), sorted by hash.
//!   If m_bi > 0:
//!     bi_offsets ((n_vocab + 1) * 4 bytes): u32
//!     bi_entries:
//!       quantized: m_bi * 4 bytes u32 ((w2 << 14) | q), direct = exp(-q / 512)
//!       float32:   m_bi * 8 bytes (w2: u32, direct: f32)
//!   Trigram contexts (n_ctx records, sorted by ctx_key = (w1 << 18) | w2):
//!     ctx_keys (n_ctx * 8 bytes): u64
//!     ctx_bo:
//!       quantized: n_ctx * 2 bytes u16 (q_bo), bo3 = exp(-q_bo / 512)
//!       float32:   n_ctx * 4 bytes f32 (bo3)
//!     ctx_offsets ((n_ctx + 1) * 4 bytes): u32
//!   Trigram entries:
//!     quantized: m_tri * 4 bytes u32 ((w3 << 14) | q), direct3 = exp(-q / 512)
//!     float32:   m_tri * 8 bytes (w3: u32, direct3: f32)
const std = @import("std");
const full = @import("word_lm.zig");

const header_len: usize = 44;
const id_bits: u5 = 18;
const id_mask: u64 = (@as(u64, 1) << id_bits) - 1;
const q_bits: u5 = 14;
const q_mask: u32 = (@as(u32, 1) << q_bits) - 1;
const q_step: f64 = 1.0 / 512.0;

pub const Table = struct {
    words: []const u8,
    bi_offsets: []const u8,
    bi_entries: []const u8,
    ctx_keys: []const u8,
    ctx_bo: []const u8,
    ctx_offsets: []const u8,
    tri_entries: []const u8,
    vocabulary: usize,
    m_bi: usize,
    n_ctx: usize,
    m_tri: usize,
    bos: usize = 0,
    eos: usize = 0,
    unknown: usize = 0,
    float32: bool = false,

    fn u16at(b: []const u8, offset: usize) u16 {
        return std.mem.readInt(u16, b[offset..][0..2], .little);
    }
    fn u32at(b: []const u8, offset: usize) u32 {
        return std.mem.readInt(u32, b[offset..][0..4], .little);
    }
    fn u64at(b: []const u8, offset: usize) u64 {
        return std.mem.readInt(u64, b[offset..][0..8], .little);
    }
    fn f32at(b: []const u8, offset: usize) f64 {
        return @as(f32, @bitCast(u32at(b, offset)));
    }
    // Split LUT: exp(-q/512) = exp_hi[q>>8] * exp_lo[q&255] for q < 2^14.
    // 320 f64s (2.5 KB): stays L1-resident and adds negligible binary size.
    const exp_lo: [256]f64 = blk: {
        var t: [256]f64 = undefined;
        for (&t, 0..) |*v, i| v.* = @exp(-@as(f64, @floatFromInt(i)) * q_step);
        break :blk t;
    };
    const exp_hi: [64]f64 = blk: {
        var t: [64]f64 = undefined;
        for (&t, 0..) |*v, i| v.* = @exp(-@as(f64, @floatFromInt(i * 256)) * q_step);
        break :blk t;
    };

    inline fn expQ(q: u32) f64 {
        return if (q < (@as(u32, 1) << q_bits))
            exp_hi[q >> 8] * exp_lo[q & 255]
        else
            @exp(-@as(f64, @floatFromInt(q)) * q_step);
    }
    fn word(self: Table, id: usize) []const u8 {
        return self.words[id * 16 ..][0..16];
    }
    fn biRowStart(self: Table, id: usize) usize {
        return u32at(self.bi_offsets, id * 4);
    }
    fn ctxRowStart(self: Table, ctx: usize) usize {
        return u32at(self.ctx_offsets, ctx * 4);
    }

    pub fn lookup(self: Table, want: u64) ?usize {
        var lo: usize = 0;
        var hi = self.vocabulary;
        const n = self.vocabulary;
        if (n > 64) {
            const guess: usize = @min(n - 1, @as(usize, @intCast((@as(u128, want) * n) >> 64)));
            var step: usize = 32;
            if (u64at(self.word(guess), 0) < want) {
                lo = guess + 1;
                while (lo < n and u64at(self.word(@min(n - 1, lo + step - 1)), 0) < want) {
                    lo = @min(n, lo + step);
                    step *= 2;
                }
                hi = @min(n, lo + step);
            } else {
                hi = guess + 1;
                while (hi > 0 and u64at(self.word(hi -| step), 0) > want) {
                    hi -|= step;
                    step *= 2;
                }
                lo = hi -| step;
            }
        }
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const have = u64at(self.word(mid), 0);
            if (have == want) return mid;
            if (have < want) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    pub fn parse(b: []const u8) !Table {
        if (b.len < header_len or !std.mem.eql(u8, b[0..4], "MSTL")) return error.BadTrigramModel;
        const ver_flags = u32at(b, 4);
        const version = ver_flags & 0xFFFF;
        const flags = ver_flags >> 16;
        if (version != 1 or (flags & ~@as(u32, 1)) != 0) return error.BadTrigramModel;
        const is_f32 = (flags & 1) != 0;
        const n: usize = u32at(b, 8);
        const m_bi: usize = u32at(b, 12);
        const n_ctx: usize = u32at(b, 16);
        const m_tri_u64 = u64at(b, 20);
        const discount: f64 = @bitCast(u64at(b, 36));
        if (n < 3 or n > (@as(usize, 1) << id_bits)) return error.BadTrigramModel;
        if (m_tri_u64 > std.math.maxInt(u32)) return error.BadTrigramModel;
        if (!std.math.isFinite(discount) or discount <= 0 or discount >= 1) return error.BadTrigramModel;
        const m_tri: usize = @intCast(m_tri_u64);
        const entry_bytes: u64 = if (is_f32) 8 else 4;
        const bo_bytes: u64 = if (is_f32) 4 else 2;

        var expected: u64 = header_len + @as(u64, n) * 16;
        const bi_off_start: usize = @intCast(expected);
        var bi_ent_start: usize = bi_off_start;
        if (m_bi > 0) {
            expected += (@as(u64, n) + 1) * 4;
            bi_ent_start = @intCast(expected);
            expected += @as(u64, m_bi) * entry_bytes;
        }
        const ctx_keys_start: usize = @intCast(expected);
        expected += @as(u64, n_ctx) * 8;
        const ctx_bo_start: usize = @intCast(expected);
        expected += @as(u64, n_ctx) * bo_bytes;
        const ctx_off_start: usize = @intCast(expected);
        expected += (@as(u64, n_ctx) + 1) * 4;
        const tri_ent_start: usize = @intCast(expected);
        expected += @as(u64, m_tri) * entry_bytes;
        if (expected != b.len) return error.BadTrigramModel;

        var table: Table = .{
            .words = b[header_len..bi_off_start],
            .bi_offsets = if (m_bi > 0) b[bi_off_start..bi_ent_start] else &.{},
            .bi_entries = if (m_bi > 0) b[bi_ent_start..ctx_keys_start] else &.{},
            .ctx_keys = b[ctx_keys_start..ctx_bo_start],
            .ctx_bo = b[ctx_bo_start..ctx_off_start],
            .ctx_offsets = b[ctx_off_start..tri_ent_start],
            .tri_entries = b[tri_ent_start..],
            .vocabulary = n,
            .m_bi = m_bi,
            .n_ctx = n_ctx,
            .m_tri = m_tri,
            .float32 = is_f32,
        };
        table.bos = table.lookup(full.key("<s>")) orelse return error.BadTrigramModel;
        table.eos = table.lookup(full.key("</s>")) orelse return error.BadTrigramModel;
        table.unknown = table.lookup(full.key("<unk>")) orelse return error.BadTrigramModel;

        if (m_bi > 0 and (table.biRowStart(0) != 0 or table.biRowStart(n) != m_bi)) return error.BadTrigramModel;
        if (table.ctxRowStart(0) != 0 or table.ctxRowStart(n_ctx) != m_tri) return error.BadTrigramModel;

        // `exp_lut` is precomputed at comptime so validation and lookups pay no @exp.

        var unigram: f64 = 0;
        var previous_hash: u64 = 0;
        for (0..n) |id| {
            const r = table.word(id);
            const hash = u64at(r, 0);
            const p = f32at(r, 8);
            const backoff = f32at(r, 12);
            if (id > 0 and hash <= previous_hash) return error.BadTrigramModel;
            previous_hash = hash;
            if (!std.math.isFinite(p) or p < 0 or p > 1 or !std.math.isFinite(backoff) or backoff <= 0 or backoff > 1) return error.BadTrigramModel;
            if ((id == table.bos and p != 0) or (id != table.bos and p == 0)) return error.BadTrigramModel;
            unigram += p;
            if (m_bi > 0) {
                const lo = table.biRowStart(id);
                const hi = table.biRowStart(id + 1);
                if (hi < lo or hi > m_bi) return error.BadTrigramModel;
                var mass = backoff;
                var prev_target: ?u32 = null;
                for (lo..hi) |i| {
                    var target: u32 = undefined;
                    var direct: f64 = undefined;
                    if (is_f32) {
                        target = u32at(table.bi_entries, i * 8);
                        direct = f32at(table.bi_entries, i * 8 + 4);
                        if (!std.math.isFinite(direct) or direct <= 0 or direct > 1) return error.BadTrigramModel;
                    } else {
                        const packed_val = u32at(table.bi_entries, i * 4);
                        target = packed_val >> q_bits;
                        const q = packed_val & q_mask;
                        direct = expQ(q);
                    }
                    if (target >= n or target == table.bos) return error.BadTrigramModel;
                    if (prev_target) |last| if (target <= last) return error.BadTrigramModel;
                    prev_target = target;
                    mass += direct;
                }
                if (@abs(mass - 1) > 1e-4) return error.BadTrigramModel;
            }
        }
        if (@abs(unigram - 1) > 1e-4) return error.BadTrigramModel;

        var prev_ctx: u64 = 0;
        const tri_tol: f64 = if (is_f32) 1e-4 else 1e-2;
        for (0..n_ctx) |ctx| {
            const ck = u64at(table.ctx_keys, ctx * 8);
            if (ctx > 0 and ck <= prev_ctx) return error.BadTrigramModel;
            prev_ctx = ck;
            const w1 = ck >> id_bits;
            const w2 = ck & id_mask;
            if (w1 >= n or w2 >= n) return error.BadTrigramModel;
            const bo3: f64 = if (is_f32)
                f32at(table.ctx_bo, ctx * 4)
            else
                expQ(u16at(table.ctx_bo, ctx * 2));
            if (!std.math.isFinite(bo3) or bo3 <= 0 or bo3 > 1) return error.BadTrigramModel;
            const lo = table.ctxRowStart(ctx);
            const hi = table.ctxRowStart(ctx + 1);
            if (hi < lo or hi > m_tri) return error.BadTrigramModel;
            var mass = bo3;
            var prev_w3: ?u32 = null;
            for (lo..hi) |i| {
                var w3: u32 = undefined;
                var direct: f64 = undefined;
                if (is_f32) {
                    w3 = u32at(table.tri_entries, i * 8);
                    direct = f32at(table.tri_entries, i * 8 + 4);
                    if (!std.math.isFinite(direct) or direct <= 0 or direct > 1) return error.BadTrigramModel;
                } else {
                    const packed_val = u32at(table.tri_entries, i * 4);
                    w3 = packed_val >> q_bits;
                    const q = packed_val & q_mask;
                    direct = expQ(q);
                }
                if (w3 >= n or w3 == table.bos) return error.BadTrigramModel;
                if (prev_w3) |last| if (w3 <= last) return error.BadTrigramModel;
                prev_w3 = w3;
                mass += direct;
            }
            if (@abs(mass - 1) > tri_tol) return error.BadTrigramModel;
        }
        return table;
    }

    pub fn rebase(self: Table, old: []const u8, new: []const u8) Table {
        std.debug.assert(old.len == new.len);
        const move = struct {
            fn slice(s: []const u8, from: []const u8, to: []const u8) []const u8 {
                if (s.len == 0) return s;
                const at = @intFromPtr(s.ptr) - @intFromPtr(from.ptr);
                return to[at..][0..s.len];
            }
        }.slice;
        var moved = self;
        moved.words = move(self.words, old, new);
        moved.bi_offsets = move(self.bi_offsets, old, new);
        moved.bi_entries = move(self.bi_entries, old, new);
        moved.ctx_keys = move(self.ctx_keys, old, new);
        moved.ctx_bo = move(self.ctx_bo, old, new);
        moved.ctx_offsets = move(self.ctx_offsets, old, new);
        moved.tri_entries = move(self.tri_entries, old, new);
        return moved;
    }

    pub fn knows(self: Table, text: []const u8) bool {
        return self.lookup(full.key(text)) != null;
    }
    pub fn historyId(self: Table, previous: []const u8) u32 {
        return @intCast(if (previous.len == 0) self.bos else (self.lookup(full.key(previous)) orelse self.unknown));
    }
    pub fn targetId(self: Table, text: []const u8) u32 {
        return @intCast(self.lookup(full.key(text)) orelse self.unknown);
    }

    pub fn probability(self: Table, previous: []const u8, text: []const u8) f64 {
        return self.biConditional(self.historyId(previous), self.targetId(text));
    }

    /// Bigram conditional P_bi(w | h) from the embedded bigram table (`m_bi > 0`).
    pub fn biConditional(self: Table, h: u32, w: u32) f64 {
        const bo = f32at(self.word(h), 12) * f32at(self.word(w), 8);
        if (self.m_bi == 0) return bo;
        var lo = self.biRowStart(h);
        var hi = self.biRowStart(@as(usize, h) + 1);
        if (self.float32) {
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const have = u32at(self.bi_entries, mid * 8);
                if (have == w) return f32at(self.bi_entries, mid * 8 + 4) + bo;
                if (have < w) lo = mid + 1 else hi = mid;
            }
            return bo;
        }
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const val = u32at(self.bi_entries, mid * 4);
            const have = val >> q_bits;
            if (have == w) return expQ(val & q_mask) + bo;
            if (have < w) lo = mid + 1 else hi = mid;
        }
        return bo;
    }

    fn findCtx(self: Table, ctx_key: u64) ?usize {
        var lo: usize = 0;
        var hi = self.n_ctx;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const have = u64at(self.ctx_keys, mid * 8);
            if (have == ctx_key) return mid;
            if (have < ctx_key) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    /// Trigram conditional P_tri(w3 | w1, w2) backing off to `p_bi`.
    pub fn triConditionalWithBi(self: Table, w1: u32, w2: u32, w3: u32, p_bi: f64) f64 {
        const ctx = self.findCtx((@as(u64, w1) << id_bits) | w2) orelse return p_bi;
        const bo3: f64 = if (self.float32)
            f32at(self.ctx_bo, ctx * 4)
        else
            expQ(u16at(self.ctx_bo, ctx * 2));
        var lo = self.ctxRowStart(ctx);
        var hi = self.ctxRowStart(ctx + 1);
        if (self.float32) {
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const have = u32at(self.tri_entries, mid * 8);
                if (have == w3) return f32at(self.tri_entries, mid * 8 + 4) + bo3 * p_bi;
                if (have < w3) lo = mid + 1 else hi = mid;
            }
            return bo3 * p_bi;
        }
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const val = u32at(self.tri_entries, mid * 4);
            const have = val >> q_bits;
            if (have == w3) return expQ(val & q_mask) + bo3 * p_bi;
            if (have < w3) lo = mid + 1 else hi = mid;
        }
        return bo3 * p_bi;
    }

    /// Trigram conditional P_tri(w3 | w1, w2) using this table's own bigram backoff.
    pub fn triConditional(self: Table, w1: u32, w2: u32, w3: u32) f64 {
        return self.triConditionalWithBi(w1, w2, w3, self.biConditional(w2, w3));
    }
};

pub const TestBigram = struct { h: []const u8, w: []const u8, direct: f64 };
pub const TestTrigram = struct { w1: []const u8, w2: []const u8, w3: []const u8, direct: f64 };

/// Build a tiny valid MSTL v1 fixture in memory for unit tests.
/// Vocabulary: `vocab` (must include "<s>", "</s>", "<unk>"), with uniform
/// unigrams (except 0 for <s>), optional bigram entries `(h, w, direct)` and
/// trigram entries `(w1, w2, w3, direct)`.
pub fn buildTestFixture(
    gpa: std.mem.Allocator,
    vocab: []const []const u8,
    bigrams: []const TestBigram,
    trigrams: []const TestTrigram,
    float32: bool,
) ![]u8 {
    const Entry = struct { hash: u64, text: []const u8 };
    const sorted = try gpa.alloc(Entry, vocab.len);
    defer gpa.free(sorted);
    for (vocab, sorted) |v, *s| s.* = .{ .hash = full.key(v), .text = v };
    std.mem.sort(Entry, sorted, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return a.hash < b.hash;
        }
    }.lt);
    const findId = struct {
        fn f(list: []const Entry, text: []const u8) u32 {
            const h = full.key(text);
            for (list, 0..) |e, i| if (e.hash == h) return @intCast(i);
            unreachable;
        }
    }.f;

    const n = sorted.len;
    const bos_id = findId(sorted, "<s>");
    const p_uni: f32 = @floatCast(1.0 / @as(f64, @floatFromInt(n - 1)));

    const BiRec = struct { h: u32, w: u32, d: f64 };
    const bi_recs = try gpa.alloc(BiRec, bigrams.len);
    defer gpa.free(bi_recs);
    for (bigrams, bi_recs) |b, *r| r.* = .{ .h = findId(sorted, b.h), .w = findId(sorted, b.w), .d = b.direct };
    std.mem.sort(BiRec, bi_recs, {}, struct {
        fn lt(_: void, a: BiRec, b: BiRec) bool {
            return if (a.h != b.h) a.h < b.h else a.w < b.w;
        }
    }.lt);

    const bi_bo = try gpa.alloc(f32, n);
    defer gpa.free(bi_bo);
    @memset(bi_bo, 1.0);
    const bi_offsets = try gpa.alloc(u32, n + 1);
    defer gpa.free(bi_offsets);
    @memset(bi_offsets, 0);
    for (bi_recs) |r| bi_offsets[r.h + 1] += 1;
    for (0..n) |i| bi_offsets[i + 1] += bi_offsets[i];
    for (0..n) |h| {
        var mass: f64 = 0;
        for (bi_offsets[h]..bi_offsets[h + 1]) |i| {
            const d = bi_recs[i].d;
            mass += if (float32) @as(f64, @as(f32, @floatCast(d))) else Table.expQ(quantize14(d));
        }
        bi_bo[h] = @floatCast(1.0 - mass);
    }

    const TriRec = struct { ctx: u64, w3: u32, d: f64 };
    const tri_recs = try gpa.alloc(TriRec, trigrams.len);
    defer gpa.free(tri_recs);
    for (trigrams, tri_recs) |tr, *r| {
        const w1 = findId(sorted, tr.w1);
        const w2 = findId(sorted, tr.w2);
        r.* = .{ .ctx = (@as(u64, w1) << id_bits) | w2, .w3 = findId(sorted, tr.w3), .d = tr.direct };
    }
    std.mem.sort(TriRec, tri_recs, {}, struct {
        fn lt(_: void, a: TriRec, b: TriRec) bool {
            return if (a.ctx != b.ctx) a.ctx < b.ctx else a.w3 < b.w3;
        }
    }.lt);

    var ctx_keys: std.ArrayList(u64) = .empty;
    defer ctx_keys.deinit(gpa);
    var ctx_bo_f: std.ArrayList(f64) = .empty;
    defer ctx_bo_f.deinit(gpa);
    var ctx_offsets: std.ArrayList(u32) = .empty;
    defer ctx_offsets.deinit(gpa);
    try ctx_offsets.append(gpa, 0);
    var idx: usize = 0;
    while (idx < tri_recs.len) {
        const ck = tri_recs[idx].ctx;
        var mass: f64 = 0;
        while (idx < tri_recs.len and tri_recs[idx].ctx == ck) : (idx += 1) {
            const d = tri_recs[idx].d;
            mass += if (float32) @as(f64, @as(f32, @floatCast(d))) else Table.expQ(quantize14(d));
        }
        try ctx_keys.append(gpa, ck);
        try ctx_bo_f.append(gpa, 1.0 - mass);
        try ctx_offsets.append(gpa, @intCast(idx));
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const appendInt = struct {
        fn f(list: *std.ArrayList(u8), a: std.mem.Allocator, comptime T: type, val: T) !void {
            var buf: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &buf, val, .little);
            try list.appendSlice(a, &buf);
        }
    }.f;

    // Header (44 bytes)
    try out.appendSlice(gpa, "MSTL");
    const ver_flags: u32 = (@as(u32, if (float32) 1 else 0) << 16) | 1;
    try appendInt(&out, gpa, u32, ver_flags);
    try appendInt(&out, gpa, u32, @intCast(n));
    try appendInt(&out, gpa, u32, @intCast(bi_recs.len));
    try appendInt(&out, gpa, u32, @intCast(ctx_keys.items.len));
    try appendInt(&out, gpa, u64, @intCast(tri_recs.len));
    try appendInt(&out, gpa, u64, 100);
    try appendInt(&out, gpa, u64, @bitCast(@as(f64, 0.75)));

    // Words
    for (sorted, 0..) |s, i| {
        try appendInt(&out, gpa, u64, s.hash);
        const p: f32 = if (i == bos_id) 0.0 else p_uni;
        try appendInt(&out, gpa, u32, @bitCast(p));
        try appendInt(&out, gpa, u32, @bitCast(bi_bo[i]));
    }
    // Bigrams
    if (bi_recs.len > 0) {
        for (bi_offsets) |o| try appendInt(&out, gpa, u32, o);
        for (bi_recs) |r| {
            if (float32) {
                try appendInt(&out, gpa, u32, r.w);
                try appendInt(&out, gpa, u32, @bitCast(@as(f32, @floatCast(r.d))));
            } else {
                try appendInt(&out, gpa, u32, (r.w << q_bits) | quantize14(r.d));
            }
        }
    }
    // Trigram contexts & entries
    for (ctx_keys.items) |ck| try appendInt(&out, gpa, u64, ck);
    for (ctx_bo_f.items) |bo| {
        if (float32) {
            try appendInt(&out, gpa, u32, @bitCast(@as(f32, @floatCast(bo))));
        } else {
            try appendInt(&out, gpa, u16, quantize16(bo));
        }
    }
    for (ctx_offsets.items) |o| try appendInt(&out, gpa, u32, o);
    for (tri_recs) |r| {
        if (float32) {
            try appendInt(&out, gpa, u32, r.w3);
            try appendInt(&out, gpa, u32, @bitCast(@as(f32, @floatCast(r.d))));
        } else {
            try appendInt(&out, gpa, u32, (r.w3 << q_bits) | quantize14(r.d));
        }
    }
    return out.toOwnedSlice(gpa);
}

fn quantize14(v: f64) u32 {
    const q = @round(-@log(@max(v, 1e-30)) * 512.0);
    return @intFromFloat(std.math.clamp(q, 0.0, @as(f64, @floatFromInt(q_mask))));
}
fn quantize16(v: f64) u16 {
    const q = @round(-@log(@max(v, 1e-30)) * 512.0);
    return @intFromFloat(std.math.clamp(q, 0.0, 65535.0));
}

test "MSTL v1 quantized and float32 parse, normalize, and reject malformed input" {
    const vocab = &[_][]const u8{ "<s>", "</s>", "<unk>", "我", "去", "打", "答" };
    const bigrams = &[_]TestBigram{
        .{ .h = "去", .w = "答", .direct = 0.6 },
        .{ .h = "去", .w = "打", .direct = 0.2 },
    };
    const trigrams = &[_]TestTrigram{
        .{ .w1 = "我", .w2 = "去", .w3 = "打", .direct = 0.85 },
    };
    for ([_]bool{ false, true }) |is_f32| {
        const bytes = try buildTestFixture(std.testing.allocator, vocab, bigrams, trigrams, is_f32);
        defer std.testing.allocator.free(bytes);
        const table = try Table.parse(bytes);
        const w_wo = table.targetId("我");
        const w_qu = table.targetId("去");
        const w_da = table.targetId("打");
        const w_ans = table.targetId("答");
        // Bigram prefers 答 after 去, but trigram (我, 去) flips to 打.
        try std.testing.expect(table.biConditional(w_qu, w_ans) > table.biConditional(w_qu, w_da));
        try std.testing.expect(table.triConditional(w_wo, w_qu, w_da) > table.triConditional(w_wo, w_qu, w_ans));
        // Normalization over all non-BOS targets for trigram context (我, 去).
        var sum: f64 = 0;
        for ([_][]const u8{ "</s>", "<unk>", "我", "去", "打", "答" }) |w| {
            sum += table.triConditional(w_wo, w_qu, table.targetId(w));
        }
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), sum, @as(f64, if (is_f32) 1e-5 else 5e-3));
        // Rebase onto a copy scores identically.
        const copy = try std.testing.allocator.dupe(u8, bytes);
        defer std.testing.allocator.free(copy);
        const moved = table.rebase(bytes, copy);
        try std.testing.expectEqual(table.triConditional(w_wo, w_qu, w_da), moved.triConditional(w_wo, w_qu, w_da));
        // Truncated or bad magic is rejected.
        try std.testing.expectError(error.BadTrigramModel, Table.parse(bytes[0 .. bytes.len - 1]));
        var bad = try std.testing.allocator.dupe(u8, bytes);
        defer std.testing.allocator.free(bad);
        bad[0] = 'X';
        try std.testing.expectError(error.BadTrigramModel, Table.parse(bad));
    }
}
