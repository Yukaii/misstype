//! MSTL v1 / v2: compact or float32 Kneser-Ney word trigram model (tools/trigram_lm.py).
//!
//! Layout (all little-endian, no padding):
//!   Header (44 bytes):
//!     [0..4]   "MSTL"
//!     [4..8]   ver_flags: u32   (version = low 16 bits == 1 or 2; flags = high 16 bits, bit 0 = float32 [v1 only])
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
//!   Trigram contexts:
//!     v1 (n_ctx records, sorted by ctx_key = (w1 << 18) | w2):
//!       ctx_keys (n_ctx * 8 bytes): u64
//!       ctx_bo (quantized: n_ctx * 2 bytes u16; float32: n_ctx * 4 bytes f32)
//!       ctx_offsets ((n_ctx + 1) * 4 bytes): u32
//!     v2 (2-level CSR by w1, quantized only; saves 6 bytes/context and avoids wide binary search):
//!       tri_w1_offsets ((n_vocab + 1) * 4 bytes): u32
//!       ctx_w2_bo (n_ctx * 4 bytes): u32 ((w2 << 14) | q_bo14), sorted by w2 per w1
//!       ctx_offsets ((n_ctx + 1) * 4 bytes): u32
//!       with flag 4 replace ctx_offsets by ceil((n_ctx+1)/256) u32 bases,
//!       followed by n_ctx+1 u16 deltas from the first offset in each block.
//!   Trigram entries:
//!     quantized: m_tri * 4 bytes u32 ((w3 << 14) | q), direct3 = exp(-q / 512)
//!     float32:   m_tri * 8 bytes (w3: u32, direct3: f32)
const std = @import("std");
const fmath = @import("fmath.zig");
const full = @import("word_lm.zig");
const neural_lm = @import("neural_lm.zig");
const electra_rerank = @import("electra_rerank.zig");

const header_len: usize = 44;
const id_bits: u5 = 18;
const id_mask: u64 = (@as(u64, 1) << id_bits) - 1;
const q_bits: u5 = 14;
const q_mask: u32 = (@as(u32, 1) << q_bits) - 1;
const q_step: f64 = 1.0 / 512.0;
const q6_bits: u5 = 6;
const q6_mask: u32 = (@as(u32, 1) << q6_bits) - 1;
const q6_bi_neg_ln: [64]f64 = blk: {
    var t: [64]f64 = undefined;
    const head = [_]f64{ 0.20, 0.70, 1.20, 1.70, 2.10, 2.40 };
    for (head, 0..) |v, i| t[i] = v;
    for (0..50) |i| t[6 + i] = 2.65 + @as(f64, @floatFromInt(i)) * (8.55 / 49.0);
    const tail = [_]f64{ 11.50, 11.85, 12.25, 12.70, 13.20, 13.90, 14.80, 16.20 };
    for (tail, 0..) |v, i| t[56 + i] = v;
    break :blk t;
};
const q6_tri_neg_ln: [64]f64 = blk: {
    var t: [64]f64 = undefined;
    const head = [_]f64{ 0.05, 0.25, 0.50 };
    for (head, 0..) |v, i| t[i] = v;
    for (0..56) |i| t[3 + i] = 0.70 + @as(f64, @floatFromInt(i)) * (9.40 / 55.0);
    const tail = [_]f64{ 10.40, 10.80, 11.30, 11.90, 12.60 };
    for (tail, 0..) |v, i| t[59 + i] = v;
    break :blk t;
};

