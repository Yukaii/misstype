//! Developer model formats share the same conditional scoring contract.
const std = @import("std");
const fmath = @import("fmath.zig");
const full = @import("word_lm.zig");
const sparse = @import("sparse_lm.zig");
const trigram = @import("trigram_lm.zig");

pub const Table = union(enum) {
    full: full.Table,
    sparse: sparse.Table,
    trigram: trigram.Table,

    pub fn parse(bytes: []const u8) !Table {
        if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "MSLM")) return .{ .sparse = try sparse.Table.parse(bytes) };
        if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "MSTL")) {
            const t = try trigram.Table.parse(bytes);
            if (t.m_bi == 0) return error.BadTrigramModel;
            return .{ .trigram = t };
        }
        return .{ .full = try full.Table.parse(bytes) };
    }
    pub fn trigramTable(self: Table) ?trigram.Table {
        return switch (self) {
            .trigram => |t| t,
            else => null,
        };
    }
    /// The same table over `new`, a byte-identical copy of the `old` it was
    /// parsed from: no second validation pass over 22 MB.
    pub fn rebase(self: Table, old: []const u8, new: []const u8) Table {
        std.debug.assert(old.len == new.len);
        const move = struct {
            fn slice(s: []const u8, from: []const u8, to: []const u8) []const u8 {
                if (s.len == 0) return s;
                const at = @intFromPtr(s.ptr) - @intFromPtr(from.ptr);
                return to[at..][0..s.len];
            }
        }.slice;
        return switch (self) {
            .full => |t| blk: {
                var moved = t;
                moved.words = move(t.words, old, new);
                moved.pairs = move(t.pairs, old, new);
                break :blk .{ .full = moved };
            },
            .sparse => |t| blk: {
                var moved = t;
                moved.words = move(t.words, old, new);
                moved.pairs = move(t.pairs, old, new);
                moved.offsets = move(t.offsets, old, new);
                break :blk .{ .sparse = moved };
            },
            .trigram => |t| .{ .trigram = t.rebase(old, new) },
        };
    }
    pub fn probability(self: Table, previous: []const u8, word: []const u8) f64 {
        return switch (self) {
            .full => |table| table.probability(previous, word),
            .sparse => |table| table.probability(previous, word),
            .trigram => |table| table.probability(previous, word),
        };
    }
    /// Word-path search scores many entries against few histories: resolve
    /// each word once (`history`, `target`), then score pairs of IDs.
    pub fn history(self: Table, previous: []const u8) u32 {
        return switch (self) {
            .full => |table| table.historyId(previous),
            .sparse => |table| table.historyId(previous),
            .trigram => |table| table.historyId(previous),
        };
    }
    pub fn target(self: Table, word: []const u8) u32 {
        return switch (self) {
            .full => |table| table.targetId(word),
            .sparse => |table| table.targetId(word),
            .trigram => |table| table.targetId(word),
        };
    }
    /// Whether the model has its own record for `word` (not the UNK fallback).
    pub fn knows(self: Table, word: []const u8) bool {
        return switch (self) {
            .full => |table| table.record(full.key(word)) != null,
            .sparse => |table| table.lookup(full.key(word)) != null,
            .trigram => |table| table.knows(word),
        };
    }
    pub fn unknownId(self: Table) u32 {
        return switch (self) {
            .full => |table| table.targetId("<unk>"),
            .sparse => |table| @intCast(table.unknown),
            .trigram => |table| @intCast(table.unknown),
        };
    }
    pub fn conditional(self: Table, h: u32, w: u32) f64 {
        return switch (self) {
            .full => |table| table.conditional(h, w),
            .sparse => |table| table.conditional(h, w),
            .trigram => |table| table.biConditional(h, w),
        };
    }
};

/// Memo of ln P(w | h) for one model: a direct-mapped table. Every key
/// re-decodes the composition several times over (each split, the recovery
/// lane, the previous key's text again), scoring mostly the same pairs; a
/// row search in a 22 MB table is a few cache misses each. A hit returns
/// the very value `fmath.log(conditional(h, w))` computed, so decoding is
/// unchanged. Not thread-safe, like the engine (docs/cross-platform.md).
pub const LogCache = struct {
    const Entry = struct {
        key: u64 = empty,
        value: f64 = undefined,
    };
    entries: [slots]Entry = @splat(.{}),

    pub const slots = 1 << 15;
    const empty = std.math.maxInt(u64);

    pub fn logConditional(cache: *LogCache, table: Table, h: u32, w: u32) f64 {
        const key = @as(u64, h) << 32 | w;
        const slot: usize = @intCast((key *% 0x9E3779B97F4A7C15) >> (64 - @ctz(@as(u64, slots))));
        const e = &cache.entries[slot];
        if (e.key == key) return e.value;
        const value = fmath.log(table.conditional(h, w));
        e.* = .{ .key = key, .value = value };
        return value;
    }
};

test "a rebased table scores like a fresh parse of the copy" {
    inline for (.{ &full.fixture, &sparse.fixture, &sparse.fixture_v2, &sparse.fixture_v3 }) |bytes| {
        const table = try Table.parse(bytes);
        const copy = try std.testing.allocator.dupe(u8, bytes);
        defer std.testing.allocator.free(copy);
        const moved = table.rebase(bytes, copy);
        const fresh = try Table.parse(copy);
        for ([_][]const u8{ "", "你", "妳", "unseen" }) |previous| {
            for ([_][]const u8{ "你", "妳", "</s>", "absent" }) |word| {
                try std.testing.expectEqual(fresh.probability(previous, word), moved.probability(previous, word));
            }
        }
        // Nothing of the moved table still points into the original bytes.
        const slices: []const []const u8 = switch (moved) {
            .full => |t| &.{ t.words, t.pairs },
            .sparse => |t| &.{ t.words, t.pairs, t.offsets },
            .trigram => |t| &.{ t.words, t.bi_offsets, t.bi_entries, t.ctx_keys, t.ctx_bo, t.tri_w1_offsets, t.ctx_w2_bo, t.ctx_offsets, t.tri_entries, t.neural_bytes, t.electra_bytes },
        };
        for (slices) |s| if (s.len > 0) {
            try std.testing.expect(@intFromPtr(s.ptr) >= @intFromPtr(copy.ptr) and @intFromPtr(s.ptr) + s.len <= @intFromPtr(copy.ptr) + copy.len);
        };
    }
}

test "the log cache returns what it would compute" {
    const table = try Table.parse(&sparse.fixture);
    var cache: LogCache = .{};
    for (0..3) |_| for (0..5) |h| for (0..5) |w| {
        const want = fmath.log(table.conditional(@intCast(h), @intCast(w)));
        try std.testing.expectEqual(want, cache.logConditional(table, @intCast(h), @intCast(w)));
    };
}

test "ID scoring equals string scoring" {
    inline for (.{ &full.fixture, &sparse.fixture }) |bytes| {
        const table = try Table.parse(bytes);
        for ([_][]const u8{ "", "你", "妳", "unseen" }) |previous| {
            for ([_][]const u8{ "你", "妳", "</s>", "absent" }) |word| {
                try std.testing.expectEqual(table.probability(previous, word), table.conditional(table.history(previous), table.target(word)));
            }
        }
    }
}
