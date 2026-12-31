//! MSSY v1: compact per-row int8 bidirectional syllable-to-character Transformer encoder
//! (4-layer Pre-LN d=320 h=5 d_ff=1280 max_len=64, ~9.36 MiB).
//!
//! Pure Zig, zero external dependencies, deterministic, portable SIMD
//! (with `aarch64` runtime-detected `i8mm` (`smmla`) and `sdot` fast paths).
//! Output logits are computed sparsely only over the lexicon-allowed characters for each
//! typed `(base_id, tone_id)` syllable, keeping a full clause pass well under 1 ms.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const keyboard = @import("keyboard.zig");
const storage = @import("storage.zig");

const has_aarch64_dotprod = builtin.cpu.arch == .aarch64 and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .dotprod);

const has_static_i8mm = builtin.cpu.arch == .aarch64 and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .i8mm);

const can_runtime_i8mm = builtin.cpu.arch == .aarch64 and builtin.os.tag == .macos;

var cached_i8mm: std.atomic.Value(u8) = std.atomic.Value(u8).init(0); // 0=unknown, 1=no, 2=yes

fn runtimeHasI8mm() bool {
    if (comptime has_static_i8mm) return true;
    if (comptime !can_runtime_i8mm) return false;
    const v = cached_i8mm.load(.monotonic);
    if (v != 0) return v == 2;
    var val: c_int = 0;
    var size: usize = @sizeOf(c_int);
    const rc = std.c.sysctlbyname("hw.optional.arm.FEAT_I8MM", &val, &size, null, 0);
    const ok = (rc == 0 and val != 0);
    cached_i8mm.store(if (ok) 2 else 1, .monotonic);
    return ok;
}

pub const header_len: usize = 48;
pub const max_d: usize = 512;
pub const max_ff: usize = 2048;
pub const max_layers: usize = 12;
pub const max_seq_lim: usize = 64;
pub const floor_logp: f32 = -20.0;

pub const Entry = struct {
    cp: u32,
    lp: f32,
};

pub const Pos = struct {
    floor_lp: f32,
    entries: []const Entry,
};

pub const LayerOffsets = struct {
    ln1_w: usize,
    ln1_b: usize,
    qkv_q: usize,
    qkv_s: usize,
    qkv_b: usize,
    proj_q: usize,
    proj_s: usize,
    proj_b: usize,
    ln2_w: usize,
    ln2_b: usize,
    fc1_q: usize,
    fc1_s: usize,
    fc1_b: usize,
    fc2_q: usize,
    fc2_s: usize,
    fc2_b: usize,
};

pub const Table = struct {
    bytes: []const u8,
    v_syl: usize,
    v_char: usize,
    d: usize,
    n_layers: usize,
    n_heads: usize,
    head_dim: usize,
    d_ff: usize,
    max_len: usize,
    n_allowed: usize,
    base_keys_bytes: usize,

    off_base_keys: usize,
    off_char_cps: usize,
    off_allowed_off: usize,
    off_allowed_cids: usize,

    off_syl_q: usize,
    off_syl_s: usize,
    off_tone_emb: usize,
    off_pos_emb: usize,
    off_in_ln_w: usize,
    off_in_ln_b: usize,
    layers: [max_layers]LayerOffsets = undefined,
    off_out_ln_w: usize,
    off_out_ln_b: usize,
    off_head_q: usize,
    off_head_s: usize,
    off_head_b: usize,

    fn u32at(b: []const u8, off: usize) u32 {
        return std.mem.readInt(u32, b[off..][0..4], .little);
    }

    pub fn parse(b: []const u8) !Table {
        if (b.len < header_len or !std.mem.eql(u8, b[0..4], "MSSY")) return error.BadSylEncModel;
        const version = u32at(b, 4);
        if (version != 1) return error.BadSylEncModel;

        const v_syl: usize = u32at(b, 8);
        const v_char: usize = u32at(b, 12);
        const d: usize = u32at(b, 16);
        const n_layers: usize = u32at(b, 20);
        const n_heads: usize = u32at(b, 24);
        const d_ff: usize = u32at(b, 28);
        const max_len: usize = u32at(b, 32);
        const n_allowed: usize = u32at(b, 36);
        const base_keys_bytes: usize = u32at(b, 40);
        const expected_crc: u32 = u32at(b, 44);

        if (v_syl < 2 or v_syl > 4096) return error.BadSylEncModel;
        if (v_char < 3 or v_char > 65535) return error.BadSylEncModel;
        if (d == 0 or d > max_d or d % 16 != 0) return error.BadSylEncModel;
        if (n_layers == 0 or n_layers > max_layers) return error.BadSylEncModel;
        if (n_heads == 0 or d % n_heads != 0) return error.BadSylEncModel;
        if (d_ff == 0 or d_ff > max_ff or d_ff % 16 != 0) return error.BadSylEncModel;
        if (max_len < 4 or max_len > max_seq_lim) return error.BadSylEncModel;
        if (base_keys_bytes % 4 != 0 or base_keys_bytes < v_syl) return error.BadSylEncModel;

        var t: Table = .{
            .bytes = b,
            .v_syl = v_syl,
            .v_char = v_char,
            .d = d,
            .n_layers = n_layers,
            .n_heads = n_heads,
            .head_dim = d / n_heads,
            .d_ff = d_ff,
            .max_len = max_len,
            .n_allowed = n_allowed,
            .base_keys_bytes = base_keys_bytes,
            .off_base_keys = 0,
            .off_char_cps = 0,
            .off_allowed_off = 0,
            .off_allowed_cids = 0,
            .off_syl_q = 0,
            .off_syl_s = 0,
            .off_tone_emb = 0,
            .off_pos_emb = 0,
            .off_in_ln_w = 0,
            .off_in_ln_b = 0,
            .off_out_ln_w = 0,
            .off_out_ln_b = 0,
            .off_head_q = 0,
            .off_head_s = 0,
            .off_head_b = 0,
        };

        var pos: u64 = header_len;
        const advance = struct {
            fn f(p: *u64, add: u64, lim: usize) !usize {
                const start = p.*;
                const end = start + add;
                if (end > lim) return error.BadSylEncModel;
                p.* = end;
                return @intCast(start);
            }
        }.f;

        t.off_base_keys = try advance(&pos, base_keys_bytes, b.len);
        t.off_char_cps = try advance(&pos, @as(u64, v_char) * 4, b.len);
        t.off_allowed_off = try advance(&pos, @as(u64, v_syl * 6 + 1) * 4, b.len);
        const cids_padded: u64 = ((@as(u64, n_allowed) * 2 + 3) / 4) * 4;
        t.off_allowed_cids = try advance(&pos, cids_padded, b.len);

        t.off_syl_q = try advance(&pos, @as(u64, v_syl) * d, b.len);
        t.off_syl_s = try advance(&pos, @as(u64, v_syl) * 4, b.len);
        t.off_tone_emb = try advance(&pos, @as(u64, 6) * d * 4, b.len);
        t.off_pos_emb = try advance(&pos, @as(u64, max_len) * d * 4, b.len);
        t.off_in_ln_w = try advance(&pos, @as(u64, d) * 4, b.len);
        t.off_in_ln_b = try advance(&pos, @as(u64, d) * 4, b.len);

        for (0..n_layers) |l| {
            var lo: LayerOffsets = undefined;
            lo.ln1_w = try advance(&pos, @as(u64, d) * 4, b.len);
            lo.ln1_b = try advance(&pos, @as(u64, d) * 4, b.len);
            lo.qkv_q = try advance(&pos, @as(u64, 3 * d) * d, b.len);
            lo.qkv_s = try advance(&pos, @as(u64, 3 * d) * 4, b.len);
            lo.qkv_b = try advance(&pos, @as(u64, 3 * d) * 4, b.len);
            lo.proj_q = try advance(&pos, @as(u64, d) * d, b.len);
            lo.proj_s = try advance(&pos, @as(u64, d) * 4, b.len);
            lo.proj_b = try advance(&pos, @as(u64, d) * 4, b.len);
            lo.ln2_w = try advance(&pos, @as(u64, d) * 4, b.len);
            lo.ln2_b = try advance(&pos, @as(u64, d) * 4, b.len);
            lo.fc1_q = try advance(&pos, @as(u64, d_ff) * d, b.len);
            lo.fc1_s = try advance(&pos, @as(u64, d_ff) * 4, b.len);
            lo.fc1_b = try advance(&pos, @as(u64, d_ff) * 4, b.len);
            lo.fc2_q = try advance(&pos, @as(u64, d) * d_ff, b.len);
            lo.fc2_s = try advance(&pos, @as(u64, d) * 4, b.len);
            lo.fc2_b = try advance(&pos, @as(u64, d) * 4, b.len);
            t.layers[l] = lo;
        }

        t.off_out_ln_w = try advance(&pos, @as(u64, d) * 4, b.len);
        t.off_out_ln_b = try advance(&pos, @as(u64, d) * 4, b.len);
        t.off_head_q = try advance(&pos, @as(u64, v_char) * d, b.len);
        t.off_head_s = try advance(&pos, @as(u64, v_char) * 4, b.len);
        t.off_head_b = try advance(&pos, @as(u64, v_char) * 4, b.len);

        if (pos != b.len) return error.BadSylEncModel;

        // Verify CRC32 over full payload.
        const actual_crc = std.hash.Crc32.hash(b[header_len..]);
        if (actual_crc != expected_crc) return error.BadSylEncModel;

        // Validate base_keys_table structure.
        var bp: usize = t.off_base_keys;
        const b_end = t.off_base_keys + base_keys_bytes;
        for (0..v_syl) |_| {
            if (bp >= b_end) return error.BadSylEncModel;
            const slen: usize = b[bp];
            bp += 1;
            if (bp + slen > b_end) return error.BadSylEncModel;
            bp += slen;
        }

        // Validate allowed_off monotonicity & allowed_cids bounds.
        var prev: u32 = u32at(b, t.off_allowed_off);
        if (prev != 0) return error.BadSylEncModel;
        for (1..v_syl * 6 + 1) |i| {
            const cur = u32at(b, t.off_allowed_off + i * 4);
            if (cur < prev) return error.BadSylEncModel;
            prev = cur;
        }
        if (prev != n_allowed) return error.BadSylEncModel;
        for (0..n_allowed) |i| {
            const cid = std.mem.readInt(u16, b[t.off_allowed_cids + i * 2 ..][0..2], .little);
            if (cid >= v_char) return error.BadSylEncModel;
        }
        return t;
    }

    pub fn charCp(self: *const Table, cid: u16) u32 {
        return u32at(self.bytes, self.off_char_cps + @as(usize, cid) * 4);
    }

    pub fn allowedSpan(self: *const Table, base_id: u16, tone_id: u8) struct { start: usize, end: usize } {
        const key: usize = @as(usize, base_id) * 6 + @as(usize, tone_id);
        const s = u32at(self.bytes, self.off_allowed_off + key * 4);
        const e = u32at(self.bytes, self.off_allowed_off + (key + 1) * 4);
        return .{ .start = s, .end = e };
    }

    pub fn allowedCidAt(self: *const Table, idx: usize) u16 {
        return std.mem.readInt(u16, self.bytes[self.off_allowed_cids + idx * 2 ..][0..2], .little);
    }

    fn i8Slice(self: *const Table, off: usize, len: usize) []const i8 {
        const ptr: [*]const i8 = @ptrCast(self.bytes.ptr + off);
        return ptr[0..len];
    }

    fn f32Bytes(self: *const Table, off: usize, count: usize) []const u8 {
        return self.bytes[off .. off + count * 4];
    }
};