pub const Table = struct {
    words: []const u8,
    bi_offsets: []const u8,
    bi_entries: []const u8,
    ctx_keys: []const u8,
    ctx_bo: []const u8,
    tri_w1_offsets: []const u8 = &.{},
    ctx_w2_bo: []const u8 = &.{},
    ctx_offsets: []const u8,
    delta_start: usize = 0,
    tri_entries: []const u8,
    neural_bytes: []const u8 = &.{},
    electra_bytes: []const u8 = &.{},
    vocabulary: usize,
    m_bi: usize,
    n_ctx: usize,
    m_tri: usize,
    bos: usize = 0,
    eos: usize = 0,
    unknown: usize = 0,
    version: u16 = 1,
    float32: bool = false,
    compact_3b: bool = false,

    fn u16at(b: []const u8, offset: usize) u16 {
        return std.mem.readInt(u16, b[offset..][0..2], .little);
    }
    inline fn u24at(b: []const u8, offset: usize) u32 {
        return @as(u32, b[offset]) | (@as(u32, b[offset + 1]) << 8) | (@as(u32, b[offset + 2]) << 16);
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
        @setEvalBranchQuota(100_000);
        var t: [256]f64 = undefined;
        for (&t, 0..) |*v, i| v.* = fmath.exp(-@as(f64, @floatFromInt(i)) * q_step);
        break :blk t;
    };
    const exp_hi: [64]f64 = blk: {
        @setEvalBranchQuota(100_000);
        var t: [64]f64 = undefined;
        for (&t, 0..) |*v, i| v.* = fmath.exp(-@as(f64, @floatFromInt(i * 256)) * q_step);
        break :blk t;
    };
    const exp_q6_bi: [64]f64 = blk: {
        @setEvalBranchQuota(100_000);
        var t: [64]f64 = undefined;
        for (&t, 0..) |*v, i| v.* = fmath.exp(-q6_bi_neg_ln[i]);
        break :blk t;
    };
    const exp_q6_tri: [64]f64 = blk: {
        @setEvalBranchQuota(100_000);
        var t: [64]f64 = undefined;
        for (&t, 0..) |*v, i| v.* = fmath.exp(-q6_tri_neg_ln[i]);
        break :blk t;
    };

    inline fn expQ(q: u32) f64 {
        return if (q < (@as(u32, 1) << q_bits))
            exp_hi[q >> 8] * exp_lo[q & 255]
        else
            fmath.exp(-@as(f64, @floatFromInt(q)) * q_step);
    }
    fn word(self: Table, id: usize) []const u8 {
        return self.words[id * 16 ..][0..16];
    }
    fn biRowStart(self: Table, id: usize) usize {
        return u32at(self.bi_offsets, id * 4);
    }
    fn ctxRowStart(self: Table, ctx: usize) usize {
        if (self.delta_start == 0) return u32at(self.ctx_offsets, ctx * 4);
        const base: usize = u32at(self.ctx_offsets, (ctx / 256) * 4);
        return base + u16at(self.ctx_offsets, self.delta_start + ctx * 2);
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
        if (version == 1) {
            if ((flags & ~@as(u32, 1)) != 0) return error.BadTrigramModel;
        } else if (version == 2) {
            // v2 flags: 2=embedded MSNM, 4=delta ctx_offsets, 8=embedded MSED, 16=3-byte 6-bit entries.
            if ((flags & ~@as(u32, 30)) != 0) return error.BadTrigramModel;
        } else {
            return error.BadTrigramModel;
        }
        const is_f32 = (flags & 1) != 0;
        const has_neural = (flags & 2) != 0;
        const has_electra = (flags & 8) != 0;
        const compact_3b = (flags & 16) != 0;
        const n: usize = u32at(b, 8);
        const m_bi: usize = u32at(b, 12);
        const n_ctx: usize = u32at(b, 16);
        const m_tri_u64 = u64at(b, 20);
        const discount: f64 = @bitCast(u64at(b, 36));
        if (n < 3 or n > (@as(usize, 1) << id_bits)) return error.BadTrigramModel;
        if (m_tri_u64 > std.math.maxInt(u32)) return error.BadTrigramModel;
        if (!std.math.isFinite(discount) or discount <= 0 or discount >= 1) return error.BadTrigramModel;
        const m_tri: usize = @intCast(m_tri_u64);
        const entry_bytes: u64 = if (is_f32) 8 else if (compact_3b) 3 else 4;
        const bo_bytes: u64 = if (is_f32) 4 else 2;

        var expected: u64 = header_len + @as(u64, n) * 16;
        const bi_off_start: usize = @intCast(expected);
        var bi_ent_start: usize = bi_off_start;
        if (m_bi > 0) {
            expected += (@as(u64, n) + 1) * 4;
            bi_ent_start = @intCast(expected);
            expected += @as(u64, m_bi) * entry_bytes;
        }
        // Check untrusted lengths before narrowing into wasm32 slice indices.
        if (expected > b.len) return error.BadTrigramModel;
        const ctx_sec_start: usize = @intCast(expected);
        var ctx_keys_slice: []const u8 = &.{};
        var ctx_bo_slice: []const u8 = &.{};
        var tri_w1_off_slice: []const u8 = &.{};
        var ctx_w2_bo_slice: []const u8 = &.{};
        if (version == 1) {
            const ctx_keys_start: usize = @intCast(expected);
            expected += @as(u64, n_ctx) * 8;
            if (expected > b.len) return error.BadTrigramModel;
            const ctx_bo_start: usize = @intCast(expected);
            expected += @as(u64, n_ctx) * bo_bytes;
            if (expected > b.len) return error.BadTrigramModel;
            const ctx_end: usize = @intCast(expected);
            ctx_keys_slice = b[ctx_keys_start..ctx_bo_start];
            ctx_bo_slice = b[ctx_bo_start..ctx_end];
        } else {
            const w1_start: usize = @intCast(expected);
            expected += (@as(u64, n) + 1) * 4;
            if (expected > b.len) return error.BadTrigramModel;
            const w2_start: usize = @intCast(expected);
            expected += @as(u64, n_ctx) * 4;
            if (expected > b.len) return error.BadTrigramModel;
            const w2_end: usize = @intCast(expected);
            tri_w1_off_slice = b[w1_start..w2_start];
            ctx_w2_bo_slice = b[w2_start..w2_end];
        }
        const ctx_off_start: usize = @intCast(expected);
        const count = @as(u64, n_ctx) + 1;
        const bases = if (flags & 4 != 0) ((count + 255) / 256) * 4 else 0;
        expected += if (bases != 0) bases + count * 2 else count * 4;
        if (expected > b.len) return error.BadTrigramModel;
        const tri_ent_start: usize = @intCast(expected);
        expected += @as(u64, m_tri) * entry_bytes;
        if (expected > b.len) return error.BadTrigramModel;
        const tri_ent_end: usize = @intCast(expected);
        var tail: usize = tri_ent_end;
        var neural_slice: []const u8 = &.{};
        if (has_neural) {
            if (tail >= b.len) return error.BadTrigramModel;
            const nt = neural_lm.Table.parsePrefix(b[tail..]) catch return error.BadTrigramModel;
            neural_slice = nt.bytes;
            tail += neural_slice.len;
        }
        var electra_slice: []const u8 = &.{};
        if (has_electra) {
            if (tail >= b.len) return error.BadTrigramModel;
            electra_slice = b[tail..];
            _ = electra_rerank.Table.parse(electra_slice) catch return error.BadTrigramModel;
            tail = b.len;
        }
        if (tail != b.len) return error.BadTrigramModel;

        var table: Table = .{
            .words = b[header_len..bi_off_start],
            .bi_offsets = if (m_bi > 0) b[bi_off_start..bi_ent_start] else &.{},
            .bi_entries = if (m_bi > 0) b[bi_ent_start..ctx_sec_start] else &.{},
            .ctx_keys = ctx_keys_slice,
            .ctx_bo = ctx_bo_slice,
            .tri_w1_offsets = tri_w1_off_slice,
            .ctx_w2_bo = ctx_w2_bo_slice,
            .ctx_offsets = b[ctx_off_start..tri_ent_start],
            .delta_start = @intCast(bases),
            .tri_entries = b[tri_ent_start..tri_ent_end],
            .neural_bytes = neural_slice,
            .electra_bytes = electra_slice,
            .vocabulary = n,
            .m_bi = m_bi,
            .n_ctx = n_ctx,
            .m_tri = m_tri,
            .version = @intCast(version),
            .float32 = is_f32,
            .compact_3b = compact_3b,
        };
        table.bos = table.lookup(full.key("<s>")) orelse return error.BadTrigramModel;
        table.eos = table.lookup(full.key("</s>")) orelse return error.BadTrigramModel;
        table.unknown = table.lookup(full.key("<unk>")) orelse return error.BadTrigramModel;

        if (m_bi > 0 and (table.biRowStart(0) != 0 or table.biRowStart(n) != m_bi)) return error.BadTrigramModel;
        // On wasm32 the checked file length bounds m_tri by maxInt(usize)/4.
        // On 64-bit hosts even u32 max + u16 max fits usize. Row validation
        // below then rejects every decreasing or out-of-range sum.
        for (0..table.delta_start / 4) |i| {
            if (u32at(table.ctx_offsets, i * 4) > m_tri or
                u16at(table.ctx_offsets, table.delta_start + i * 512) != 0)
                return error.BadTrigramModel;
        }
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
                    } else if (compact_3b) {
                        const packed_val = u24at(table.bi_entries, i * 3);
                        target = packed_val >> q6_bits;
                        direct = exp_q6_bi[packed_val & q6_mask];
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
                const bi_tol: f64 = if (compact_3b) 0.25 else 1e-4;
                if (@abs(mass - 1) > bi_tol) return error.BadTrigramModel;
            }
        }
        if (@abs(unigram - 1) > 1e-4) return error.BadTrigramModel;

        const tri_tol: f64 = if (is_f32) 1e-4 else if (compact_3b) 0.25 else 1e-2;
        if (version == 1) {
            var prev_ctx: u64 = 0;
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
                try table.validateCtxRow(ctx, bo3, n, m_tri, is_f32, tri_tol);
            }
        } else {
            if (u32at(table.tri_w1_offsets, 0) != 0 or u32at(table.tri_w1_offsets, n * 4) != n_ctx)
                return error.BadTrigramModel;
            for (0..n) |w1| {
                const c_lo: usize = u32at(table.tri_w1_offsets, w1 * 4);
                const c_hi: usize = u32at(table.tri_w1_offsets, (w1 + 1) * 4);
                if (c_hi < c_lo or c_hi > n_ctx) return error.BadTrigramModel;
                var prev_w2: ?u32 = null;
                for (c_lo..c_hi) |ctx| {
                    const val = u32at(table.ctx_w2_bo, ctx * 4);
                    const w2 = val >> q_bits;
                    if (w2 >= n) return error.BadTrigramModel;
                    if (prev_w2) |last| if (w2 <= last) return error.BadTrigramModel;
                    prev_w2 = w2;
                    const bo3 = expQ(val & q_mask);
                    if (!std.math.isFinite(bo3) or bo3 <= 0 or bo3 > 1) return error.BadTrigramModel;
                    try table.validateCtxRow(ctx, bo3, n, m_tri, false, tri_tol);
                }
            }
        }
        return table;
    }

    fn validateCtxRow(table: Table, ctx: usize, bo3: f64, n: usize, m_tri: usize, is_f32: bool, tri_tol: f64) !void {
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
            } else if (table.compact_3b) {
                const packed_val = u24at(table.tri_entries, i * 3);
                w3 = packed_val >> q6_bits;
                direct = exp_q6_tri[packed_val & q6_mask];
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
        moved.tri_w1_offsets = move(self.tri_w1_offsets, old, new);
        moved.ctx_w2_bo = move(self.ctx_w2_bo, old, new);
        moved.ctx_offsets = move(self.ctx_offsets, old, new);
        moved.tri_entries = move(self.tri_entries, old, new);
        moved.neural_bytes = move(self.neural_bytes, old, new);
        moved.electra_bytes = move(self.electra_bytes, old, new);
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
        const lo = self.biRowStart(h);
        const hi = self.biRowStart(@as(usize, h) + 1);
        if (lo == hi) return bo;
        if (self.float32) {
            var base = lo;
            var len = hi - lo;
            while (len > 1) {
                const half = len >> 1;
                if (u32at(self.bi_entries, (base + half) * 8) <= w) base += half;
                len -= half;
            }
            if (u32at(self.bi_entries, base * 8) == w) return f32at(self.bi_entries, base * 8 + 4) + bo;
            return bo;
        }
        if (self.compact_3b) {
            var base = lo;
            var len = hi - lo;
            while (len > 1) {
                const half = len >> 1;
                if ((u24at(self.bi_entries, (base + half) * 3) >> q6_bits) <= w) base += half;
                len -= half;
            }
            const val = u24at(self.bi_entries, base * 3);
            if ((val >> q6_bits) == w) return exp_q6_bi[val & q6_mask] + bo;
            return bo;
        }
        var base = lo;
        var len = hi - lo;
        while (len > 1) {
            const half = len >> 1;
            const val = u32at(self.bi_entries, (base + half) * 4);
            if ((val >> q_bits) <= w) base += half;
            len -= half;
        }
        const val = u32at(self.bi_entries, base * 4);
        if ((val >> q_bits) == w) return expQ(val & q_mask) + bo;
        return bo;
    }

    const CtxHit = struct { idx: usize, bo: f64 };

    fn findCtxV1(self: Table, ctx_key: u64) ?usize {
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

    fn findCtx(self: Table, w1: u32, w2: u32) ?CtxHit {
        if (self.version == 2) {
            const lo: usize = u32at(self.tri_w1_offsets, @as(usize, w1) * 4);
            const hi: usize = u32at(self.tri_w1_offsets, (@as(usize, w1) + 1) * 4);
            if (lo == hi) return null;
            var base = lo;
            var len = hi - lo;
            while (len > 1) {
                const half = len >> 1;
                if ((u32at(self.ctx_w2_bo, (base + half) * 4) >> q_bits) <= w2) base += half;
                len -= half;
            }
            const val = u32at(self.ctx_w2_bo, base * 4);
            if ((val >> q_bits) == w2) return .{ .idx = base, .bo = expQ(val & q_mask) };
            return null;
        }
        const ctx = self.findCtxV1((@as(u64, w1) << id_bits) | w2) orelse return null;
        const bo3: f64 = if (self.float32)
            f32at(self.ctx_bo, ctx * 4)
        else
            expQ(u16at(self.ctx_bo, ctx * 2));
        return .{ .idx = ctx, .bo = bo3 };
    }

    pub const CtxHandle = struct { lo: usize, hi: usize, bo: f64, log_bo: f64 };

    /// Pre-resolve trigram context `(w1, w2)` once per beam prefix so inner
    /// loops skip repeated 2-level context lookups.
    pub fn resolveCtx(self: Table, w1: u32, w2: u32) ?CtxHandle {
        const hit = self.findCtx(w1, w2) orelse return null;
        return .{
            .lo = self.ctxRowStart(hit.idx),
            .hi = self.ctxRowStart(hit.idx + 1),
            .bo = hit.bo,
            .log_bo = fmath.log(hit.bo),
        };
    }

    /// Log trigram conditional `ln P_tri(w3 | ctx)` given pre-resolved `ctx`
    /// and `log_bi = ln P_bi(w3 | w2)`. Avoids `@exp`/`@log` on backoff hits.
    pub fn logTriWithCtx(self: Table, ctx_opt: ?CtxHandle, w3: u32, log_bi: f64) f64 {
        const ctx = ctx_opt orelse return log_bi;
        if (ctx.lo == ctx.hi) return ctx.log_bo + log_bi;
        if (self.float32) {
            var base = ctx.lo;
            var len = ctx.hi - ctx.lo;
            while (len > 1) {
                const half = len >> 1;
                if (u32at(self.tri_entries, (base + half) * 8) <= w3) base += half;
                len -= half;
            }
            if (u32at(self.tri_entries, base * 8) == w3)
                return fmath.log(f32at(self.tri_entries, base * 8 + 4) + ctx.bo * fmath.exp(log_bi));
            return ctx.log_bo + log_bi;
        }
        if (self.compact_3b) {
            var base = ctx.lo;
            var len = ctx.hi - ctx.lo;
            while (len > 1) {
                const half = len >> 1;
                if ((u24at(self.tri_entries, (base + half) * 3) >> q6_bits) <= w3) base += half;
                len -= half;
            }
            const val = u24at(self.tri_entries, base * 3);
            if ((val >> q6_bits) == w3) return fmath.log(exp_q6_tri[val & q6_mask] + ctx.bo * fmath.exp(log_bi));
            return ctx.log_bo + log_bi;
        }
        var base = ctx.lo;
        var len = ctx.hi - ctx.lo;
        while (len > 1) {
            const half = len >> 1;
            if ((u32at(self.tri_entries, (base + half) * 4) >> q_bits) <= w3) base += half;
            len -= half;
        }
        const val = u32at(self.tri_entries, base * 4);
        if ((val >> q_bits) == w3) return fmath.log(expQ(val & q_mask) + ctx.bo * fmath.exp(log_bi));
        return ctx.log_bo + log_bi;
    }

    /// Trigram conditional P_tri(w3 | w1, w2) backing off to `p_bi`.
    pub fn triConditionalWithBi(self: Table, w1: u32, w2: u32, w3: u32, p_bi: f64) f64 {
        const hit = self.findCtx(w1, w2) orelse return p_bi;
        const bo3 = hit.bo;
        const lo = self.ctxRowStart(hit.idx);
        const hi = self.ctxRowStart(hit.idx + 1);
        if (lo == hi) return bo3 * p_bi;
        if (self.float32) {
            var base = lo;
            var len = hi - lo;
            while (len > 1) {
                const half = len >> 1;
                if (u32at(self.tri_entries, (base + half) * 8) <= w3) base += half;
                len -= half;
            }
            if (u32at(self.tri_entries, base * 8) == w3) return f32at(self.tri_entries, base * 8 + 4) + bo3 * p_bi;
            return bo3 * p_bi;
        }
        if (self.compact_3b) {
            var base = lo;
            var len = hi - lo;
            while (len > 1) {
                const half = len >> 1;
                if ((u24at(self.tri_entries, (base + half) * 3) >> q6_bits) <= w3) base += half;
                len -= half;
            }
            const val = u24at(self.tri_entries, base * 3);
            if ((val >> q6_bits) == w3) return exp_q6_tri[val & q6_mask] + bo3 * p_bi;
            return bo3 * p_bi;
        }
        var base = lo;
        var len = hi - lo;
        while (len > 1) {
            const half = len >> 1;
            if ((u32at(self.tri_entries, (base + half) * 4) >> q_bits) <= w3) base += half;
            len -= half;
        }
        const val = u32at(self.tri_entries, base * 4);
        if ((val >> q_bits) == w3) return expQ(val & q_mask) + bo3 * p_bi;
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
    const q = @round(-fmath.log(@max(v, 1e-30)) * 512.0);
    return @intFromFloat(std.math.clamp(q, 0.0, @as(f64, @floatFromInt(q_mask))));
}
fn quantize16(v: f64) u16 {
    const q = @round(-fmath.log(@max(v, 1e-30)) * 512.0);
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

test "MSTL v2 2-level CSR matches v1 scores and rejects malformed input" {
    const vocab = &[_][]const u8{ "<s>", "</s>", "<unk>", "我", "去", "打", "答" };
    const bigrams = &[_]TestBigram{
        .{ .h = "去", .w = "答", .direct = 0.6 },
        .{ .h = "去", .w = "打", .direct = 0.2 },
    };
    const trigrams = &[_]TestTrigram{
        .{ .w1 = "我", .w2 = "去", .w3 = "打", .direct = 0.85 },
    };
    const v1_bytes = try buildTestFixture(std.testing.allocator, vocab, bigrams, trigrams, false);
    defer std.testing.allocator.free(v1_bytes);
    const t1 = try Table.parse(v1_bytes);

    // Convert v1 fixture to v2 layout in memory.
    var v2: std.ArrayList(u8) = .empty;
    defer v2.deinit(std.testing.allocator);
    try v2.appendSlice(std.testing.allocator, v1_bytes[0..header_len]);
    std.mem.writeInt(u32, v2.items[4..8], 2, .little);
    try v2.appendSlice(std.testing.allocator, t1.words);
    try v2.appendSlice(std.testing.allocator, t1.bi_offsets);
    try v2.appendSlice(std.testing.allocator, t1.bi_entries);
    const w1_counts = try std.testing.allocator.alloc(u32, t1.vocabulary + 1);
    defer std.testing.allocator.free(w1_counts);
    @memset(w1_counts, 0);
    for (0..t1.n_ctx) |ctx| {
        const w1: usize = @intCast(Table.u64at(t1.ctx_keys, ctx * 8) >> id_bits);
        w1_counts[w1 + 1] += 1;
    }
    for (1..w1_counts.len) |i| w1_counts[i] += w1_counts[i - 1];
    for (w1_counts) |o| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, o, .little);
        try v2.appendSlice(std.testing.allocator, &b4);
    }
    for (0..t1.n_ctx) |ctx| {
        const w2: u32 = @intCast(Table.u64at(t1.ctx_keys, ctx * 8) & id_mask);
        const q_bo: u32 = @min(@as(u32, Table.u16at(t1.ctx_bo, ctx * 2)), q_mask);
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, (w2 << q_bits) | q_bo, .little);
        try v2.appendSlice(std.testing.allocator, &b4);
    }
    try v2.appendSlice(std.testing.allocator, t1.ctx_offsets);
    try v2.appendSlice(std.testing.allocator, t1.tri_entries);

    const t2 = try Table.parse(v2.items);
    try std.testing.expectEqual(@as(u16, 2), t2.version);
    for (vocab) |w1| for (vocab) |w2| for (vocab) |w3| {
        if (std.mem.eql(u8, w3, "<s>")) continue;
        try std.testing.expectApproxEqAbs(
            t1.triConditional(t1.targetId(w1), t1.targetId(w2), t1.targetId(w3)),
            t2.triConditional(t2.targetId(w1), t2.targetId(w2), t2.targetId(w3)),
            1e-12,
        );
    };
    const copy = try std.testing.allocator.dupe(u8, v2.items);
    defer std.testing.allocator.free(copy);
    const moved = t2.rebase(v2.items, copy);
    try std.testing.expectEqual(
        t2.triConditional(t2.targetId("我"), t2.targetId("去"), t2.targetId("打")),
        moved.triConditional(moved.targetId("我"), moved.targetId("去"), moved.targetId("打")),
    );
    try std.testing.expectError(error.BadTrigramModel, Table.parse(v2.items[0 .. v2.items.len - 1]));

    // One context has two offsets (base 0, deltas 0 and 1).
    const off = v2.items.len - t2.tri_entries.len - t2.ctx_offsets.len;
    std.mem.writeInt(u32, copy[4..8], 2 | (4 << 16), .little);
    std.mem.writeInt(u32, copy[off + 4 ..][0..4], 1 << 16, .little);
    const compact = try Table.parse(copy);
    try std.testing.expectEqual(t2.triConditional(t2.targetId("我"), t2.targetId("去"), t2.targetId("打")), compact.triConditional(t2.targetId("我"), t2.targetId("去"), t2.targetId("打")));
    // Pre-resolved context lookup matches triConditionalWithBi for both exact and backoff targets.
    {
        const w1 = compact.targetId("我");
        const w2 = compact.targetId("去");
        const ctx = compact.resolveCtx(w1, w2);
        for ([_][]const u8{ "打", "我", "</s>" }) |w3_text| {
            const w3 = compact.targetId(w3_text);
            const bi = compact.biConditional(w2, w3);
            try std.testing.expectApproxEqAbs(fmath.log(compact.triConditionalWithBi(w1, w2, w3, bi)), compact.logTriWithCtx(ctx, w3, fmath.log(bi)), 1e-12);
        }
        const miss_ctx = compact.resolveCtx(compact.targetId("打"), w1);
        const bi = compact.biConditional(w1, w2);
        try std.testing.expectEqual(fmath.log(bi), compact.logTriWithCtx(miss_ctx, w2, fmath.log(bi)));
    }
    try std.testing.expectError(error.BadTrigramModel, Table.parse(copy[0 .. copy.len - 1]));
    for ([_]usize{ off, off + 4, off + 6, 7, 15, 19, 27 }) |at| {
        copy[at] ^= 0xff;
        try std.testing.expectError(error.BadTrigramModel, Table.parse(copy));
        copy[at] ^= 0xff;
    }

    // Test flags |= 2 (embedded MSNM v1 payload): reject garbage, accept valid MSNM v1, rebase cleanly.
    var bad_nn = try std.testing.allocator.dupe(u8, v2.items);
    defer std.testing.allocator.free(bad_nn);
    std.mem.writeInt(u32, bad_nn[4..8], 2 | (2 << 16), .little);
    try std.testing.expectError(error.BadTrigramModel, Table.parse(bad_nn));

    var unified: std.ArrayList(u8) = .empty;
    defer unified.deinit(std.testing.allocator);
    try unified.appendSlice(std.testing.allocator, v2.items);
    std.mem.writeInt(u32, unified.items[4..8], 2 | (2 << 16), .little);
    // Append a minimal valid MSNM v1 (V=16, head=8, clusters=2, d=16, L=1, H=2, ff=32)
    try unified.appendSlice(std.testing.allocator, "MSNM");
    for ([_]u32{ 1, 16, 8, 2, 16, 1, 2, 32 }) |v| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, v, .little);
        try unified.appendSlice(std.testing.allocator, &b4);
    }
    for (0..12) |i| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, @intCast(0x4E00 + i), .little);
        try unified.appendSlice(std.testing.allocator, &b4);
    }
    // Payload: E(16*16 + 16*4) + cls(2*16 + 2*4) + b_tok(16*4) + b_cls(2*4) + g_final(16*4)
    // + L0: g_attn(16*4) + qkv(48*16+48*4) + o(16*16+16*4) + g_ffn(16*4) + f1(32*16+32*4) + f2(16*32+16*4)
    const zero_bytes: usize = (16 * 16 + 16 * 4) + (2 * 16 + 2 * 4) + (16 * 4) + (2 * 4) + (16 * 4) +
        (16 * 4) + (48 * 16 + 48 * 4) + (16 * 16 + 16 * 4) + (16 * 4) + (32 * 16 + 32 * 4) + (16 * 32 + 16 * 4);
    try unified.appendNTimes(std.testing.allocator, 0, zero_bytes);
    const tu = try Table.parse(unified.items);
    try std.testing.expect(tu.neural_bytes.len > 36);
    _ = try neural_lm.Table.parse(tu.neural_bytes);
    const ucopy = try std.testing.allocator.dupe(u8, unified.items);
    defer std.testing.allocator.free(ucopy);
    const umoved = tu.rebase(unified.items, ucopy);
    try std.testing.expect(@intFromPtr(umoved.neural_bytes.ptr) >= @intFromPtr(ucopy.ptr) and
        @intFromPtr(umoved.neural_bytes.ptr) + umoved.neural_bytes.len == @intFromPtr(ucopy.ptr) + ucopy.len);

    // Test flags |= 16 (3-byte piecewise 6-bit compact_3b) and flags |= 8 (embedded MSED v1).
    var c3: std.ArrayList(u8) = .empty;
    defer c3.deinit(std.testing.allocator);
    try c3.appendSlice(std.testing.allocator, v2.items[0..header_len]);
    std.mem.writeInt(u32, c3.items[4..8], 2 | ((16 | 2 | 8) << 16), .little);
    try c3.appendSlice(std.testing.allocator, t2.words);
    try c3.appendSlice(std.testing.allocator, t2.bi_offsets);
    for (0..t2.m_bi) |i| {
        const e32 = Table.u32at(t2.bi_entries, i * 4);
        const w_id = e32 >> q_bits;
        const neg_lp = @as(f64, @floatFromInt(e32 & q_mask)) / 512.0;
        var best_q: u32 = 0;
        var best_d: f64 = std.math.inf(f64);
        for (q6_bi_neg_ln, 0..) |g, qi| {
            const d = @abs(g - neg_lp);
            if (d < best_d) {
                best_d = d;
                best_q = @intCast(qi);
            }
        }
        const p24 = (w_id << q6_bits) | best_q;
        try c3.appendSlice(std.testing.allocator, &.{ @truncate(p24), @truncate(p24 >> 8), @truncate(p24 >> 16) });
    }
    try c3.appendSlice(std.testing.allocator, t2.tri_w1_offsets);
    try c3.appendSlice(std.testing.allocator, t2.ctx_w2_bo);
    try c3.appendSlice(std.testing.allocator, t2.ctx_offsets);
    for (0..t2.m_tri) |i| {
        const e32 = Table.u32at(t2.tri_entries, i * 4);
        const w_id = e32 >> q_bits;
        const neg_lp = @as(f64, @floatFromInt(e32 & q_mask)) / 512.0;
        var best_q: u32 = 0;
        var best_d: f64 = std.math.inf(f64);
        for (q6_tri_neg_ln, 0..) |g, qi| {
            const d = @abs(g - neg_lp);
            if (d < best_d) {
                best_d = d;
                best_q = @intCast(qi);
            }
        }
        const p24 = (w_id << q6_bits) | best_q;
        try c3.appendSlice(std.testing.allocator, &.{ @truncate(p24), @truncate(p24 >> 8), @truncate(p24 >> 16) });
    }
    // Append MSNM v1 from `tu` plus a minimal valid MSED v1 payload.
    try c3.appendSlice(std.testing.allocator, tu.neural_bytes);
    try c3.appendSlice(std.testing.allocator, "MSED");
    for ([_]u32{ 1, 8, 16, 16, 1, 2, 32, 16 }) |v| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, v, .little);
        try c3.appendSlice(std.testing.allocator, &b4);
    }
    for ([_]u32{ 0x4E00, 0x4E01, 0x4E02, 0x4E03, 0x4E04 }) |cp| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, cp, .little);
        try c3.appendSlice(std.testing.allocator, &b4);
    }
    const msed_body = (8 * 16 + 8 * 4) + (16 * 16 * 4) + (16 * 4 * 2) + (16 * 16 + 16 * 4 * 2) +
        (48 * 16 + 48 * 4 * 2) + (16 * 16 + 16 * 4 * 2) + (16 * 4 * 2) +
        (32 * 16 + 32 * 4 * 2) + (16 * 32 + 16 * 4 * 2) + (16 * 4 * 2) +
        (16 * 16 + 16 * 4 * 2) + (16 * 4) + 4;
    try c3.appendNTimes(std.testing.allocator, 0, msed_body);

    const t3 = try Table.parse(c3.items);
    try std.testing.expect(t3.compact_3b);
    try std.testing.expect(t3.neural_bytes.len == tu.neural_bytes.len);
    try std.testing.expect(t3.electra_bytes.len > 36);
    _ = try electra_rerank.Table.parse(t3.electra_bytes);
    const w_wo = t3.targetId("我");
    const w_qu = t3.targetId("去");
    const w_da = t3.targetId("打");
    const w_ans = t3.targetId("答");
    try std.testing.expect(t3.biConditional(w_qu, w_ans) > t3.biConditional(w_qu, w_da));
    try std.testing.expect(t3.triConditional(w_wo, w_qu, w_da) > t3.triConditional(w_wo, w_qu, w_ans));
    const ctx3 = t3.resolveCtx(w_wo, w_qu);
    const bi3 = t3.biConditional(w_qu, w_da);
    try std.testing.expectApproxEqAbs(fmath.log(t3.triConditionalWithBi(w_wo, w_qu, w_da, bi3)), t3.logTriWithCtx(ctx3, w_da, fmath.log(bi3)), 1e-12);
    const c3_copy = try std.testing.allocator.dupe(u8, c3.items);
    defer std.testing.allocator.free(c3_copy);
    const t3_moved = t3.rebase(c3.items, c3_copy);
    try std.testing.expectEqual(t3.triConditional(w_wo, w_qu, w_da), t3_moved.triConditional(w_wo, w_qu, w_da));
    try std.testing.expect(@intFromPtr(t3_moved.electra_bytes.ptr) + t3_moved.electra_bytes.len == @intFromPtr(c3_copy.ptr) + c3_copy.len);
    try std.testing.expectError(error.BadTrigramModel, Table.parse(c3.items[0 .. c3.items.len - 1]));
}