fn readF32LE(b: []const u8, idx: usize) f32 {
    return @bitCast(std.mem.readInt(u32, b[idx * 4 ..][0..4], .little));
}

fn copyF32LE(dst: []f32, b: []const u8) void {
    for (dst, 0..) |*v, i| v.* = readF32LE(b, i);
}

fn layerNormInPlace(x: []f32, w: []const f32, b: []const f32) void {
    const V8 = @Vector(8, f32);
    const inv_n: f32 = 1.0 / @as(f32, @floatFromInt(x.len));
    var sum_v: V8 = @splat(0);
    var i: usize = 0;
    while (i + 8 <= x.len) : (i += 8) sum_v += @as(V8, x[i..][0..8].*);
    var mean: f32 = @reduce(.Add, sum_v);
    while (i < x.len) : (i += 1) mean += x[i];
    mean *= inv_n;

    const mean_v: V8 = @splat(mean);
    var var_v: V8 = @splat(0);
    i = 0;
    while (i + 8 <= x.len) : (i += 8) {
        const d = @as(V8, x[i..][0..8].*) - mean_v;
        var_v += d * d;
    }
    var var_sum: f32 = @reduce(.Add, var_v);
    while (i < x.len) : (i += 1) {
        const d = x[i] - mean;
        var_sum += d * d;
    }
    // PyTorch nn.LayerNorm default eps = 1e-5.
    const inv_std: f32 = 1.0 / @sqrt(var_sum * inv_n + 1e-5);
    const istd_v: V8 = @splat(inv_std);
    i = 0;
    while (i + 8 <= x.len) : (i += 8) {
        const xv: V8 = x[i..][0..8].*;
        const wv: V8 = w[i..][0..8].*;
        const bv: V8 = b[i..][0..8].*;
        x[i..][0..8].* = (xv - mean_v) * istd_v * wv + bv;
    }
    while (i < x.len) : (i += 1) x[i] = (x[i] - mean) * inv_std * w[i] + b[i];
}

fn geluInPlace(buf: []f32) void {
    // Abramowitz-Stegun erf approximation (matches PyTorch exact F.gelu to ~1e-7).
    const V8 = @Vector(8, f32);
    const VI8 = @Vector(8, i32);
    const VU8 = @Vector(8, u32);
    const inv_sqrt2: V8 = @splat(0.7071067811865475);
    const log2e: V8 = @splat(1.4426950408889634);
    const zero: V8 = @splat(0.0);
    const one: V8 = @splat(1.0);
    const half: V8 = @splat(0.5);
    const cap_u: V8 = @splat(25.0);
    const p_a: V8 = @splat(0.3275911);
    const c1: V8 = @splat(0.254829592);
    const c2: V8 = @splat(-0.284496736);
    const c3: V8 = @splat(1.421413741);
    const c4: V8 = @splat(-1.453152027);
    const c5: V8 = @splat(1.061405429);
    const e1: V8 = @splat(-0.69314718);
    const e2: V8 = @splat(0.24022651);
    const e3: V8 = @splat(-0.05550411);
    const e4: V8 = @splat(0.00961813);
    const e5: V8 = @splat(-0.00133336);
    const e6: V8 = @splat(0.00015404);
    const bias127: VI8 = @splat(127);

    var i: usize = 0;
    while (i + 8 <= buf.len) : (i += 8) {
        const x: V8 = buf[i..][0..8].*;
        const ax = @abs(x) * inv_sqrt2;
        const t = one / (one + p_a * ax);
        const poly = ((((c5 * t + c4) * t + c3) * t + c2) * t + c1) * t;
        const u = @min(ax * ax, cap_u);
        const u_log2e = u * log2e;
        const n_i: VI8 = @intFromFloat(@floor(u_log2e));
        const r = u_log2e - @as(V8, @floatFromInt(n_i));
        const exp_r = one + r * (e1 + r * (e2 + r * (e3 + r * (e4 + r * (e5 + r * e6)))));
        const pow2_neg_n: V8 = @bitCast(@as(VU8, @bitCast(bias127 - n_i)) << @as(@Vector(8, u5), @splat(23)));
        const exp_neg_u = exp_r * pow2_neg_n;
        const erf_ax = one - poly * exp_neg_u;
        const erf_x = @select(f32, x >= zero, erf_ax, -erf_ax);
        buf[i..][0..8].* = half * x * (one + erf_x);
    }
    while (i < buf.len) : (i += 1) {
        const x = buf[i];
        const ax = @abs(x) * 0.7071067811865475;
        const t = 1.0 / (1.0 + 0.3275911 * ax);
        const poly = ((((1.061405429 * t - 1.453152027) * t + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t;
        const erf_ax = 1.0 - poly * @exp(-@min(ax * ax, 25.0));
        const erf_x = if (x >= 0) erf_ax else -erf_ax;
        buf[i] = 0.5 * x * (1.0 + erf_x);
    }
}

fn quantizeRow(dst: []i8, src: []const f32) f32 {
    const V8 = @Vector(8, f32);
    var mv: V8 = @splat(0);
    var i: usize = 0;
    while (i + 8 <= src.len) : (i += 8) mv = @max(mv, @abs(@as(V8, src[i..][0..8].*)));
    var amax: f32 = @reduce(.Max, mv);
    while (i < src.len) : (i += 1) amax = @max(amax, @abs(src[i]));
    if (amax == 0) {
        @memset(dst, 0);
        return 1.0;
    }
    const scale = amax / 127.0;
    const inv: f32 = 127.0 / amax;
    const inv_v: V8 = @splat(inv);
    const lo_v: V8 = @splat(-127.0);
    const hi_v: V8 = @splat(127.0);
    i = 0;
    while (i + 8 <= src.len) : (i += 8) {
        const qf = std.math.clamp(@round(@as(V8, src[i..][0..8].*) * inv_v), lo_v, hi_v);
        const qi: @Vector(8, i32) = @intFromFloat(qf);
        const q8: @Vector(8, i8) = @intCast(qi);
        dst[i..][0..8].* = q8;
    }
    while (i < src.len) : (i += 1) {
        dst[i] = @intFromFloat(std.math.clamp(@round(src[i] * inv), -127.0, 127.0));
    }
    return scale;
}

inline fn dotI8Row(w: [*]const i8, x: [*]const i8, k: usize) i32 {
    const V16 = @Vector(16, i8);
    if (comptime has_aarch64_dotprod) {
        var acc: @Vector(4, i32) = @splat(0);
        var i: usize = 0;
        while (i + 16 <= k) : (i += 16) {
            const vw: V16 = w[i..][0..16].*;
            const vx: V16 = x[i..][0..16].*;
            asm ("sdot %[acc].4s, %[va].16b, %[vb].16b"
                : [acc] "+w" (acc),
                : [va] "w" (vw),
                  [vb] "w" (vx),
            );
        }
        return @reduce(.Add, acc);
    } else {
        const VI16 = @Vector(16, i16);
        const VI32 = @Vector(8, i32);
        var acc: VI32 = @splat(0);
        var i: usize = 0;
        const lo_m = [8]i32{ 0, 1, 2, 3, 4, 5, 6, 7 };
        const hi_m = [8]i32{ 8, 9, 10, 11, 12, 13, 14, 15 };
        while (i + 16 <= k) : (i += 16) {
            const vw: V16 = w[i..][0..16].*;
            const vx: V16 = x[i..][0..16].*;
            const prod: VI16 = @as(VI16, vw) * @as(VI16, vx);
            acc += @as(VI32, @shuffle(i16, prod, undefined, lo_m)) + @as(VI32, @shuffle(i16, prod, undefined, hi_m));
        }
        return @reduce(.Add, acc);
    }
}

inline fn dotI8PackedPair(wp: [*]const i8, x: [*]const i8, k: usize) [2]i32 {
    const V16 = @Vector(16, i8);
    const mask0 = [16]i32{ 0, 1, 2, 3, 4, 5, 6, 7, -1, -2, -3, -4, -5, -6, -7, -8 };
    const mask1 = [16]i32{ 8, 9, 10, 11, 12, 13, 14, 15, -9, -10, -11, -12, -13, -14, -15, -16 };
    if (comptime has_aarch64_dotprod) {
        var acc0: @Vector(4, i32) = @splat(0);
        var acc1: @Vector(4, i32) = @splat(0);
        var i: usize = 0;
        while (i + 16 <= k) : (i += 16) {
            const p0: V16 = wp[i * 2 ..][0..16].*;
            const p1: V16 = wp[i * 2 + 16 ..][0..16].*;
            const vw0: V16 = @shuffle(i8, p0, p1, mask0);
            const vw1: V16 = @shuffle(i8, p0, p1, mask1);
            const vx: V16 = x[i..][0..16].*;
            asm ("sdot %[acc].4s, %[va].16b, %[vb].16b"
                : [acc] "+w" (acc0),
                : [va] "w" (vw0),
                  [vb] "w" (vx),
            );
            asm ("sdot %[acc].4s, %[va].16b, %[vb].16b"
                : [acc] "+w" (acc1),
                : [va] "w" (vw1),
                  [vb] "w" (vx),
            );
        }
        return .{ @reduce(.Add, acc0), @reduce(.Add, acc1) };
    } else {
        const VI16 = @Vector(16, i16);
        const VI32 = @Vector(8, i32);
        var acc0: VI32 = @splat(0);
        var acc1: VI32 = @splat(0);
        const lo_m = [8]i32{ 0, 1, 2, 3, 4, 5, 6, 7 };
        const hi_m = [8]i32{ 8, 9, 10, 11, 12, 13, 14, 15 };
        var i: usize = 0;
        while (i + 16 <= k) : (i += 16) {
            const p0: V16 = wp[i * 2 ..][0..16].*;
            const p1: V16 = wp[i * 2 + 16 ..][0..16].*;
            const vw0: V16 = @shuffle(i8, p0, p1, mask0);
            const vw1: V16 = @shuffle(i8, p0, p1, mask1);
            const vx: V16 = x[i..][0..16].*;
            const vx16: VI16 = vx;
            const prod0: VI16 = @as(VI16, vw0) * vx16;
            const prod1: VI16 = @as(VI16, vw1) * vx16;
            acc0 += @as(VI32, @shuffle(i16, prod0, undefined, lo_m)) + @as(VI32, @shuffle(i16, prod0, undefined, hi_m));
            acc1 += @as(VI32, @shuffle(i16, prod1, undefined, lo_m)) + @as(VI32, @shuffle(i16, prod1, undefined, hi_m));
        }
        return .{ @reduce(.Add, acc0), @reduce(.Add, acc1) };
    }
}

inline fn smmlaOp(acc: *@Vector(4, i32), va: @Vector(16, i8), vb: @Vector(16, i8)) void {
    var v = acc.*;
    asm (".arch_extension i8mm\nsmmla %[acc].4s, %[va].16b, %[vb].16b"
        : [acc] "+w" (v),
        : [va] "w" (va),
          [vb] "w" (vb),
    );
    acc.* = v;
}

fn gemmI8mm8x(
    comptime P: usize,
    comptime OutStride: usize,
    out: *[max_seq_lim][OutStride]f32,
    w_q: []const i8,
    w_s_bytes: []const u8,
    bias: []const f32,
    xp: *const [max_seq_lim / 2][2 * max_ff]i8,
    x_s: []const f32,
    n_toks: usize,
    r_blk: usize,
    r_end: usize,
    k: usize,
    p_base: usize,
) void {
    const V4 = @Vector(4, i32);
    const V16 = @Vector(16, i8);
    const k2 = k * 2;
    var r: usize = r_blk;
    while (r + 8 <= r_end) : (r += 8) {
        const wa = w_q.ptr + r * k;
        const wb = wa + k2;
        const wc = wb + k2;
        const wd = wc + k2;
        var a: [P]V4 = @splat(@splat(0));
        var b: [P]V4 = @splat(@splat(0));
        var c: [P]V4 = @splat(@splat(0));
        var d_acc: [P]V4 = @splat(@splat(0));
        var off: usize = 0;
        while (off < k2) : (off += 16) {
            const vw0: V16 = wa[off..][0..16].*;
            const vw1: V16 = wb[off..][0..16].*;
            const vw2: V16 = wc[off..][0..16].*;
            const vw3: V16 = wd[off..][0..16].*;
            inline for (0..P) |dp| {
                const vx: V16 = xp[p_base + dp][off..][0..16].*;
                smmlaOp(&a[dp], vw0, vx);
                smmlaOp(&b[dp], vw1, vx);
                smmlaOp(&c[dp], vw2, vx);
                smmlaOp(&d_acc[dp], vw3, vx);
            }
        }
        var ws: [8]f32 = undefined;
        var bi: [8]f32 = undefined;
        inline for (0..8) |j| {
            ws[j] = readF32LE(w_s_bytes, r + j);
            bi[j] = bias[r + j];
        }
        inline for (0..P) |dp| {
            const t0 = (p_base + dp) * 2;
            const t1 = t0 + 1;
            const xs0 = x_s[t0];
            out[t0][r + 0] = @as(f32, @floatFromInt(a[dp][0])) * (ws[0] * xs0) + bi[0];
            out[t0][r + 1] = @as(f32, @floatFromInt(a[dp][2])) * (ws[1] * xs0) + bi[1];
            out[t0][r + 2] = @as(f32, @floatFromInt(b[dp][0])) * (ws[2] * xs0) + bi[2];
            out[t0][r + 3] = @as(f32, @floatFromInt(b[dp][2])) * (ws[3] * xs0) + bi[3];
            out[t0][r + 4] = @as(f32, @floatFromInt(c[dp][0])) * (ws[4] * xs0) + bi[4];
            out[t0][r + 5] = @as(f32, @floatFromInt(c[dp][2])) * (ws[5] * xs0) + bi[5];
            out[t0][r + 6] = @as(f32, @floatFromInt(d_acc[dp][0])) * (ws[6] * xs0) + bi[6];
            out[t0][r + 7] = @as(f32, @floatFromInt(d_acc[dp][2])) * (ws[7] * xs0) + bi[7];
            if (t1 < n_toks) {
                const xs1 = x_s[t1];
                out[t1][r + 0] = @as(f32, @floatFromInt(a[dp][1])) * (ws[0] * xs1) + bi[0];
                out[t1][r + 1] = @as(f32, @floatFromInt(a[dp][3])) * (ws[1] * xs1) + bi[1];
                out[t1][r + 2] = @as(f32, @floatFromInt(b[dp][1])) * (ws[2] * xs1) + bi[2];
                out[t1][r + 3] = @as(f32, @floatFromInt(b[dp][3])) * (ws[3] * xs1) + bi[3];
                out[t1][r + 4] = @as(f32, @floatFromInt(c[dp][1])) * (ws[4] * xs1) + bi[4];
                out[t1][r + 5] = @as(f32, @floatFromInt(c[dp][3])) * (ws[5] * xs1) + bi[5];
                out[t1][r + 6] = @as(f32, @floatFromInt(d_acc[dp][1])) * (ws[6] * xs1) + bi[6];
                out[t1][r + 7] = @as(f32, @floatFromInt(d_acc[dp][3])) * (ws[7] * xs1) + bi[7];
            }
        }
    }
}

fn gemmI8Batch(
    comptime OutStride: usize,
    comptime InStride: usize,
    out: *[max_seq_lim][OutStride]f32,
    w_q: []const i8,
    w_s_bytes: []const u8,
    bias: []const f32,
    x_q: *const [max_seq_lim][InStride]i8,
    x_s: []const f32,
    xp: *[max_seq_lim / 2][2 * max_ff]i8,
    n_toks: usize,
    m: usize,
    k: usize,
    use_i8mm: bool,
) void {
    if (comptime (has_static_i8mm or can_runtime_i8mm)) {
        if (use_i8mm and n_toks >= 2 and (m & 7) == 0 and (k & 15) == 0) {
            const V16 = @Vector(16, i8);
            const n_pairs = (n_toks + 1) / 2;
            const mask_lo = [16]i32{ 0, 1, 2, 3, 4, 5, 6, 7, -1, -2, -3, -4, -5, -6, -7, -8 };
            const mask_hi = [16]i32{ 8, 9, 10, 11, 12, 13, 14, 15, -9, -10, -11, -12, -13, -14, -15, -16 };
            for (0..n_pairs) |p| {
                const t0 = p * 2;
                const t1 = @min(t0 + 1, n_toks - 1);
                const dst = &xp[p];
                var i: usize = 0;
                while (i < k) : (i += 16) {
                    const x0: V16 = x_q[t0][i..][0..16].*;
                    const x1: V16 = x_q[t1][i..][0..16].*;
                    dst[i * 2 ..][0..16].* = @shuffle(i8, x0, x1, mask_lo);
                    dst[i * 2 + 16 ..][0..16].* = @shuffle(i8, x0, x1, mask_hi);
                }
            }
            var r_blk: usize = 0;
            while (r_blk < m) : (r_blk += 64) {
                const r_end = @min(r_blk + 64, m);
                var p_base: usize = 0;
                while (p_base < n_pairs) {
                    const p_rem = n_pairs - p_base;
                    switch (@min(p_rem, 4)) {
                        4 => gemmI8mm8x(4, OutStride, out, w_q, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base),
                        3 => gemmI8mm8x(3, OutStride, out, w_q, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base),
                        2 => gemmI8mm8x(2, OutStride, out, w_q, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base),
                        1 => gemmI8mm8x(1, OutStride, out, w_q, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base),
                        else => unreachable,
                    }
                    p_base += @min(p_rem, 4);
                }
            }
            return;
        }
    }
    var r: usize = 0;
    while (r + 2 <= m) : (r += 2) {
        const wp = w_q.ptr + r * k;
        const ws0 = readF32LE(w_s_bytes, r);
        const ws1 = readF32LE(w_s_bytes, r + 1);
        const b0 = bias[r];
        const b1 = bias[r + 1];
        for (0..n_toks) |t| {
            const acc = dotI8PackedPair(wp, &x_q[t], k);
            const xs = x_s[t];
            out[t][r] = @as(f32, @floatFromInt(acc[0])) * (ws0 * xs) + b0;
            out[t][r + 1] = @as(f32, @floatFromInt(acc[1])) * (ws1 * xs) + b1;
        }
    }
}

const Scratch = struct {
    x: [max_seq_lim][max_d]f32 = undefined,
    h: [max_seq_lim][max_d]f32 = undefined,
    qkv: [max_seq_lim][3 * max_d]f32 = undefined,
    attn_out: [max_seq_lim][max_d]f32 = undefined,
    ff: [max_seq_lim][max_ff]f32 = undefined,
    x_q: [max_seq_lim][max_d]i8 = undefined,
    ff_q: [max_seq_lim][max_ff]i8 = undefined,
    x_s: [max_seq_lim]f32 = undefined,
    xp: [max_seq_lim / 2][2 * max_ff]i8 = undefined,
    ln_w: [max_d]f32 = undefined,
    ln_b: [max_d]f32 = undefined,
    bias_qkv: [3 * max_d]f32 = undefined,
    bias_d: [max_d]f32 = undefined,
    bias_ff: [max_ff]f32 = undefined,
    scores: [max_seq_lim]f32 = undefined,
};

pub const RunResult = struct {
    pos: []const Pos,
    base_ids: []const u16,
    tone_ids: []const u8,
};

pub fn toneKeyToId(t: ?u8) u8 {
    return if (t) |c| switch (c) {
        ' ' => 1,
        '6' => 2,
        '3' => 3,
        '4' => 4,
        '7' => 5,
        else => 0,
    } else 0;
}

/// Runtime runner holding a parsed MSSY v1 table, fast lookup maps, reusable scratch,
/// and a single-entry cache keyed by `(base_ids, tone_ids)` so repeated decodes of the
/// same clause within a single Return never re-run the neural forward pass.
pub const Runner = struct {
    gpa: Allocator,
    owned: ?[]u8 = null,
    mapped: ?storage.Mapped = null,
    table: Table,
    base_map: std.StringHashMapUnmanaged(u16) = .empty,
    cp_to_id: std.AutoHashMapUnmanaged(u32, u16) = .empty,
    scratch: *Scratch,
    use_i8mm: bool,

    // Single-entry cache for the most recent clause pass.
    cache_len: usize = 0,
    cache_bids: [max_seq_lim]u16 = undefined,
    cache_tids: [max_seq_lim]u8 = undefined,
    cache_pos: [max_seq_lim]Pos = undefined,
    cache_entries: std.ArrayListUnmanaged(Entry) = .empty,
    passes: u64 = 0,
    cache_hits: u64 = 0,

    pub fn load(gpa: Allocator, io: std.Io, path: []const u8, use_map: bool) !*Runner {
        if (use_map) {
            if (storage.mapBytes(io, path)) |m| {
                const table = Table.parse(m) catch |err| {
                    storage.unmap(m);
                    return err;
                };
                const r = createFromTable(gpa, table, null, m) catch |err| {
                    storage.unmap(m);
                    return err;
                };
                return r;
            }
        }
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
        const table = Table.parse(bytes) catch |err| {
            gpa.free(bytes);
            return err;
        };
        return createFromTable(gpa, table, bytes, null) catch |err| {
            gpa.free(bytes);
            return err;
        };
    }

    pub fn createOwned(gpa: Allocator, bytes: []u8) !*Runner {
        const table = try Table.parse(bytes);
        return createFromTable(gpa, table, bytes, null);
    }

    fn createFromTable(gpa: Allocator, table: Table, owned: ?[]u8, mapped: ?storage.Mapped) !*Runner {
        const scr = try gpa.create(Scratch);
        errdefer gpa.destroy(scr);
        const self = try gpa.create(Runner);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .owned = owned,
            .mapped = mapped,
            .table = table,
            .scratch = scr,
            .use_i8mm = runtimeHasI8mm(),
        };
        errdefer {
            self.base_map.deinit(gpa);
            self.cp_to_id.deinit(gpa);
        }
        try self.base_map.ensureTotalCapacity(gpa, @intCast(table.v_syl));
        var bp: usize = table.off_base_keys;
        for (0..table.v_syl) |id| {
            const slen: usize = table.bytes[bp];
            bp += 1;
            const s = table.bytes[bp .. bp + slen];
            bp += slen;
            if (id > 0 and slen > 0) {
                self.base_map.putAssumeCapacity(s, @intCast(id));
            }
        }
        try self.cp_to_id.ensureTotalCapacity(gpa, @intCast(table.v_char));
        for (2..table.v_char) |id| {
            const cp = table.charCp(@intCast(id));
            if (cp != 0) self.cp_to_id.putAssumeCapacity(cp, @intCast(id));
        }
        return self;
    }

    pub fn destroy(self: *Runner) void {
        self.cache_entries.deinit(self.gpa);
        self.base_map.deinit(self.gpa);
        self.cp_to_id.deinit(self.gpa);
        self.gpa.destroy(self.scratch);
        if (self.owned) |b| self.gpa.free(b);
        if (self.mapped) |m| storage.unmap(m);
        self.gpa.destroy(self);
    }

    pub fn baseId(self: *const Runner, keys: []const u8) u16 {
        return self.base_map.get(keys) orelse 0;
    }

    pub fn isExactAllowed(self: *const Runner, base_id: u16, tone_id: u8, cp: u32) bool {
        if (base_id == 0) return false;
        const cid = self.cp_to_id.get(cp) orelse return false;
        const sp = self.table.allowedSpan(base_id, tone_id);
        var lo: usize = sp.start;
        var hi: usize = sp.end;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const v = self.table.allowedCidAt(mid);
            if (v == cid) return true;
            if (v < cid) lo = mid + 1 else hi = mid;
        }
        return false;
    }

    /// Evaluate a Chinese clause (`syllables`) returning per-position lexicon-masked log-probs.
    /// Returns null if `syllables.len == 0` or `syllables.len > table.max_len`.
    /// Results are backed by `self`'s internal cache and valid until the next non-cached `evalRun` call.
    pub fn evalRun(self: *Runner, syllables: []const keyboard.Syllable) !?RunResult {
        const L = syllables.len;
        if (L == 0 or L > self.table.max_len) return null;
        var bids: [max_seq_lim]u16 = undefined;
        var tids: [max_seq_lim]u8 = undefined;
        for (syllables, 0..) |s, i| {
            bids[i] = self.baseId(s.keys);
            tids[i] = toneKeyToId(s.tone);
        }
        return try self.evalIds(bids[0..L], tids[0..L]);
    }

    /// Evaluate explicit `(base_ids, tone_ids)` slices (also used by unit tests and parity checks).
    pub fn evalIds(self: *Runner, bids: []const u16, tids: []const u8) !?RunResult {
        const L = bids.len;
        if (L == 0 or L != tids.len or L > self.table.max_len) return null;
        if (self.cache_len == L and std.mem.eql(u16, self.cache_bids[0..L], bids) and std.mem.eql(u8, self.cache_tids[0..L], tids)) {
            self.cache_hits += 1;
            return .{
                .pos = self.cache_pos[0..L],
                .base_ids = self.cache_bids[0..L],
                .tone_ids = self.cache_tids[0..L],
            };
        }

        const t = &self.table;
        const scr = self.scratch;
        const d = t.d;
        const n_heads = t.n_heads;
        const hd = t.head_dim;
        const d_ff = t.d_ff;

        // 1. Embeddings: syl_emb[bid] + tone_emb[tid] + pos_emb[pos], then in_ln.
        const syl_q = t.i8Slice(t.off_syl_q, t.v_syl * d);
        const syl_s = t.f32Bytes(t.off_syl_s, t.v_syl);
        const tone_b = t.f32Bytes(t.off_tone_emb, 6 * d);
        const pos_b = t.f32Bytes(t.off_pos_emb, t.max_len * d);
        copyF32LE(scr.ln_w[0..d], t.f32Bytes(t.off_in_ln_w, d));
        copyF32LE(scr.ln_b[0..d], t.f32Bytes(t.off_in_ln_b, d));

        for (0..L) |pos_i| {
            const bid: usize = @min(@as(usize, bids[pos_i]), t.v_syl - 1);
            const tid: usize = @min(@as(usize, tids[pos_i]), 5);
            const ss = readF32LE(syl_s, bid);
            const sq = syl_q[bid * d ..][0..d];
            const toff = tid * d;
            const poff = pos_i * d;
            for (0..d) |j| {
                scr.x[pos_i][j] = @as(f32, @floatFromInt(sq[j])) * ss +
                    readF32LE(tone_b, toff + j) +
                    readF32LE(pos_b, poff + j);
            }
            layerNormInPlace(scr.x[pos_i][0..d], scr.ln_w[0..d], scr.ln_b[0..d]);
        }

        // 2. Pre-LN Transformer blocks.
        const inv_sqrt_hd: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(hd)));
        for (0..t.n_layers) |l| {
            const lo = t.layers[l];

            // h = ln1(x)
            copyF32LE(scr.ln_w[0..d], t.f32Bytes(lo.ln1_w, d));
            copyF32LE(scr.ln_b[0..d], t.f32Bytes(lo.ln1_b, d));
            for (0..L) |pos_i| {
                @memcpy(scr.h[pos_i][0..d], scr.x[pos_i][0..d]);
                layerNormInPlace(scr.h[pos_i][0..d], scr.ln_w[0..d], scr.ln_b[0..d]);
                scr.x_s[pos_i] = quantizeRow(scr.x_q[pos_i][0..d], scr.h[pos_i][0..d]);
            }

            // qkv = Linear(h)
            copyF32LE(scr.bias_qkv[0 .. 3 * d], t.f32Bytes(lo.qkv_b, 3 * d));
            gemmI8Batch(
                3 * max_d,
                max_d,
                &scr.qkv,
                t.i8Slice(lo.qkv_q, 3 * d * d),
                t.f32Bytes(lo.qkv_s, 3 * d),
                scr.bias_qkv[0 .. 3 * d],
                &scr.x_q,
                scr.x_s[0..L],
                &scr.xp,
                L,
                3 * d,
                d,
                self.use_i8mm,
            );

            // Multi-head bidirectional self-attention over all L valid positions.
            for (0..L) |qi| {
                for (0..n_heads) |hi| {
                    const q_off = hi * hd;
                    const k_off = d + hi * hd;
                    const v_off = 2 * d + hi * hd;
                    const qv = scr.qkv[qi][q_off .. q_off + hd];
                    var max_sc: f32 = -std.math.inf(f32);
                    for (0..L) |ki| {
                        const kv = scr.qkv[ki][k_off .. k_off + hd];
                        var dot: f32 = 0;
                        var j: usize = 0;
                        while (j + 8 <= hd) : (j += 8) {
                            const a8: @Vector(8, f32) = qv[j..][0..8].*;
                            const b8: @Vector(8, f32) = kv[j..][0..8].*;
                            dot += @reduce(.Add, a8 * b8);
                        }
                        while (j < hd) : (j += 1) dot += qv[j] * kv[j];
                        const sc = dot * inv_sqrt_hd;
                        scr.scores[ki] = sc;
                        if (sc > max_sc) max_sc = sc;
                    }
                    var sum_e: f32 = 0;
                    for (0..L) |ki| {
                        const e = @exp(scr.scores[ki] - max_sc);
                        scr.scores[ki] = e;
                        sum_e += e;
                    }
                    const inv_sum = 1.0 / sum_e;
                    const dst = scr.attn_out[qi][q_off .. q_off + hd];
                    @memset(dst, 0);
                    for (0..L) |ki| {
                        const w = scr.scores[ki] * inv_sum;
                        const w8: @Vector(8, f32) = @splat(w);
                        const vv = scr.qkv[ki][v_off .. v_off + hd];
                        var j: usize = 0;
                        while (j + 8 <= hd) : (j += 8) {
                            const cur: @Vector(8, f32) = dst[j..][0..8].*;
                            const v8: @Vector(8, f32) = vv[j..][0..8].*;
                            dst[j..][0..8].* = cur + w8 * v8;
                        }
                        while (j < hd) : (j += 1) dst[j] += w * vv[j];
                    }
                }
                scr.x_s[qi] = quantizeRow(scr.x_q[qi][0..d], scr.attn_out[qi][0..d]);
            }

            // h = proj(attn_out); x += h
            copyF32LE(scr.bias_d[0..d], t.f32Bytes(lo.proj_b, d));
            gemmI8Batch(
                max_d,
                max_d,
                &scr.h,
                t.i8Slice(lo.proj_q, d * d),
                t.f32Bytes(lo.proj_s, d),
                scr.bias_d[0..d],
                &scr.x_q,
                scr.x_s[0..L],
                &scr.xp,
                L,
                d,
                d,
                self.use_i8mm,
            );
            for (0..L) |pos_i| {
                for (0..d) |j| scr.x[pos_i][j] += scr.h[pos_i][j];
            }

            // h = ln2(x)
            copyF32LE(scr.ln_w[0..d], t.f32Bytes(lo.ln2_w, d));
            copyF32LE(scr.ln_b[0..d], t.f32Bytes(lo.ln2_b, d));
            for (0..L) |pos_i| {
                @memcpy(scr.h[pos_i][0..d], scr.x[pos_i][0..d]);
                layerNormInPlace(scr.h[pos_i][0..d], scr.ln_w[0..d], scr.ln_b[0..d]);
                scr.x_s[pos_i] = quantizeRow(scr.x_q[pos_i][0..d], scr.h[pos_i][0..d]);
            }

            // ff = gelu(fc1(h))
            copyF32LE(scr.bias_ff[0..d_ff], t.f32Bytes(lo.fc1_b, d_ff));
            gemmI8Batch(
                max_ff,
                max_d,
                &scr.ff,
                t.i8Slice(lo.fc1_q, d_ff * d),
                t.f32Bytes(lo.fc1_s, d_ff),
                scr.bias_ff[0..d_ff],
                &scr.x_q,
                scr.x_s[0..L],
                &scr.xp,
                L,
                d_ff,
                d,
                self.use_i8mm,
            );
            for (0..L) |pos_i| {
                geluInPlace(scr.ff[pos_i][0..d_ff]);
                scr.x_s[pos_i] = quantizeRow(scr.ff_q[pos_i][0..d_ff], scr.ff[pos_i][0..d_ff]);
            }

            // h = fc2(ff); x += h
            copyF32LE(scr.bias_d[0..d], t.f32Bytes(lo.fc2_b, d));
            gemmI8Batch(
                max_d,
                max_ff,
                &scr.h,
                t.i8Slice(lo.fc2_q, d * d_ff),
                t.f32Bytes(lo.fc2_s, d),
                scr.bias_d[0..d],
                &scr.ff_q,
                scr.x_s[0..L],
                &scr.xp,
                L,
                d,
                d_ff,
                self.use_i8mm,
            );
            for (0..L) |pos_i| {
                for (0..d) |j| scr.x[pos_i][j] += scr.h[pos_i][j];
            }
        }

        // 3. Final LayerNorm + sparse lexicon-allowed head + exact log_softmax.
        copyF32LE(scr.ln_w[0..d], t.f32Bytes(t.off_out_ln_w, d));
        copyF32LE(scr.ln_b[0..d], t.f32Bytes(t.off_out_ln_b, d));
        const head_q = t.i8Slice(t.off_head_q, t.v_char * d);
        const head_s = t.f32Bytes(t.off_head_s, t.v_char);
        const head_b = t.f32Bytes(t.off_head_b, t.v_char);

        self.cache_entries.clearRetainingCapacity();
        // Pre-size entries buffer so pointers into cache_entries never reallocate during the loop.
        var total_ents: usize = 0;
        for (0..L) |pos_i| {
            const bid = bids[pos_i];
            if (bid == 0 or bid >= t.v_syl) continue;
            const tid = @min(tids[pos_i], 5);
            const sp = t.allowedSpan(bid, tid);
            total_ents += sp.end - sp.start;
        }
        try self.cache_entries.ensureTotalCapacity(self.gpa, total_ents);

        for (0..L) |pos_i| {
            layerNormInPlace(scr.x[pos_i][0..d], scr.ln_w[0..d], scr.ln_b[0..d]);
            const xs = quantizeRow(scr.x_q[pos_i][0..d], scr.x[pos_i][0..d]);

            const bid = bids[pos_i];
            const tid = @min(tids[pos_i], 5);
            if (bid == 0 or bid >= t.v_syl) {
                self.cache_pos[pos_i] = .{ .floor_lp = 0.0, .entries = &.{} };
                continue;
            }
            const sp = t.allowedSpan(bid, tid);
            const cnt = sp.end - sp.start;
            if (cnt == 0) {
                self.cache_pos[pos_i] = .{ .floor_lp = 0.0, .entries = &.{} };
                continue;
            }
            const start_idx = self.cache_entries.items.len;
            var max_logit: f32 = -std.math.inf(f32);
            for (sp.start..sp.end) |idx| {
                const cid = t.allowedCidAt(idx);
                const wrow = head_q.ptr + @as(usize, cid) * d;
                const dot = dotI8Row(wrow, &scr.x_q[pos_i], d);
                const logit = @as(f32, @floatFromInt(dot)) * (readF32LE(head_s, cid) * xs) + readF32LE(head_b, cid);
                if (logit > max_logit) max_logit = logit;
                self.cache_entries.appendAssumeCapacity(.{ .cp = t.charCp(cid), .lp = logit });
            }
            const slice = self.cache_entries.items[start_idx .. start_idx + cnt];
            var sum_exp: f64 = 0;
            for (slice) |e| sum_exp += @exp(@as(f64, e.lp - max_logit));
            const lse: f32 = max_logit + @as(f32, @floatCast(@log(sum_exp)));
            for (slice) |*e| {
                const lp = e.lp - lse;
                e.lp = if (lp < floor_logp) floor_logp else lp;
            }
            std.mem.sort(Entry, slice, {}, struct {
                fn lt(_: void, a: Entry, b: Entry) bool {
                    return a.lp > b.lp;
                }
            }.lt);
            self.cache_pos[pos_i] = .{ .floor_lp = floor_logp, .entries = slice };
        }

        self.cache_len = L;
        @memcpy(self.cache_bids[0..L], bids);
        @memcpy(self.cache_tids[0..L], tids);
        self.passes += 1;
        return .{
            .pos = self.cache_pos[0..L],
            .base_ids = self.cache_bids[0..L],
            .tone_ids = self.cache_tids[0..L],
        };
    }

    /// Deep-copy a RunResult into `arena` (used when multiple runs in one commit must stay live simultaneously).
    pub fn dupeResult(arena: Allocator, res: RunResult) !RunResult {
        const pos = try arena.alloc(Pos, res.pos.len);
        for (res.pos, pos) |p, *dst| {
            dst.* = .{ .floor_lp = p.floor_lp, .entries = try arena.dupe(Entry, p.entries) };
        }
        return .{
            .pos = pos,
            .base_ids = try arena.dupe(u16, res.base_ids),
            .tone_ids = try arena.dupe(u8, res.tone_ids),
        };
    }
};

// ---------------- Unit tests ----------------

/// Helper for Session integration tests: builds a valid synthetic MSSY v1 model with custom base keys, char codepoints, and max_len.
pub fn buildTestModelForSession(gpa: Allocator, bases: []const []const u8, cps: []const u32, max_len: u32) ![]u8 {
    var prng = std.Random.DefaultPrng.init(102);
    const rnd = prng.random();
    const v_syl: u32 = @intCast(bases.len);
    const v_char: u32 = @intCast(cps.len);
    const d: u32 = 16;
    const n_layers: u32 = 1;
    const n_heads: u32 = 2;
    const d_ff: u32 = 32;

    var payload: std.ArrayList(u8) = .empty;
    errdefer payload.deinit(gpa);
    for (bases) |s| {
        try payload.append(gpa, @intCast(s.len));
        try payload.appendSlice(gpa, s);
    }
    while (payload.items.len % 4 != 0) try payload.append(gpa, 0);
    const base_keys_bytes: u32 = @intCast(payload.items.len);

    for (cps) |cp| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, cp, .little);
        try payload.appendSlice(gpa, &b4);
    }
    var cids: std.ArrayList(u16) = .empty;
    defer cids.deinit(gpa);
    for (0..v_syl * 6) |key| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, @intCast(cids.items.len), .little);
        try payload.appendSlice(gpa, &b4);
        if (key >= 6) {
            for (2..v_char) |cid| try cids.append(gpa, @intCast(cid));
        }
    }
    var b4e: [4]u8 = undefined;
    std.mem.writeInt(u32, &b4e, @intCast(cids.items.len), .little);
    try payload.appendSlice(gpa, &b4e);
    for (cids.items) |cid| {
        var b2: [2]u8 = undefined;
        std.mem.writeInt(u16, &b2, cid, .little);
        try payload.appendSlice(gpa, &b2);
    }
    while (payload.items.len % 4 != 0) try payload.append(gpa, 0);
    const n_allowed: u32 = @intCast(cids.items.len);

    const addF32 = struct {
        fn f(al: *std.ArrayList(u8), alloc: Allocator, v: f32) !void {
            var b4: [4]u8 = undefined;
            std.mem.writeInt(u32, &b4, @bitCast(v), .little);
            try al.appendSlice(alloc, &b4);
        }
    }.f;
    const addRandF32 = struct {
        fn f(al: *std.ArrayList(u8), alloc: Allocator, r: std.Random, n: usize, scale: f32, offset: f32) !void {
            for (0..n) |_| try addF32(al, alloc, (r.float(f32) * 2.0 - 1.0) * scale + offset);
        }
    }.f;
    const addRandQMat = struct {
        fn f(al: *std.ArrayList(u8), alloc: Allocator, r: std.Random, m: usize, k: usize) !void {
            for (0..m * k) |_| try al.append(alloc, @bitCast(@as(i8, @intCast(r.intRangeAtMost(i32, -80, 80)))));
            for (0..m) |_| try addF32(al, alloc, 0.002);
        }
    }.f;

    try addRandQMat(&payload, gpa, rnd, v_syl, d);
    try addRandF32(&payload, gpa, rnd, 6 * d, 0.1, 0.0);
    try addRandF32(&payload, gpa, rnd, max_len * d, 0.1, 0.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 1.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 0.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 1.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 0.0);
    try addRandQMat(&payload, gpa, rnd, 3 * d, d);
    try addRandF32(&payload, gpa, rnd, 3 * d, 0.05, 0.0);
    try addRandQMat(&payload, gpa, rnd, d, d);
    try addRandF32(&payload, gpa, rnd, d, 0.05, 0.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 1.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 0.0);
    try addRandQMat(&payload, gpa, rnd, d_ff, d);
    try addRandF32(&payload, gpa, rnd, d_ff, 0.05, 0.0);
    try addRandQMat(&payload, gpa, rnd, d, d_ff);
    try addRandF32(&payload, gpa, rnd, d, 0.05, 0.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 1.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 0.0);
    try addRandQMat(&payload, gpa, rnd, v_char, d);
    try addRandF32(&payload, gpa, rnd, v_char, 0.2, 0.0);

    const crc = std.hash.Crc32.hash(payload.items);
    const out = try gpa.alloc(u8, header_len + payload.items.len);
    @memcpy(out[0..4], "MSSY");
    const hdr = [_]u32{ 1, v_syl, v_char, d, n_layers, n_heads, d_ff, max_len, n_allowed, base_keys_bytes, crc };
    for (hdr, 0..) |v, i| std.mem.writeInt(u32, out[4 + i * 4 ..][0..4], v, .little);
    @memcpy(out[header_len..], payload.items);
    payload.deinit(gpa);
    return out;
}

fn buildSyntheticMssy(gpa: Allocator, seed: u64) ![]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const v_syl: u32 = 4; // 0=unk, 1="5", 2="1u", 3="ji"
    const v_char: u32 = 6; // 0=pad, 1=unk, 2..5=一,丁,七,万
    const d: u32 = 16;
    const n_layers: u32 = 1;
    const n_heads: u32 = 2;
    const d_ff: u32 = 32;
    const max_len: u32 = 8;

    var payload: std.ArrayList(u8) = .empty;
    errdefer payload.deinit(gpa);

    // 1. base_keys: "", "5", "1u", "ji"
    const bases = [_][]const u8{ "", "5", "1u", "ji" };
    for (bases) |s| {
        try payload.append(gpa, @intCast(s.len));
        try payload.appendSlice(gpa, s);
    }
    while (payload.items.len % 4 != 0) try payload.append(gpa, 0);
    const base_keys_bytes: u32 = @intCast(payload.items.len);

    // 2. char_cps
    const cps = [_]u32{ 0, 0, 0x4E00, 0x4E01, 0x4E03, 0x4E07 };
    for (cps) |cp| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, cp, .little);
        try payload.appendSlice(gpa, &b4);
    }

    // 3. allowed_off + allowed_cids: bid=1..3, all tones allow cids 2..5
    var cids: std.ArrayList(u16) = .empty;
    defer cids.deinit(gpa);
    for (0..v_syl * 6) |key| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, @intCast(cids.items.len), .little);
        try payload.appendSlice(gpa, &b4);
        if (key >= 6) {
            try cids.appendSlice(gpa, &.{ 2, 3, 4, 5 });
        }
    }
    var b4_end: [4]u8 = undefined;
    std.mem.writeInt(u32, &b4_end, @intCast(cids.items.len), .little);
    try payload.appendSlice(gpa, &b4_end);
    for (cids.items) |cid| {
        var b2: [2]u8 = undefined;
        std.mem.writeInt(u16, &b2, cid, .little);
        try payload.appendSlice(gpa, &b2);
    }
    while (payload.items.len % 4 != 0) try payload.append(gpa, 0);
    const n_allowed: u32 = @intCast(cids.items.len);

    const addF32 = struct {
        fn f(al: *std.ArrayList(u8), alloc: Allocator, v: f32) !void {
            var b4: [4]u8 = undefined;
            std.mem.writeInt(u32, &b4, @bitCast(v), .little);
            try al.appendSlice(alloc, &b4);
        }
    }.f;
    const addRandF32 = struct {
        fn f(al: *std.ArrayList(u8), alloc: Allocator, r: std.Random, n: usize, scale: f32, offset: f32) !void {
            for (0..n) |_| {
                const v: f32 = (r.float(f32) * 2.0 - 1.0) * scale + offset;
                try addF32(al, alloc, v);
            }
        }
    }.f;
    const addRandQMat = struct {
        fn f(al: *std.ArrayList(u8), alloc: Allocator, r: std.Random, m: usize, k: usize) !void {
            for (0..m * k) |_| {
                const q: i8 = @intCast(r.intRangeAtMost(i32, -80, 80));
                try al.append(alloc, @bitCast(q));
            }
            for (0..m) |_| try addF32(al, alloc, 0.002);
        }
    }.f;

    // Embeddings + in_ln
    try addRandQMat(&payload, gpa, rnd, v_syl, d);
    try addRandF32(&payload, gpa, rnd, 6 * d, 0.1, 0.0);
    try addRandF32(&payload, gpa, rnd, max_len * d, 0.1, 0.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 1.0); // ln w = 1
    try addRandF32(&payload, gpa, rnd, d, 0.0, 0.0); // ln b = 0

    // Layer 0
    try addRandF32(&payload, gpa, rnd, d, 0.0, 1.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 0.0);
    try addRandQMat(&payload, gpa, rnd, 3 * d, d);
    try addRandF32(&payload, gpa, rnd, 3 * d, 0.05, 0.0);
    try addRandQMat(&payload, gpa, rnd, d, d);
    try addRandF32(&payload, gpa, rnd, d, 0.05, 0.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 1.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 0.0);
    try addRandQMat(&payload, gpa, rnd, d_ff, d);
    try addRandF32(&payload, gpa, rnd, d_ff, 0.05, 0.0);
    try addRandQMat(&payload, gpa, rnd, d, d_ff);
    try addRandF32(&payload, gpa, rnd, d, 0.05, 0.0);

    // out_ln + head
    try addRandF32(&payload, gpa, rnd, d, 0.0, 1.0);
    try addRandF32(&payload, gpa, rnd, d, 0.0, 0.0);
    try addRandQMat(&payload, gpa, rnd, v_char, d);
    try addRandF32(&payload, gpa, rnd, v_char, 0.2, 0.0);

    const crc = std.hash.Crc32.hash(payload.items);
    const out = try gpa.alloc(u8, header_len + payload.items.len);
    @memcpy(out[0..4], "MSSY");
    const hdr = [_]u32{ 1, v_syl, v_char, d, n_layers, n_heads, d_ff, max_len, n_allowed, base_keys_bytes, crc };
    for (hdr, 0..) |v, i| std.mem.writeInt(u32, out[4 + i * 4 ..][0..4], v, .little);
    @memcpy(out[header_len..], payload.items);
    payload.deinit(gpa);
    return out;
}

test "MSSY v1 parser validates header, CRC, bounds, and rejects corruption" {
    const gpa = std.testing.allocator;
    const valid = try buildSyntheticMssy(gpa, 42);
    defer gpa.free(valid);

    const t = try Table.parse(valid);
    try std.testing.expectEqual(@as(usize, 4), t.v_syl);
    try std.testing.expectEqual(@as(usize, 6), t.v_char);
    try std.testing.expectEqual(@as(usize, 16), t.d);

    // Bad magic
    const bad_magic = try gpa.dupe(u8, valid);
    defer gpa.free(bad_magic);
    bad_magic[0] = 'X';
    try std.testing.expectError(error.BadSylEncModel, Table.parse(bad_magic));

    // Wrong version
    const bad_ver = try gpa.dupe(u8, valid);
    defer gpa.free(bad_ver);
    std.mem.writeInt(u32, bad_ver[4..8], 2, .little);
    try std.testing.expectError(error.BadSylEncModel, Table.parse(bad_ver));

    // Truncated
    try std.testing.expectError(error.BadSylEncModel, Table.parse(valid[0 .. valid.len - 4]));

    // Single bit flip caught by CRC32
    const flipped = try gpa.dupe(u8, valid);
    defer gpa.free(flipped);
    flipped[header_len + 17] ^= 0x01;
    try std.testing.expectError(error.BadSylEncModel, Table.parse(flipped));
}

test "MSSY v1 forward pass produces normalized log-probs, handles unk/long, and hits cache" {
    const gpa = std.testing.allocator;
    const bytes = try buildSyntheticMssy(gpa, 123);
    const runner = try Runner.createOwned(gpa, bytes);
    defer runner.destroy();

    try std.testing.expectEqual(@as(u16, 1), runner.baseId("5"));
    try std.testing.expectEqual(@as(u16, 0), runner.baseId("???"));
    try std.testing.expect(runner.isExactAllowed(1, 0, 0x4E00));
    try std.testing.expect(!runner.isExactAllowed(0, 0, 0x4E00));
    try std.testing.expect(!runner.isExactAllowed(1, 0, 0x9999));

    const syls = [_]keyboard.Syllable{
        .{ .keys = "5", .tone = null },
        .{ .keys = "???", .tone = '3' }, // invalid syllable -> neutral 0.0
        .{ .keys = "1u", .tone = ' ' },
    };
    const r1 = (try runner.evalRun(&syls)).?;
    try std.testing.expectEqual(@as(usize, 3), r1.pos.len);
    try std.testing.expectEqual(@as(u64, 1), runner.passes);
    // Valid positions sum to prob ~1.0 and are sorted descending.
    for ([_]usize{ 0, 2 }) |p| {
        try std.testing.expectEqual(@as(usize, 4), r1.pos[p].entries.len);
        var psum: f64 = 0;
        for (r1.pos[p].entries, 0..) |e, k| {
            psum += @exp(@as(f64, e.lp));
            if (k > 0) try std.testing.expect(r1.pos[p].entries[k - 1].lp >= e.lp);
        }
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), psum, 1e-4);
    }
    // Invalid syllable position is neutral (floor_lp = 0, entries = empty).
    try std.testing.expectEqual(@as(f32, 0.0), r1.pos[1].floor_lp);
    try std.testing.expectEqual(@as(usize, 0), r1.pos[1].entries.len);

    // Repeat call hits 1-entry cache without running another pass.
    const r2 = (try runner.evalRun(&syls)).?;
    try std.testing.expectEqual(@as(u64, 1), runner.passes);
    try std.testing.expectEqual(@as(u64, 1), runner.cache_hits);
    try std.testing.expectEqual(r1.pos[0].entries[0].cp, r2.pos[0].entries[0].cp);

    // Sequence longer than max_len (8) returns null cleanly.
    var long_syls: [9]keyboard.Syllable = undefined;
    for (&long_syls) |*s| s.* = .{ .keys = "5", .tone = null };
    try std.testing.expect((try runner.evalRun(&long_syls)) == null);
}

test "MSSY v1 forward pass matches exact analytical reference (zero-block identity)" {
    // Construct a deterministic 1-layer MSSY with zero Transformer weights (so out = out_ln(in_ln(syl+tone+pos)))
    // and known head weights/biases, verifying exact numerical output against closed-form log_softmax.
    const gpa = std.testing.allocator;
    const v_syl: u32 = 2; // 0=unk, 1="5"
    const v_char: u32 = 4; // 0, 1, 2=一, 3=丁
    const d: u32 = 16;
    const n_layers: u32 = 1;
    const n_heads: u32 = 2;
    const d_ff: u32 = 16;
    const max_len: u32 = 4;

    var payload: std.ArrayList(u8) = .empty;
    errdefer payload.deinit(gpa);
    // base_keys: "", "5"
    try payload.appendSlice(gpa, &.{ 0, 1, '5', 0 });
    const base_keys_bytes: u32 = 4;
    // char_cps
    for ([_]u32{ 0, 0, 0x4E00, 0x4E01 }) |cp| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, cp, .little);
        try payload.appendSlice(gpa, &b4);
    }
    // allowed_off: bid=1 all tones -> {2, 3}
    var cur: u32 = 0;
    for (0..v_syl * 6) |key| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, cur, .little);
        try payload.appendSlice(gpa, &b4);
        if (key >= 6) cur += 2;
    }
    var b4e: [4]u8 = undefined;
    std.mem.writeInt(u32, &b4e, cur, .little);
    try payload.appendSlice(gpa, &b4e);
    for (0..6) |_| {
        var b2a: [2]u8 = undefined;
        var b2b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b2a, 2, .little);
        std.mem.writeInt(u16, &b2b, 3, .little);
        try payload.appendSlice(gpa, &b2a);
        try payload.appendSlice(gpa, &b2b);
    }
    const n_allowed: u32 = cur;

    const addF32 = struct {
        fn f(al: *std.ArrayList(u8), alloc: Allocator, v: f32) !void {
            var b4: [4]u8 = undefined;
            std.mem.writeInt(u32, &b4, @bitCast(v), .little);
            try al.appendSlice(alloc, &b4);
        }
    }.f;
    const addZeros = struct {
        fn f(al: *std.ArrayList(u8), alloc: Allocator, n: usize) !void {
            try al.appendNTimes(alloc, 0, n);
        }
    }.f;

    // syl_emb: row 0 zeros, row 1 = [127, -127, 127, -127, ...] scale=1/127 -> [+1, -1, ...]
    try addZeros(&payload, gpa, d);
    for (0..d) |j| try payload.append(gpa, @bitCast(@as(i8, if (j % 2 == 0) 127 else -127)));
    try addF32(&payload, gpa, 1.0);
    try addF32(&payload, gpa, 1.0 / 127.0);
    // tone_emb, pos_emb = 0
    try addZeros(&payload, gpa, 6 * d * 4 + max_len * d * 4);
    // in_ln w=1, b=0
    for (0..d) |_| try addF32(&payload, gpa, 1.0);
    try addZeros(&payload, gpa, d * 4);
    // Layer 0: all weights & biases 0 -> residual leaves x unchanged!
    for (0..d) |_| try addF32(&payload, gpa, 1.0);
    try addZeros(&payload, gpa, d * 4);
    try addZeros(&payload, gpa, 3 * d * d + 3 * d * 8); // qkv q,s,b
    try addZeros(&payload, gpa, d * d + d * 8); // proj q,s,b
    for (0..d) |_| try addF32(&payload, gpa, 1.0);
    try addZeros(&payload, gpa, d * 4);
    try addZeros(&payload, gpa, d_ff * d + d_ff * 8); // fc1 q,s,b
    try addZeros(&payload, gpa, d * d_ff + d * 8); // fc2 q,s,b
    // out_ln w=1, b=0
    for (0..d) |_| try addF32(&payload, gpa, 1.0);
    try addZeros(&payload, gpa, d * 4);
    // head: rows 0..3 zero weights, biases = [0, 0, 2.0, 1.0] -> exact logits [2.0, 1.0]
    try addZeros(&payload, gpa, v_char * d);
    for (0..v_char) |_| try addF32(&payload, gpa, 1.0);
    for ([_]f32{ 0.0, 0.0, 2.0, 1.0 }) |bv| try addF32(&payload, gpa, bv);

    const crc = std.hash.Crc32.hash(payload.items);
    const out = try gpa.alloc(u8, header_len + payload.items.len);
    @memcpy(out[0..4], "MSSY");
    const hdr = [_]u32{ 1, v_syl, v_char, d, n_layers, n_heads, d_ff, max_len, n_allowed, base_keys_bytes, crc };
    for (hdr, 0..) |v, i| std.mem.writeInt(u32, out[4 + i * 4 ..][0..4], v, .little);
    @memcpy(out[header_len..], payload.items);
    payload.deinit(gpa);

    const runner = try Runner.createOwned(gpa, out);
    defer runner.destroy();
    const res = (try runner.evalIds(&.{1}, &.{0})).?;
    const expected_lp0: f32 = 2.0 - @as(f32, @floatCast(@log(@exp(@as(f64, 2.0)) + @exp(@as(f64, 1.0)))));
    const expected_lp1: f32 = 1.0 - @as(f32, @floatCast(@log(@exp(@as(f64, 2.0)) + @exp(@as(f64, 1.0)))));
    try std.testing.expectEqual(@as(u32, 0x4E00), res.pos[0].entries[0].cp);
    try std.testing.expectEqual(@as(u32, 0x4E01), res.pos[0].entries[1].cp);
    try std.testing.expectApproxEqAbs(expected_lp0, res.pos[0].entries[0].lp, 1e-5);
    try std.testing.expectApproxEqAbs(expected_lp1, res.pos[0].entries[1].lp, 1e-5);
}

test "MSSY v1 2-layer Transformer forward pass matches PyTorch Syl2Char reference values" {
    const gpa = std.testing.allocator;
    const v_syl: u32 = 4;
    const v_char: u32 = 6;
    const d: u32 = 16;
    const n_layers: u32 = 2;
    const n_heads: u32 = 2;
    const d_ff: u32 = 32;
    const max_len: u32 = 8;

    var payload: std.ArrayList(u8) = .empty;
    errdefer payload.deinit(gpa);

    const bases = [_][]const u8{ "", "5", "1u", "ji" };
    for (bases) |s| {
        try payload.append(gpa, @intCast(s.len));
        try payload.appendSlice(gpa, s);
    }
    while (payload.items.len % 4 != 0) try payload.append(gpa, 0);
    const base_keys_bytes: u32 = @intCast(payload.items.len);

    for ([_]u32{ 0, 0, 0x4E00, 0x4E01, 0x4E03, 0x4E07 }) |cp| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, cp, .little);
        try payload.appendSlice(gpa, &b4);
    }

    var cids: std.ArrayList(u16) = .empty;
    defer cids.deinit(gpa);
    for (0..v_syl * 6) |key| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, @intCast(cids.items.len), .little);
        try payload.appendSlice(gpa, &b4);
        if (key >= 6) try cids.appendSlice(gpa, &.{ 2, 3, 4, 5 });
    }
    var b4e: [4]u8 = undefined;
    std.mem.writeInt(u32, &b4e, @intCast(cids.items.len), .little);
    try payload.appendSlice(gpa, &b4e);
    for (cids.items) |cid| {
        var b2: [2]u8 = undefined;
        std.mem.writeInt(u16, &b2, cid, .little);
        try payload.appendSlice(gpa, &b2);
    }
    while (payload.items.len % 4 != 0) try payload.append(gpa, 0);
    const n_allowed: u32 = @intCast(cids.items.len);

    const H = struct {
        fn addF32(al: *std.ArrayList(u8), alloc: Allocator, v: f32) !void {
            var b4: [4]u8 = undefined;
            std.mem.writeInt(u32, &b4, @bitCast(v), .little);
            try al.appendSlice(alloc, &b4);
        }
        fn addFVec(al: *std.ArrayList(u8), alloc: Allocator, n: usize, salt: usize, scale: f32, off: f32) !void {
            for (0..n) |idx| {
                const m: i64 = @intCast((idx * 53 + salt * 97 + 11) % 201);
                const v: f32 = @as(f32, @floatFromInt(m - 100)) / 100.0 * scale + off;
                try addF32(al, alloc, v);
            }
        }
        fn qVal(idx: usize, salt: usize) i8 {
            const m: i64 = @intCast((idx * 37 + salt * 131 + 17) % 161);
            return @intCast(m - 80);
        }
        fn addQRow(al: *std.ArrayList(u8), alloc: Allocator, rows: usize, cols: usize, salt: usize, scale: f32) !void {
            for (0..rows * cols) |idx| try al.append(alloc, @bitCast(qVal(idx, salt)));
            for (0..rows) |_| try addF32(al, alloc, scale);
        }
        fn addQPacked(al: *std.ArrayList(u8), alloc: Allocator, rows: usize, cols: usize, salt: usize, scale: f32) !void {
            // Pack [M, K] into [M/2, K/8, 2, 8] matching export_mssy.py.
            for (0..rows / 2) |rb| {
                for (0..cols / 8) |cb| {
                    for (0..2) |dr| {
                        const r = rb * 2 + dr;
                        for (0..8) |dc| {
                            const c = cb * 8 + dc;
                            try al.append(alloc, @bitCast(qVal(r * cols + c, salt)));
                        }
                    }
                }
            }
            for (0..rows) |_| try addF32(al, alloc, scale);
        }
    };

    try H.addQRow(&payload, gpa, v_syl, d, 1, 0.004);
    try H.addFVec(&payload, gpa, 6 * d, 2, 0.1, 0.0);
    try H.addFVec(&payload, gpa, max_len * d, 3, 0.1, 0.0);
    try H.addFVec(&payload, gpa, d, 4, 0.1, 1.0);
    try H.addFVec(&payload, gpa, d, 5, 0.05, 0.0);

    for (0..n_layers) |l| {
        const s0 = 10 + l * 20;
        try H.addFVec(&payload, gpa, d, s0 + 0, 0.1, 1.0);
        try H.addFVec(&payload, gpa, d, s0 + 1, 0.05, 0.0);
        try H.addQPacked(&payload, gpa, 3 * d, d, s0 + 2, 0.004);
        try H.addFVec(&payload, gpa, 3 * d, s0 + 3, 0.05, 0.0);
        try H.addQPacked(&payload, gpa, d, d, s0 + 4, 0.004);
        try H.addFVec(&payload, gpa, d, s0 + 5, 0.05, 0.0);
        try H.addFVec(&payload, gpa, d, s0 + 6, 0.1, 1.0);
        try H.addFVec(&payload, gpa, d, s0 + 7, 0.05, 0.0);
        try H.addQPacked(&payload, gpa, d_ff, d, s0 + 8, 0.004);
        try H.addFVec(&payload, gpa, d_ff, s0 + 9, 0.05, 0.0);
        try H.addQPacked(&payload, gpa, d, d_ff, s0 + 10, 0.004);
        try H.addFVec(&payload, gpa, d, s0 + 11, 0.05, 0.0);
    }

    try H.addFVec(&payload, gpa, d, 90, 0.1, 1.0);
    try H.addFVec(&payload, gpa, d, 91, 0.05, 0.0);
    try H.addQRow(&payload, gpa, v_char, d, 92, 0.004);
    try H.addFVec(&payload, gpa, v_char, 93, 0.2, 0.0);

    const crc = std.hash.Crc32.hash(payload.items);
    const out = try gpa.alloc(u8, header_len + payload.items.len);
    @memcpy(out[0..4], "MSSY");
    const hdr = [_]u32{ 1, v_syl, v_char, d, n_layers, n_heads, d_ff, max_len, n_allowed, base_keys_bytes, crc };
    for (hdr, 0..) |v, i| std.mem.writeInt(u32, out[4 + i * 4 ..][0..4], v, .little);
    @memcpy(out[header_len..], payload.items);
    payload.deinit(gpa);

    const runner = try Runner.createOwned(gpa, out);
    defer runner.destroy();
    const res = (try runner.evalIds(&.{ 1, 2, 3 }, &.{ 0, 1, 4 })).?;
    // Exact PyTorch Syl2Char fp32 log_softmax reference values for cids [2, 3, 4, 5] (0x4E00, 0x4E01, 0x4E03, 0x4E07).
    const ref_cps = [_]u32{ 0x4E00, 0x4E01, 0x4E03, 0x4E07 };
    const ref_lps = [3][4]f32{
        .{ -1.977936, -3.278834, -0.362300, -2.056511 },
        .{ -0.711022, -3.522786, -3.466532, -0.802703 },
        .{ -1.813061, -0.547363, -2.220975, -1.897990 },
    };
    for (0..3) |t| {
        for (ref_cps, 0..) |cp, ci| {
            var found: ?f32 = null;
            for (res.pos[t].entries) |e| if (e.cp == cp) {
                found = e.lp;
                break;
            };
            try std.testing.expect(found != null);
            try std.testing.expectApproxEqAbs(ref_lps[t][ci], found.?, 0.03);
        }
    }
}

test "MSSY v1 missing or damaged file load returns error for clean fallback" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    // Missing path must return error rather than crash.
    const missing = Runner.load(gpa, io, "/nonexistent/path/to/missing.mssy", true);
    try std.testing.expectError(error.FileNotFound, missing);
    // Corrupted bytes fail Table.parse so caller falls back cleanly to null.
    const garbage = "MSSY\x01\x00\x00\x00corrupted_payload";
    try std.testing.expectError(error.BadSylEncModel, Table.parse(garbage));
}
