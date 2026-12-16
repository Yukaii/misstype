//! Port of tests/MisstypeCoreTests/CoreTests.swift: composition editing,
//! decoding, repair, learning, cursor selection and the Shift-tap tracker.
//!
//! Tone arguments are tone KEYS (`h.t3` = ˇ, `h.first_tone` = Swift `""`).
//! Not ported because the Zig core has no counterpart: ContextBigrams,
//! CursorReplay and CandidateDisplay (dev/UI helpers that never shipped in
//! the core; see docs/zig-port.md, "Retiring the Swift core").

const std = @import("std");
const t = std.testing;
const h = @import("harness.zig");
const keyboard = @import("../keyboard.zig");
const punctuation = @import("../punctuation.zig");
const composition_mod = @import("../composition.zig");
const session_mod = @import("../session.zig");
const user_lexicon = @import("../user_lexicon.zig");
const candidate_mod = @import("../candidate.zig");
const Dec = h.Dec;
const Range = h.Range;
const UserLexicon = user_lexicon.UserLexicon;
const expectStrings = h.expectStrings;
const expectTop = h.expectTop;

const main_rows = h.tsv(
    \\ㄋㄧˇ|你|-5
    \\ㄋㄧˇ|妳|-6
    \\ㄋㄧˇ|尼|-7
    \\ㄋㄧˇ|泥|-8
    \\ㄏㄠˇ|好|-5
    \\ㄋㄧˇ-ㄏㄠˇ|你好|-3
    \\ㄇㄚ˙|嗎|-4
    \\ㄒㄧㄝˋ-ㄒㄧㄝ˙|謝謝|-3
    \\ㄒㄩㄝˊ-ㄕㄥ|學生|-3
    \\
);

fn dec() !*Dec {
    return Dec.init(main_rows);
}

const boundary_rows = h.tsv(
    \\ㄉㄚˋ|大|-3
    \\ㄉㄚˇ|打|-6
    \\ㄉㄨㄟˋ|對|-4
    \\ㄉㄚˇ-ㄉㄨㄟˋ|打對|-12
    \\ㄉㄞˋ|代|-3
    \\ㄉㄞˋ|帶|-6
    \\ㄑㄧㄢˊ|錢|-5
    \\ㄅㄠ|苞|-4
    \\ㄅㄠ|包|-5
    \\ㄉㄞˋ-ㄑㄧㄢˊ|帶錢|-9
    \\ㄑㄧㄢˊ-ㄅㄠ|錢包|-8
    \\
);

fn approx(want: f64, got: f64) !void {
    try t.expectApproxEqAbs(want, got, 1e-9);
}

fn keysOf(c: composition_mod.Composition, a: std.mem.Allocator) ![]const []const u8 {
    // Swift `rawKeys`: Zhuyin keys as labels, Latin as "L:x".
    var out: std.ArrayList([]const u8) = .empty;
    for (c.keys()) |k| switch (k) {
        .key => |b| try out.append(a, try a.dupe(u8, &.{b})),
        .latin => |b| try out.append(a, try std.fmt.allocPrint(a, "L:{c}", .{b})),
        .literal => |i| try out.append(a, punctuation.literals[i]),
        .gap => |g| try out.append(a, if (g == .auto) "G:auto" else "G:typed"),
    };
    return out.items;
}

// MARK: - Composition

test "tone keys and space end syllables" {
    const d = try dec();
    defer d.deinit();
    const input = try d.comp("su3cl3a87");
    try expectStrings(&.{ "ㄋㄧˇ", "ㄏㄠˇ", "ㄇㄚ˙" }, try d.readings((try input.parsed(d.a())).complete));
    const spaced = try d.comp("vm,6g/ ");
    try expectStrings(&.{ "ㄒㄩㄝˊ", "ㄕㄥ" }, try d.readings((try spaced.parsed(d.a())).complete));
}

test "backspace restores pending phonetic evidence" {
    const d = try dec();
    defer d.deinit();
    var input = try d.comp("su3");
    input.backspace();
    try expectStrings(&.{ "s", "u" }, try keysOf(input, d.a()));
    try t.expectEqualStrings("ㄋㄧ", try input.pendingText(d.a()));
    try t.expectEqual(@as(usize, 0), (try input.parsed(d.a())).complete.len);
}

test "a pending syllable waits for a tone or the commit" {
    const d = try dec();
    defer d.deinit();
    const input = try d.comp("su3cl");
    try t.expectEqual(@as(usize, 1), (try d.syllables(input, false)).len);
    const finishing = try d.syllables(input, true);
    try t.expectEqual(@as(usize, 2), finishing.len);
    try expectTop(try d.decode(finishing, .{}), "你好");
}

test "composes an unlisted sentence from multiple words" {
    const d = try dec();
    defer d.deinit();
    const input = try d.comp("su3cl3a87vu,4vu,7");
    const result = try d.decode(try d.syllables(input, true), .{});
    try expectTop(result, "你好嗎謝謝");
    try t.expectEqual(@as(i32, 0), result[0].unresolved);
    try t.expect(result.len <= 16);
}

test "fuzzy repair rescues an invalid syllable without a tone" {
    const d = try dec();
    defer d.deinit();
    const input = try d.comp("du"); // ㄎㄧ has adjacent ㄋㄧ as a hypothesis
    const syllables = try d.syllables(input, true);
    const result = try d.decode(syllables, .{});
    try expectTop(result, "你");
    try t.expectEqual(@as(i32, 1), result[0].repairs);
    try expectTop(try d.decode(syllables, .{ .fuzzy = false }), "ㄎㄧ");
}

test "valid syllables remain exact" {
    const d = try dec();
    defer d.deinit();
    const result = try d.decode(try d.syllables(try d.comp("su3"), true), .{});
    try expectTop(result, "你");
    try t.expectEqual(@as(i32, 0), result[0].repairs);
}

test "unknown input is preserved" {
    const d = try dec();
    defer d.deinit();
    const result = try d.decode(try d.syllables(try d.comp("zzzz3"), true), .{});
    try expectTop(result, "ㄈㄈㄈㄈˇ");
    try t.expectEqual(@as(i32, 1), result[0].unresolved);
}

test "a space-terminated syllable leaves the tone to the engine" {
    const d = try dec();
    defer d.deinit();
    const input = try d.comp("su cl ");
    const parsed = try input.parsed(d.a());
    // Swift's parsed.complete holds tone-terminated syllables only; a space
    // is a first-tone terminator here.
    try expectStrings(&.{ "ㄋㄧ", "ㄏㄠ" }, try d.bases(parsed.complete));
    const result = try d.decodeParsed(input, .{});
    try expectTop(result, "你好");
    try t.expectEqual(@as(i32, 0), result[0].unresolved);
}

test "continuous toneless input segments without spaces" {
    const d = try dec();
    defer d.deinit();
    const input = try d.comp("sucl");
    try t.expectEqual(@as(usize, 0), (try input.parsed(d.a())).complete.len);
    const result = try d.decodeParsed(input, .{});
    try expectTop(result, "你好");
    try t.expectEqual(@as(i32, 0), result[0].unresolved);
}

test "toned input still matches exactly" {
    const d = try dec();
    defer d.deinit();
    const result = try d.decodeParsed(try d.comp("su3cl3"), .{});
    try expectTop(result, "你好");
    try t.expectEqual(@as(i32, 0), result[0].repairs);
}

test "delete-last-syllable removes one boundary chunk" {
    const d = try dec();
    defer d.deinit();
    var input = try d.comp("su3cl3");
    input.deleteLastSyllable();
    try expectStrings(&.{ "s", "u", "3" }, try keysOf(input, d.a()));
    input.deleteLastSyllable();
    try t.expect(input.isEmpty());
}

test "the CJK punctuation table" {
    const P = punctuation;
    const cases = [_]struct { []const u8, bool, ?[]const u8 }{
        .{ ",", true, "，" },
        .{ ".", true, "。" },
        .{ "/", true, "？" },
        .{ "1", true, "！" },
        .{ ";", true, "：" },
        .{ "'", false, "「" },
        .{ "'", true, "」" },
        .{ "[", false, "「" },
        .{ "]", false, "」" },
        .{ "\\", false, "、" },
        .{ "\\", true, "·" },
        .{ "-", true, "——" },
        .{ "-", false, null },
        .{ ",", false, null },
        .{ "/", false, null },
        .{ ";", false, null },
        .{ "a", false, null },
        .{ "a", true, null },
    };
    for (cases) |c| {
        const got = P.output(c[0], c[1], false);
        if (c[2]) |want| {
            try t.expect(got != null);
            try t.expectEqualStrings(want, got.?);
        } else try t.expect(got == null);
    }
    // Ctrl alone reaches the marks whose plain keys are Zhuyin (macOS
    // Zhuyin parity); Ctrl+Shift equals Shift.
    const ctrl_cases = [_]struct { []const u8, bool, ?[]const u8 }{
        .{ ",", false, "，" },
        .{ ".", false, "。" },
        .{ "/", false, "？" },
        .{ ";", false, "；" },
        .{ ",", true, "，" },
        .{ ";", true, "：" },
        .{ "1", true, "！" },
        .{ "'", true, "」" },
        // Ctrl must not hijack anything else: letters, digits, and Ctrl+[
        // (Escape in terminals) stay with the app.
        .{ "a", false, null },
        .{ "1", false, null },
        .{ "[", false, null },
        .{ "'", false, null },
        .{ "\\", false, null },
    };
    for (ctrl_cases) |c| {
        const got = P.output(c[0], c[1], true);
        if (c[2]) |want| {
            try t.expect(got != null);
            try t.expectEqualStrings(want, got.?);
        } else try t.expect(got == null);
    }
    try t.expect(P.smartQuote("'", false, true, &.{}) == null);
    try t.expectEqualStrings("『", P.smartQuote("'", true, true, &.{}).?);
}

test "the full-width Shift layer" {
    // 大千 Shift layer: digit row + = [ ] ` (selection moved off Shift+digit).
    const expected = [_][2][]const u8{
        .{ "1", "！" },
        .{ "2", "＠" },
        .{ "3", "＃" },
        .{ "4", "＄" },
        .{ "5", "％" },
        .{ "6", "︿" },
        .{ "7", "＆" },
        .{ "8", "＊" },
        .{ "9", "（" },
        .{ "0", "）" },
        .{ "=", "＋" },
        .{ "[", "｛" },
        .{ "]", "｝" },
        .{ "`", "～" },
    };
    for (expected) |e| {
        try t.expectEqualStrings(e[1], punctuation.output(e[0], true, false).?);
        try t.expect(punctuation.isLiteral(e[1]));
    }
    // Unshifted digits stay Zhuyin; unshifted ` stays the latin toggle.
    for ([_][]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "`" }) |label| {
        try t.expect(punctuation.output(label, false, false) == null);
    }
    const d = try dec();
    defer d.deinit();
    var input = try d.comp("su3");
    try t.expect(try input.appendLiteral(d.a(), "（"));
}

test "selection keys" {
    const a = t.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const S = session_mod;
    const keys = "asdfghjkl;";
    // One page of 8: `a`..`k`; `l` and `q` select nothing.
    try t.expectEqual(@as(?usize, 0), try S.selectionSlot(arena.allocator(), "a", keys, 8));
    try t.expectEqual(@as(?usize, 7), try S.selectionSlot(arena.allocator(), "k", keys, 8));
    try t.expectEqual(@as(?usize, null), try S.selectionSlot(arena.allocator(), "l", keys, 8));
    try t.expectEqual(@as(?usize, null), try S.selectionSlot(arena.allocator(), "q", keys, 8));
    try expectStrings(&.{ "a", "s", "d", "f", "g", "h", "j", "k" }, try S.selectionLabels(arena.allocator(), keys, 8));
    try t.expectEqualStrings("asdf", try S.sanitizeKeys(arena.allocator(), "ASdd f!", 8));
    try t.expectEqualStrings("asdfghjk", try S.sanitizeKeys(arena.allocator(), "   ", 8));
    try t.expectEqualStrings("12345678", try S.sanitizeKeys(arena.allocator(), "12345678", 8));
}

test "erase removes a whole converted syllable" {
    // Completed characters go one char per press; mid-syllable pending still
    // deletes one key (see next test).
    const d = try dec();
    defer d.deinit();
    var input = try d.comp("su3cl3");
    input.erase();
    try expectStrings(&.{ "s", "u", "3" }, try keysOf(input, d.a()));
    try expectStrings(&.{"ㄋㄧˇ"}, try d.readings((try input.parsed(d.a())).complete));
}

test "erase removes one key while pending" {
    const d = try dec();
    defer d.deinit();
    var input = try d.comp("su3cl");
    input.erase();
    try expectStrings(&.{ "s", "u", "3", "c" }, try keysOf(input, d.a()));
    try expectStrings(&.{"ㄋㄧˇ"}, try d.readings((try input.parsed(d.a())).complete));
}

test "delete-last-syllable on an incomplete tail" {
    const d = try dec();
    defer d.deinit();
    var input = try d.comp("su3cl");
    input.deleteLastSyllable();
    try expectStrings(&.{ "s", "u", "3" }, try keysOf(input, d.a()));
}

// MARK: - Repair

test "a fused toneless run repairs its tone onto the trailing piece" {
    // "sucl" fused by one mid-sentence ˇ must still read 你好.
    const d = try dec();
    defer d.deinit();
    const result = try d.decodeComplete(&.{d.syl("sucl", h.t3)}, .{});
    try expectTop(result, "你好");
    try t.expectEqual(@as(i32, 0), result[0].unresolved);
}

test "a valid tone-closed syllable also admits an exact two-syllable word" {
    const rows = h.tsv(
        \\ㄦˋ|二|-7
        \\ㄕˊ|十|-6
        \\ㄨˇ|五|-7
        \\ㄕㄨˇ|屬|-8
        \\ㄕㄨ|書|-6
        \\ㄕˊ-ㄨˇ|十五|-9
        \\ㄦˋ-ㄕˊ-ㄨˇ|二十五|-11
        \\
    );
    const d = try Dec.init(rows);
    defer d.deinit();
    const partial = try d.comp("-4gj3");
    d.lex.split_valid_tone_runs = false;
    try expectTop(try d.decodeParsed(partial, .{}), "二屬");
    d.lex.split_valid_tone_runs = true;
    const result = try d.decodeParsed(partial, .{ .fuzzy = false, .tone_tolerance = false });
    try expectTop(result, "二十五");
    try t.expectEqual(@as(i32, 0), result[0].repairs);
    try t.expectEqual(@as(i32, 0), result[0].unresolved);
    try t.expectEqual(@as(usize, 3), result[0].syllables.len);
    try t.expectEqual(@as(?u8, null), result[0].syllables[1].tone);
    try t.expectEqual(@as(?u8, '3'), result[0].syllables[2].tone);
    // The atomic interpretation remains viable, and a normal first-tone
    // 書 is not turned into 十五 by borrowing the latter's third tone.
    try t.expect(h.containsText(result, "二屬"));
    try expectTop(try d.decodeParsed(try d.comp("gj "), .{}), "書");
    try expectTop(try d.decodeParsed(try d.comp("-4g6j3"), .{}), "二十五");
    try expectTop(try d.decodeParsed(try d.comp("-gj"), .{}), "二十五");

    const session = try h.Harness.init(rows);
    defer session.deinit();
    try session.typed("-4gj3");
    try t.expectEqualStrings("二十五", try session.preedit());
    try t.expectEqualStrings("二十五", (try session.enter()).commit.?);
}

test "a valid tone-run split needs a word with the supplied tail tone" {
    const d = try Dec.init(h.tsv(
        \\ㄕˊ|十|-6
        \\ㄨ|屋|-7
        \\ㄨˇ|五|-7
        \\ㄕㄨˇ|屬|-8
        \\ㄕˊ-ㄨ|十屋|-1
        \\
    ));
    defer d.deinit();
    const result = try d.decodeParsed(try d.comp("gj3"), .{});
    try expectTop(result, "屬");
    for (result) |candidate| try t.expectEqual(@as(usize, 1), candidate.syllables.len);
}

test "experimental repair gate ignores a ranking change when a clean path survives" {
    const d = try Dec.init(h.tsv(
        \\ㄑㄩˇ-ㄒㄧㄠ|取消|-10.632564
        \\ㄑㄩˋ|去|-6.440786
        \\ㄒㄧˇ-ㄗㄠˇ|洗澡|-11.593555
        \\ㄒㄧㄢ|先|-7.279246
        \\ㄒㄧㄢ-ㄑㄩˋ|先去|-12.546213
        \\ㄒㄧㄤˇ|想|-6.726167
        \\ㄨㄛˇ|我|-5.110316
        \\ㄨㄛˇ-ㄒㄧㄤˇ-ㄑㄩˋ|我想去|-13.896140
        \\
    ));
    defer d.deinit();
    const input = try d.comp("jivu0fmvuyl");
    d.lex.word_penalty = 0.5;
    try expectTop(try d.decodeParsed(input, .{}), "我先去洗澡");
    d.lex.word_penalty = 0.75;
    try expectTop(try d.decodeParsed(input, .{}), "我先取消");
    d.lex.repair_requires_no_clean = true;
    const result = try d.decodeParsed(input, .{});
    // This isolates search expansion; it does not fix the remaining score
    // preference for 想 over 先. The exact reading remains selectable.
    try expectTop(result, "我想去洗澡");
    try t.expect(h.containsText(result, "我先去洗澡"));
    try t.expect(!h.containsText(result, "我先取消"));
    try t.expectEqualStrings("jivu0fmvuyl", (try input.parsed(d.a())).pending);
}

test "experimental repair gate still rescues input with no clean candidate" {
    const d = try dec();
    defer d.deinit();
    d.lex.repair_requires_no_clean = true;
    const result = try d.decodeParsed(try d.comp("scl"), .{});
    try expectTop(result, "你好");
    try t.expect(result[0].repairs > 0);
}

test "a wrong tone still resolves with a repair penalty" {
    // su4 is ㄋㄧˋ, but the fixture lexicon only knows 你 (ㄋㄧˇ): the tone
    // mismatch must stay viable instead of falling back to raw.
    const d = try dec();
    defer d.deinit();
    const result = try d.decodeComplete(&.{d.syl("su", h.t4)}, .{});
    try expectTop(result, "你");
    try t.expectEqual(@as(i32, 1), result[0].repairs);
}

test "a late tone attaches to the last boundary" {
    const d = try dec();
    defer d.deinit();
    var input = try d.comp("su cl ");
    try t.expect(try input.retoneLast(d.a(), '3'));
    try expectStrings(&.{ "ㄋㄧ", "ㄏㄠˇ" }, try d.readings((try input.parsed(d.a())).complete));
    var corrected = try d.comp("su3");
    try t.expect(try corrected.retoneLast(d.a(), '4'));
    try expectStrings(&.{"ㄋㄧˋ"}, try d.readings((try corrected.parsed(d.a())).complete));
    var empty: composition_mod.Composition = .{};
    try t.expect(!(try empty.retoneLast(d.a(), '3')));
}

test "transposed keys repair to a valid reading" {
    // "us3" is ㄧㄋˇ (invalid); swapping back gives 你 (ㄋㄧˇ).
    const d = try dec();
    defer d.deinit();
    const result = try d.decodeComplete(&.{d.syl("us", h.t3)}, .{});
    try expectTop(result, "你");
    try t.expectEqual(@as(i32, 1), result[0].repairs);
}

const slot_rows = h.tsv(
    \\ㄈㄤ|方|-6.372478
    \\ㄅㄧㄢˋ|便|-7.765845
    \\ㄅㄢˋ|半|-8.107199
    \\ㄧ|一|-4.670826
    \\ㄈㄤ-ㄅㄧㄢˋ|方便|-9.858953
    \\ㄧ-ㄅㄢˋ|一半|-10.181407
    \\
);

test "a slot-order slip beats a clean split inside a word" {
    // 方便 with ㄅㄧㄢˋ typed ㄧㄅㄢˋ (z; u104): the keys also split cleanly as
    // ㄧ|ㄅㄢˋ, which used to hide the repair (方一半).
    const d = try Dec.init(slot_rows);
    defer d.deinit();
    const result = try d.decodeComplete(&.{ d.syl("z;", h.first_tone), d.syl("u10", h.t4) }, .{});
    try expectTop(result, "方便");
    try t.expectEqual(@as(i32, 1), result[0].repairs);
}

test "slot-order repair keeps a genuine split" {
    // The same keys alone are a real toneless 一 + 半ˋ: no word pulls toward
    // 便, so the clean split must win.
    const d = try Dec.init(slot_rows);
    defer d.deinit();
    const result = try d.decodeComplete(&.{d.syl("u10", h.t4)}, .{});
    try expectTop(result, "一半");
    try t.expectEqual(@as(i32, 0), result[0].repairs);
}

test "a three-key slot misorder repairs" {
    // ㄢㄅㄧˋ is no adjacent swap away from ㄅㄧㄢˋ; slot order still is.
    var buf: [3]u8 = undefined;
    try t.expectEqualStrings("1u0", keyboard.slotOrdered("01u", &buf).?);
    try t.expect(keyboard.slotOrdered("1u0", &buf) == null);
    try t.expect(keyboard.slotOrdered("1q", &buf) == null); // two initials: not one syllable
    const d = try Dec.init(slot_rows);
    defer d.deinit();
    const result = try d.decodeComplete(&.{ d.syl("z;", h.first_tone), d.syl("01u", h.t4) }, .{});
    try expectTop(result, "方便");
}

const completion_rows = h.tsv(
    \\ㄍㄨㄥ|工|-6.589448
    \\ㄍㄨ|估|-9.096421
    \\ㄗㄨㄛˋ|作|-6.873654
    \\ㄗㄨㄛˋ|做|-6.225733
    \\ㄍㄨㄥ-ㄗㄨㄛˋ|工作|-7.607396
    \\ㄌㄠˇ|老|-7.109853
    \\ㄕ|師|-7.328932
    \\ㄕㄥ|生|-5.906531
    \\ㄌㄠˇ-ㄕ|老師|-8.458474
    \\ㄌㄠˇ-ㄕㄥ|老生|-13.762608
    \\
);

test "a dropped key leaving a valid reading completes the word" {
    // 工作 with ㄥ dropped: ㄍㄨ is a valid reading (估), which used to keep
    // insertion repair from running (估做).
    const d = try Dec.init(completion_rows);
    defer d.deinit();
    const result = try d.decodeComplete(&.{ d.syl("ej", h.first_tone), d.syl("yji", h.t4) }, .{});
    try expectTop(result, "工作");
    try t.expectEqual(@as(i32, 1), result[0].repairs);
}

test "slot completion never rewrites exact input" {
    // Word-only: a lone exact 估 stays, and exact 老師 is not "completed"
    // into 老生.
    const d = try Dec.init(completion_rows);
    defer d.deinit();
    try expectTop(try d.decodeComplete(&.{d.syl("ej", h.first_tone)}, .{}), "估");
    const word = try d.decodeComplete(&.{ d.syl("xl", h.t3), d.syl("g", h.first_tone) }, .{});
    try expectTop(word, "老師");
    try t.expectEqual(@as(i32, 0), word[0].repairs);
    const from_ej = try keyboard.slotCompletions(d.a(), "ej");
    try t.expect(for (from_ej) |c| {
        if (std.mem.eql(u8, c, "ej/")) break true;
    } else false);
    const from_j = try keyboard.slotCompletions(d.a(), "j/");
    try t.expect(for (from_j) |c| {
        if (std.mem.eql(u8, c, "ej/")) break true;
    } else false);
    try t.expectEqual(@as(usize, 0), (try keyboard.slotCompletions(d.a(), "ej/")).len);
}

test "extra-key deletion repair" {
    // "gsu3" has a stray ㄕ key; dropping it gives 你.
    const d = try dec();
    defer d.deinit();
    const result = try d.decodeComplete(&.{d.syl("gsu", h.t3)}, .{});
    try expectTop(result, "你");
    try t.expectEqual(@as(i32, 1), result[0].repairs);
}

test "missing-key insertion repair" {
    // "s3" is bare ㄋˇ (invalid); inserting ㄧ gives 你.
    const d = try dec();
    defer d.deinit();
    const result = try d.decodeComplete(&.{d.syl("s", h.t3)}, .{});
    try expectTop(result, "你");
    try t.expectEqual(@as(i32, 1), result[0].repairs);
}

test "phonetic confusion repairs a medial slip" {
    // "sm3" is ㄋㄩˇ (m=ㄩ for u=ㄧ slip: far apart on QWERTY, so neighbor
    // rescue cannot see it); the ㄧㄨㄩ group must yield 你.
    const d = try dec();
    defer d.deinit();
    const result = try d.decodeComplete(&.{d.syl("sm", h.t3)}, .{});
    try expectTop(result, "你");
    try t.expectEqual(@as(i32, 1), result[0].repairs);
}

// MARK: - Punctuation and segments

test "punctuation stays inside the composition" {
    // 你好，謝謝：words never span ，, punctuation passes through.
    const d = try dec();
    defer d.deinit();
    const segments = [_]composition_mod.Segment{
        .{ .syllable = d.syl("su", h.t3) },
        .{ .punct = "，" },
        .{ .syllable = d.syl("vu,", h.t4) },
        .{ .syllable = d.syl("vu,", h.neutral) },
    };
    const result = try d.lex.decodeSegments(d.a(), &segments, "", .{});
    try expectTop(result, "你，謝謝");
    try t.expectEqual(@as(i32, 0), result[0].unresolved);
}

test "erase across a punctuation boundary" {
    const d = try dec();
    defer d.deinit();
    var input = try d.comp("su3");
    _ = try input.appendLiteral(d.a(), "，");
    try t.expectEqual(@as(usize, 2), (try input.segments(d.a())).len);
    input.erase(); // trailing punct deletes alone…
    try expectStrings(&.{ "s", "u", "3" }, try keysOf(input, d.a()));
    input.erase(); // …then the whole converted syllable goes.
    try t.expect(input.isEmpty());
}

test "delete-last-syllable stops at punctuation" {
    const d = try dec();
    defer d.deinit();
    var input = try d.comp("su3cl3");
    _ = try input.appendLiteral(d.a(), "，");
    input.deleteLastSyllable();
    try expectStrings(&.{ "s", "u", "3", "c", "l", "3" }, try keysOf(input, d.a()));
}

test "decodeSegments repairs a fused tone run" {
    // Regression: decodeSegments once bypassed repairComplete, so a toneless
    // head fused onto a toned tail fell back to raw. su fused onto cl3 must
    // still read 你好.
    const d = try dec();
    defer d.deinit();
    const segments = [_]composition_mod.Segment{.{ .syllable = d.syl("sucl", h.t3) }};
    const result = try d.lex.decodeSegments(d.a(), &segments, "", .{});
    try expectTop(result, "你好");
    try t.expectEqual(@as(i32, 0), result[0].unresolved);
}

test "decodeSegments repairs one tone for two syllables" {
    // Same fused shape but the lone tone belongs to neither syllable exactly
    // (ˋ on 好): tolerance still yields 你好 with a repair.
    const d = try dec();
    defer d.deinit();
    const segments = [_]composition_mod.Segment{.{ .syllable = d.syl("sucl", h.t4) }};
    const result = try d.lex.decodeSegments(d.a(), &segments, "", .{});
    try expectTop(result, "你好");
    try t.expectEqual(@as(i32, 1), result[0].repairs);
}

test "space separates without committing" {
    // "su3 cl" keeps one composition: 你 + literal space + pending ㄏㄠ.
    const d = try dec();
    defer d.deinit();
    var input = try d.comp("su3");
    try t.expect(try input.appendSpace(d.a()));
    try t.expect(try input.append(d.a(), 'c'));
    try t.expect(try input.append(d.a(), 'l'));
    const parsed = try input.parsed(d.a());
    try expectStrings(&.{"ㄋㄧˇ"}, try d.readings(parsed.complete));
    try t.expectEqualStrings("cl", parsed.pending);
    try expectTop(try d.decodeSegs(input, .{}), "你 好");
}

test "a multi-word Latin run survives spaces" {
    // `hello world su3cl3: spaces stay inside the latin run; the whole span
    // still commits once.
    const d = try dec();
    defer d.deinit();
    var input: composition_mod.Composition = .{};
    for ("hello") |c| _ = try input.appendLatin(d.a(), &.{c});
    _ = try input.appendSpace(d.a());
    for ("world") |c| _ = try input.appendLatin(d.a(), &.{c});
    _ = try input.appendSpace(d.a());
    for ("su3cl3") |c| _ = try input.append(d.a(), c);
    const result = try d.decodeSegs(input, .{});
    try expectTop(result, "hello world 你好");
    try t.expectEqual(@as(i32, 0), result[0].unresolved);
}

test "a mixed Latin run passes through" {
    // `hello toneless 你好: latin seps join, Zhuyin runs decode.
    const d = try dec();
    defer d.deinit();
    var input: composition_mod.Composition = .{};
    for ("hello") |c| _ = try input.appendLatin(d.a(), &.{c});
    _ = try input.appendSpace(d.a());
    for ("sucl") |c| _ = try input.append(d.a(), c);
    try expectTop(try d.decodeSegs(input, .{}), "hello 你好");
    try t.expectEqualStrings("ㄋㄧㄏㄠ", try input.pendingText(d.a()));
}

test "Latin backspace and erase stay charwise" {
    const d = try dec();
    defer d.deinit();
    var input: composition_mod.Composition = .{};
    _ = try input.appendLatin(d.a(), "A");
    _ = try input.appendLatin(d.a(), "I");
    input.erase(); // trailing latin deletes one char…
    try expectStrings(&.{"L:A"}, try keysOf(input, d.a()));
    try t.expectEqualStrings("", try input.pendingText(d.a())); // latin shows via converted
    input.deleteLastSyllable(); // …never drags previous runs.
    try t.expect(input.isEmpty());
    var mixed = try d.comp("su3");
    _ = try mixed.appendLatin(d.a(), "x");
    mixed.deleteLastSyllable();
    try expectStrings(&.{ "s", "u", "3" }, try keysOf(mixed, d.a()));
}

test "dropping the head keeps the trailing run" {
    // Swift dropThroughLastBoundary / dropHeadKeepingTail: Zig drops by count
    // (`dropHead`) from the session, which computes the boundary itself.
    const d = try dec();
    defer d.deinit();
    var input = try d.comp("su3cl");
    input.dropHead(3);
    try expectStrings(&.{ "c", "l" }, try keysOf(input, d.a()));
    var done = try d.comp("su3cl3");
    done.dropHead(6);
    try t.expect(done.isEmpty());
    var punct = try d.comp("su3");
    _ = try punct.appendLiteral(d.a(), "，");
    _ = try punct.append(d.a(), 'c');
    punct.dropHead(4);
    try expectStrings(&.{"c"}, try keysOf(punct, d.a()));
    var latin = try d.comp("su3");
    _ = try latin.appendLatin(d.a(), "x");
    _ = try latin.appendLatin(d.a(), "y");
    var buf: [8]u8 = undefined;
    try t.expectEqualStrings("xy", composition_mod.Composition.trailingLatin(latin.keys(), &buf));
    const plain = try d.comp("su3");
    try t.expectEqualStrings("", composition_mod.Composition.trailingLatin(plain.keys(), &buf));
}

// MARK: - Tone handling

test "a space-terminated first tone ranks exact first" {
    // "vm, g/ " (space-terminated): space is a strong first tone (RIME
    // parity), so exact ㄕㄥ scores 0 while ㄒㄩㄝ has no first-tone form and
    // pays the explicit-tone mismatch (4.0): 學生 lands at -7.0, still top-1
    // as the only word. The toneless-nil twin pays 0.5+0.5.
    const d = try dec();
    defer d.deinit();
    const spaced = try d.decode(&.{ d.syl("vm,", h.first_tone), d.syl("g/", h.first_tone) }, .{});
    try expectTop(spaced, "學生");
    try approx(-7.0, spaced[0].score);
    // A typed first tone beats a more frequent other-tone rival (喝/和).
    const drink = try Dec.init(h.tsv(
        \\ㄏㄜ|喝|-9
        \\ㄏㄜˊ|和|-6
        \\
    ));
    defer drink.deinit();
    try expectTop(try drink.decode(&.{drink.syl("ck", h.first_tone)}, .{}), "喝");
    try expectTop(try drink.decode(&.{drink.syl("ck", null)}, .{}), "和");
    const bare = try d.decode(&.{ d.syl("vm,", null), d.syl("g/", null) }, .{});
    try expectTop(bare, "學生");
    try approx(-4.0, bare[0].score);
    const toneless_space = try d.decodeComplete(&.{ d.syl("su", h.first_tone), d.syl("cl", h.first_tone) }, .{});
    try expectTop(toneless_space, "你好");
}

test "a typed tone key outweighs a more frequent word one tone away" {
    // User report 2026-12-08: ㄗˋㄩㄢˊ (y4m06) gave 資源 (ㄗ ㄩㄢˊ). Real
    // lexicon scores: 資源 is 4.05 more likely than 字元, so a 4.0 tone
    // repair let it win; a tone key now costs 5.0. Space, which also
    // separates a syllable from English, keeps 4.0.
    const d = try Dec.init(h.tsv(
        \\ㄗ-ㄩㄢˊ|資源|-8.808249
        \\ㄗˋ-ㄩㄢˊ|字元|-12.863125
        \\ㄗ|資|-20
        \\ㄗˋ|字|-20
        \\ㄩㄢˊ|元|-20
        \\
    ));
    defer d.deinit();
    const typed = try d.decodeComplete(&.{ d.syl("y", h.t4), d.syl("m0", h.t2) }, .{});
    try expectTop(typed, "字元");
    try t.expectEqual(@as(i32, 0), typed[0].repairs);
    var space_cost: f64 = 0;
    var key_cost: f64 = 0;
    for (try d.lex.alternatives(d.a(), d.syl("y", h.first_tone), false, true)) |o| {
        if (std.mem.eql(u8, d.lex.readingName(o.reading), "ㄗˋ")) space_cost = o.cost;
    }
    for (try d.lex.alternatives(d.a(), d.syl("y", h.t4), false, true)) |o| {
        if (std.mem.eql(u8, d.lex.readingName(o.reading), "ㄗ")) key_cost = o.cost;
    }
    try approx(4.0, space_cost);
    try approx(5.0, key_cost);
}

test "strict tone rejects a mismatch" {
    // tone_tolerance off: su4 (ㄋㄧˋ) must NOT resolve to 你; with tolerance
    // it does (repairs 1). Ultra-strict falls back to raw.
    const d = try dec();
    defer d.deinit();
    const strict = try d.decode(&.{d.syl("su", h.t4)}, .{ .fuzzy = true, .tone_tolerance = false });
    try expectTop(strict, "ㄋㄧˋ");
    try t.expectEqual(@as(i32, 1), strict[0].unresolved);
    const tolerant = try d.decode(&.{d.syl("su", h.t4)}, .{ .fuzzy = true, .tone_tolerance = true });
    try expectTop(tolerant, "你");
    try t.expectEqual(@as(i32, 1), tolerant[0].repairs);
}

test "fuzzy repair off keeps toneless lookup" {
    // fuzzy off: du (ㄎㄧ) cannot rescue to 你, but toneless lookup still
    // works (policy gates rescue, not toneless decoding).
    const d = try dec();
    defer d.deinit();
    const off = try d.decode(try d.syllables(try d.comp("du"), true), .{ .fuzzy = false, .tone_tolerance = true });
    try expectTop(off, "ㄎㄧ");
    try t.expectEqual(@as(i32, 1), off[0].unresolved);
    const toneless = try d.decode(try d.syllables(try d.comp("sucl"), true), .{ .fuzzy = false, .tone_tolerance = true });
    try expectTop(toneless, "ㄋㄧㄏㄠ");
}

test "the capture is bounded and clear removes the active input" {
    const d = try dec();
    defer d.deinit();
    var input: composition_mod.Composition = .{};
    for (0..300) |_| _ = try input.append(d.a(), 'a');
    try t.expectEqual(@as(usize, 256), input.keys().len);
    input.clear();
    try t.expect(input.isEmpty());
    try t.expect(!(try input.append(d.a(), '3')));
}

// MARK: - User phrase learning

const greeting_rows = h.tsv(
    \\ㄢ|安|-5
    \\ㄢˋ|暗|-6
    \\ㄢ-ㄢ|安安|-8
    \\ㄢˋ-ㄢˋ|暗暗|-8.5
    \\ㄋㄧˇ|你|-5
    \\ㄋㄧˋ|逆|-6
    \\ㄏㄠˇ|好|-5
    \\ㄋㄧˇ-ㄏㄠˇ|你好|-8
    \\
);

test "learned words respect every explicit tone in a partially toned span" {
    const d = try Dec.init(greeting_rows);
    defer d.deinit();
    var learned = UserLexicon.init(t.allocator);
    defer learned.deinit();
    // Even the maximum learned bonus must not cancel a supplied first tone.
    for (1..7) |second| try learned.record("ㄢㄢ", "暗暗", @floatFromInt(second));
    for ([_][]const u8{ "0 0sucl", "0 0 sucl", "00 sucl" }) |keys| {
        try expectTop(try d.decodeParsed(try d.comp(keys), .{ .user_lexicon = &learned }), "安安你好");
    }
    // Learning still resolves toneless input and input with matching tones.
    for ([_][]const u8{ "00sucl", "0404sucl" }) |keys| {
        try expectTop(try d.decodeParsed(try d.comp(keys), .{ .user_lexicon = &learned }), "暗暗你好");
    }
}

test "learned context respects explicit tone but still resolves toneless input" {
    const d = try Dec.init(greeting_rows);
    defer d.deinit();
    var learned = UserLexicon.init(t.allocator);
    defer learned.deinit();
    for (1..7) |second| try learned.record("安安|ㄋㄧ", "逆", @floatFromInt(second));
    try expectTop(try d.decodeParsed(try d.comp("0 0 su3cl"), .{ .user_lexicon = &learned }), "安安你好");
    try expectTop(try d.decodeParsed(try d.comp("0 0 sucl"), .{ .user_lexicon = &learned }), "安安逆好");
    try expectTop(try d.decodeParsed(try d.comp("0 0 su4cl"), .{ .user_lexicon = &learned }), "安安逆好");
}

test "learned homophones still apply to key repairs with matching tone" {
    const d = try dec();
    defer d.deinit();
    var learned = UserLexicon.init(t.allocator);
    defer learned.deinit();
    try learned.record("ㄋㄧ", "妳", 1);
    try expectTop(try d.decode(&.{d.syl("du", h.t3)}, .{ .user_lexicon = &learned }), "妳");
}

test "the user lexicon flips the top one after one explicit pick" {
    // Fixture prefers 你 (-5) over 妳 (-6); one explicit record (+6) must
    // flip the tie deterministically.
    const d = try dec();
    defer d.deinit();
    var learned = UserLexicon.init(t.allocator);
    defer learned.deinit();
    try learned.record("ㄋㄧ", "妳", 1);
    const result = try d.decode(try d.syllables(try d.comp("su3"), true), .{ .user_lexicon = &learned });
    try expectTop(result, "妳");
    try approx(0, result[0].score); // -6 + 6
}

test "a toneless retype hits the toned learn" {
    // Toneless-continuous retype must hit the toned learn: the key is
    // toneless-concatenated on both sides.
    const d = try dec();
    defer d.deinit();
    var learned = UserLexicon.init(t.allocator);
    defer learned.deinit();
    try learned.record("ㄋㄧ", "妳", 1);
    try expectTop(try d.decodeParsed(try d.comp("su"), .{ .user_lexicon = &learned }), "妳");
}

test "a learned single character does not beat a word inside a sentence" {
    // User report 2026-09-29: one learned 設 (+6) made 育+設 beat the word
    // 預設 in every sentence (育設, 與設文字). A learned single character
    // pays only when it is the whole input.
    const d = try Dec.init(h.tsv(
        \\ㄩˋ|育|-7
        \\ㄩˋ|預|-8
        \\ㄕㄜˋ|設|-8
        \\ㄩˋ-ㄕㄜˋ|預設|-11
        \\
    ));
    defer d.deinit();
    var learned = UserLexicon.init(t.allocator);
    defer learned.deinit();
    try learned.record("ㄕㄜ", "設", 1);
    const sentence = [_]h.Syllable{ d.syl("m", h.t4), d.syl("gk", h.t4) };
    try expectTop(try d.decode(&sentence, .{ .user_lexicon = &learned }), "預設");
    // Alone, the learned pick still wins its own tie.
    const alone = try d.decode(&.{d.syl("gk", h.t4)}, .{ .user_lexicon = &learned });
    try approx(-2, alone[0].score); // -8 + 6
}

test "the user lexicon bonus caps with repeats" {
    const d = try dec();
    defer d.deinit();
    var learned = UserLexicon.init(t.allocator);
    defer learned.deinit();
    for (1..7) |second| try learned.record("ㄋㄧ", "妳", @floatFromInt(second));
    try approx(10.0, learned.bonus("ㄋㄧ", "妳"));
    const result = try d.decode(try d.syllables(try d.comp("su3"), true), .{ .user_lexicon = &learned });
    try approx(4.0, result[0].score); // -6 + 10
}

test "the user lexicon leaves unrelated input alone" {
    // Empty overlay and unrelated learns must be byte-identical.
    const d = try dec();
    defer d.deinit();
    var learned = UserLexicon.init(t.allocator);
    defer learned.deinit();
    try learned.record("ㄋㄧ", "妳", 1);
    var empty = UserLexicon.init(t.allocator);
    defer empty.deinit();
    const typed = [_]h.Syllable{ d.syl("su", h.t3), d.syl("cl", h.t3) };
    const plain = try d.decodeComplete(&typed, .{});
    const with_empty = try d.decodeComplete(&typed, .{ .user_lexicon = &empty });
    try t.expectEqual(plain.len, with_empty.len);
    for (plain, with_empty) |p, e| {
        try t.expectEqualStrings(p.text, e.text);
        try t.expectEqual(p.score, e.score);
    }
    const boosted = try d.decodeComplete(&typed, .{ .user_lexicon = &learned });
    try expectTop(boosted, "你好"); // 妳-learn does not leak here
    try approx(plain[0].score, boosted[0].score);
}

test "the user lexicon boosts a multi-syllable span" {
    const d = try dec();
    defer d.deinit();
    var learned = UserLexicon.init(t.allocator);
    defer learned.deinit();
    try learned.record("ㄋㄧㄏㄠ", "你好", 1);
    const result = try d.decodeParsed(try d.comp("su3cl3"), .{ .user_lexicon = &learned });
    try expectTop(result, "你好");
    try approx(3.0, result[0].score); // -3 + 6
}

test "the user lexicon store round-trips and evicts" {
    var learned = UserLexicon.init(t.allocator);
    defer learned.deinit();
    try learned.record("ㄋㄧ", "妳", 7);
    const data = try learned.encode(t.allocator);
    defer t.allocator.free(data);
    var restored = try UserLexicon.decode(t.allocator, data);
    defer restored.deinit();
    try t.expectEqual(learned.count(), restored.count());
    try approx(6.0, restored.bonus("ㄋㄧ", "妳"));
    // Cap is enforced deterministically: the oldest lowest-count entry goes.
    var full = UserLexicon.init(t.allocator);
    defer full.deinit();
    var buf: [32]u8 = undefined;
    for (0..user_lexicon.entry_cap + 1) |index| {
        const key = try std.fmt.bufPrint(&buf, "k{d}", .{index});
        try full.record(key, "文", @floatFromInt(index));
    }
    try t.expectEqual(@as(usize, user_lexicon.entry_cap), full.count());
    try t.expect(full.get("k0") == null);
    const newest = try std.fmt.bufPrint(&buf, "k{d}", .{user_lexicon.entry_cap});
    try t.expect(full.get(newest) != null);
}

test "version one learning files load empty" {
    const v1 =
        \\{"version":1,"entries":{"ㄘㄜㄕ":{"測試":{"count":3,"updatedAt":0}}}}
    ;
    var restored = try UserLexicon.decode(t.allocator, v1);
    defer restored.deinit();
    try t.expect(restored.isEmpty());
}

// MARK: - Alignment, locks, segments

test "decode fills the word alignment" {
    const d = try dec();
    defer d.deinit();
    const result = try d.decode(try d.syllables(try d.comp("su3cl3"), true), .{});
    try expectTop(result, "你好");
    try t.expectEqual(@as(usize, 1), result[0].alignment.len);
    try t.expect(result[0].alignment[0].syllables.eql(Range.of(0, 2)));
    try t.expect(result[0].alignment[0].chars.eql(Range.of(0, 2)));
}

test "alignment covers unresolved input" {
    // "zzzz3" parses as ONE fused syllable (tone-terminated), so the raw
    // fallback covers a single span: contiguity over 0..<1.
    const d = try dec();
    defer d.deinit();
    const top = (try d.decode(try d.syllables(try d.comp("zzzz3"), true), .{}))[0];
    try t.expectEqual(@as(i32, 1), top.unresolved);
    const covered = top.alignment;
    try t.expectEqual(@as(u32, 0), covered[0].syllables.start);
    try t.expectEqual(@as(u32, 1), covered[covered.len - 1].syllables.end);
    for (covered[0 .. covered.len - 1], covered[1..]) |a, b| try t.expectEqual(a.syllables.end, b.syllables.start);
}

test "a hard lock forces the pinned word" {
    // 妳 (-6) loses to 你 (-5) without help; a session pin on the span must
    // force it, while other spans stay free.
    const d = try dec();
    defer d.deinit();
    var pins = UserLexicon.init(t.allocator);
    defer pins.deinit();
    try pins.setSingle("ㄋㄧ", "妳", .{ .count = 1, .updated_at = 1 });
    const result = try d.decode(try d.syllables(try d.comp("su3cl3"), true), .{ .locked = &pins });
    try expectTop(result, "妳好");
    // No starvation: the unpinned rival stays available below the pin.
    try t.expect(h.containsText(result, "你好"));
}

test "a hard lock leaves unpinned spans alone" {
    const d = try dec();
    defer d.deinit();
    var pins = UserLexicon.init(t.allocator);
    defer pins.deinit();
    try pins.setSingle("ㄅㄨ", "不", .{ .count = 1, .updated_at = 1 });
    const syllables = try d.syllables(try d.comp("su3cl3"), true);
    const plain = try d.decode(syllables, .{});
    const locked = try d.decode(syllables, .{ .locked = &pins });
    try t.expectEqual(plain.len, locked.len);
    for (plain, locked) |p, l| {
        try t.expectEqualStrings(p.text, l.text);
        try t.expectEqual(p.score, l.score);
    }
}

test "segment options cover the focused span" {
    const d = try dec();
    defer d.deinit();
    const syllables = try d.syllables(try d.comp("su3cl3"), true);
    const head = try d.lex.segmentOptions(d.a(), syllables, Range.of(0, 1), true, true);
    var has_ni = false;
    var has_ni2 = false;
    for (head) |o| {
        if (std.mem.eql(u8, o.text, "你")) has_ni = true;
        if (std.mem.eql(u8, o.text, "妳")) has_ni2 = true;
    }
    try t.expect(has_ni and has_ni2);
    for (head[0 .. head.len - 1], head[1..]) |a, b| try t.expect(a.score >= b.score);
    const whole = try d.lex.segmentOptions(d.a(), syllables, Range.of(0, 2), true, true);
    try t.expectEqualStrings("你好", whole[0].text);
    try t.expect(whole.len <= 16);
    try t.expectEqual(@as(usize, 0), (try d.lex.segmentOptions(d.a(), syllables, Range.of(1, 1), true, true)).len);
    try t.expectEqual(@as(usize, 0), (try d.lex.segmentOptions(d.a(), syllables, Range.of(0, 9), true, true)).len);
}

// MARK: - Cursor selection and pins

test "cursor options offer words across the top boundary" {
    const d = try Dec.init(boundary_rows);
    defer d.deinit();
    const top = (try d.decodeSegs(try d.comp("2842jo4"), .{}))[0];
    try t.expectEqualStrings("大對", top.text);
    // The top path splits 大|對; the cursor on 對 must still offer 打對.
    const options = try session_mod.cursorOptions(d.lex, d.a(), top.syllables, 1, null, true, true);
    // 打對 (typed 大's tone 4) pays the tone penalty.
    try t.expectEqualStrings("打對", options[0].text);
    try t.expect(options[0].span.eql(Range.of(0, 2)));
    var has_dui = false;
    for (options) |o| if (std.mem.eql(u8, o.text, "對") and o.span.eql(Range.of(1, 2))) {
        has_dui = true;
    };
    try t.expect(has_dui);
    for (try session_mod.cursorOptions(d.lex, d.a(), top.syllables, 1, Range.of(1, 2), true, true)) |o| {
        try t.expect(o.span.eql(Range.of(1, 2)));
    }
    try t.expectEqual(@as(usize, 0), (try session_mod.cursorOptions(d.lex, d.a(), top.syllables, 2, null, true, true)).len);
}

test "a pin keeps an earlier pick outside the new span" {
    const d = try Dec.init(boundary_rows);
    defer d.deinit();
    const input = try d.comp("294fu061l ");
    var pins = UserLexicon.init(t.allocator);
    defer pins.deinit();
    var top = (try d.decodeSegs(input, .{}))[0];
    try t.expectEqualStrings("代錢包", top.text);
    try pins.pin(.{ .text = "帶錢", .span = Range.of(0, 2), .score = -9 }, top);
    top = (try d.decodeSegs(input, .{ .locked = &pins }))[0];
    try t.expectEqualStrings("帶錢苞", top.text);
    // Picking 錢包 overlaps the 帶錢 pin; 帶 must survive, not revert to 代.
    try pins.pin(.{ .text = "錢包", .span = Range.of(1, 3), .score = -8 }, top);
    top = (try d.decodeSegs(input, .{ .locked = &pins }))[0];
    try t.expectEqualStrings("帶錢包", top.text);
}

test "pins are positional" {
    // Repeated reading: pinning the second ㄊㄚ must leave the first alone,
    // and a path can never collect the same pin twice.
    const d = try Dec.init(h.tsv(
        \\ㄊㄚ|他|-3
        \\ㄊㄚ|她|-5
        \\ㄕㄨㄛ|說|-4
        \\
    ));
    defer d.deinit();
    const input = try d.comp("w8 gji w8 ");
    var top = (try d.decodeSegs(input, .{}))[0];
    try t.expectEqualStrings("他說他", top.text);
    var pins = UserLexicon.init(t.allocator);
    defer pins.deinit();
    try pins.pin(.{ .text = "她", .span = Range.of(2, 3), .score = -5 }, top);
    top = (try d.decodeSegs(input, .{ .locked = &pins }))[0];
    try t.expectEqualStrings("他說她", top.text);
    try approx(-3 - 4 - 5 + user_lexicon.pin_bonus, top.score);
}

test "pins stay in their run" {
    const d = try Dec.init(h.tsv(
        \\ㄊㄚ|他|-3
        \\ㄊㄚ|她|-5
        \\
    ));
    defer d.deinit();
    var input = try d.comp("w8 ");
    _ = try input.appendLiteral(d.a(), "，");
    for ("w8 ") |c| {
        if (c == ' ') _ = try input.appendSpace(d.a()) else _ = try input.append(d.a(), c);
    }
    var top = (try d.decodeSegs(input, .{}))[0];
    try t.expectEqualStrings("他，他", top.text);
    try t.expectEqual(@as(usize, 2), top.runs.len);
    try t.expect(top.runs[0].eql(Range.of(0, 1)) and top.runs[1].eql(Range.of(1, 2)));
    var pins = UserLexicon.init(t.allocator);
    defer pins.deinit();
    try pins.pin(.{ .text = "她", .span = Range.of(1, 2), .score = -5 }, top);
    try t.expectEqual(@as(usize, 1), pins.entries.count());
    try t.expectEqualStrings("1#0@ㄊㄚ", pins.entries.keys()[0]);
    top = (try d.decodeSegs(input, .{ .locked = &pins }))[0];
    try t.expectEqualStrings("他，她", top.text);
}

test "learning records picked words, not sentences" {
    const d = try Dec.init(boundary_rows);
    defer d.deinit();
    const input = try d.comp("294fu061l ");
    const plain = (try d.decodeSegs(input, .{}))[0];
    var pins = UserLexicon.init(t.allocator);
    defer pins.deinit();
    try pins.pin(.{ .text = "帶錢", .span = Range.of(0, 2), .score = -9 }, plain);
    const picked = (try d.decodeSegs(input, .{ .locked = &pins }))[0];
    try t.expectEqualStrings("帶錢苞", picked.text);
    // The pinned word is learned; the untouched single char is not, and the
    // sentence itself never is (the decoder only boosts words).
    const words = try user_lexicon.learnedWords(d.a(), picked, &pins, null);
    try t.expectEqual(@as(usize, 1), words.len);
    try t.expectEqualStrings("帶錢", words[0].text);
    try t.expectEqualStrings("ㄉㄞㄑㄧㄢ", words[0].key);
    // Single-character picks inside a sentence stay unlearned.
    var single = UserLexicon.init(t.allocator);
    defer single.deinit();
    try single.pin(.{ .text = "帶", .span = Range.of(0, 1), .score = -6 }, plain);
    const one = (try d.decodeSegs(input, .{ .locked = &single }))[0];
    try t.expectEqualStrings("帶錢包", one.text);
    try t.expectEqual(@as(usize, 0), (try user_lexicon.learnedWords(d.a(), one, &single, null)).len);
    // A whole-sentence pick learns what differs from top-1: the word
    // globally, the single char in the context of the word before it.
    var none = UserLexicon.init(t.allocator);
    defer none.deinit();
    const sentence_pick = try user_lexicon.learnedWords(d.a(), picked, &none, plain);
    try t.expectEqual(@as(usize, 2), sentence_pick.len);
    try t.expectEqualStrings("帶錢", sentence_pick[0].text);
    try t.expectEqualStrings("苞", sentence_pick[1].text);
    try t.expectEqualStrings("ㄉㄞㄑㄧㄢ", sentence_pick[0].key);
    try t.expectEqualStrings("帶錢|ㄅㄠ", sentence_pick[1].key);
    try t.expectEqual(@as(usize, 0), (try user_lexicon.learnedWords(d.a(), plain, &none, null)).len);
}

const next_time_rows = h.tsv(
    \\ㄒㄧㄚˋ-ㄘˋ|下次|-5
    \\ㄗㄞˋ|在|-3
    \\ㄗㄞˋ|再|-5
    \\ㄌㄧㄠˊ|聊|-6
    \\ㄨㄛˇ|我|-3
    \\
);

test "a single-character pick is learned only in context" {
    const d = try Dec.init(next_time_rows);
    defer d.deinit();
    const input = try d.comp("vu84h4y94xul6");
    const plain = (try d.decodeSegs(input, .{}))[0];
    try t.expectEqualStrings("下次在聊", plain.text);
    var pins = UserLexicon.init(t.allocator);
    defer pins.deinit();
    try pins.pin(.{ .text = "再", .span = Range.of(2, 3), .score = -5 }, plain);
    const picked = (try d.decodeSegs(input, .{ .locked = &pins }))[0];
    try t.expectEqualStrings("下次再聊", picked.text);
    const words = try user_lexicon.learnedWords(d.a(), picked, &pins, null);
    try t.expectEqual(@as(usize, 1), words.len);
    try t.expectEqualStrings("下次|ㄗㄞ", words[0].key);
    try t.expectEqualStrings("再", words[0].text);
    var learned = UserLexicon.init(t.allocator);
    defer learned.deinit();
    for (words) |word| try learned.record(word.key, word.text, 0);
    // Applies after 下次 only; 在 stays the default elsewhere.
    try t.expectEqualStrings("下次再聊", (try d.decodeSegs(input, .{ .user_lexicon = &learned }))[0].text);
    const elsewhere = try d.comp("ji3y94xul6");
    try t.expectEqualStrings("我在聊", (try d.decodeSegs(elsewhere, .{ .user_lexicon = &learned }))[0].text);
}

test "toneless overrides apply only to toneless input" {
    // 持 (ㄔˊ) outranks 吃 (ㄔ) in the corpus; standalone use says 吃.
    const rows = h.tsv(
        \\ㄔ|吃|-9
        \\ㄔˊ|持|-7
        \\
    );
    const plain = try Dec.init(rows);
    defer plain.deinit();
    const over = try Dec.initWith(rows, "ㄔ\t吃\t-7\nㄔˊ\t持\t-9\n");
    defer over.deinit();
    try expectTop(try plain.decodeSegs(try plain.comp("t"), .{}), "持");
    try expectTop(try over.decodeSegs(try over.comp("t"), .{}), "吃");
    // An explicit tone keeps the corpus scores (ˊ: 持 exact, 吃 pays 4.0).
    try expectTop(try over.decodeSegs(try over.comp("t6"), .{}), "持");
    try expectTop(try over.decodeSegs(try over.comp("t "), .{}), "吃");
}

test "the word penalty favors whole words over splits" {
    // 面試 loses to 面+是 on raw scores (-11.9 vs -11.1); two tokens pay the
    // penalty twice, one word once.
    const d = try Dec.init(h.tsv(
        \\ㄇㄧㄢˋ|面|-6.5
        \\ㄕˋ|是|-4.6
        \\ㄕˋ|試|-8.1
        \\ㄇㄧㄢˋ-ㄕˋ|面試|-11.9
        \\
    ));
    defer d.deinit();
    const typed = try d.comp("au04g4");
    try expectTop(try d.decodeSegs(typed, .{}), "面是");
    d.lex.word_penalty = 1.0;
    try expectTop(try d.decodeSegs(typed, .{}), "面試");
}

test "learning keeps single-word input" {
    const d = try dec();
    defer d.deinit();
    const top = (try d.decodeSegs(try d.comp("su3"), .{}))[1];
    try t.expectEqualStrings("妳", top.text);
    var none = UserLexicon.init(t.allocator);
    defer none.deinit();
    const words = try user_lexicon.learnedWords(d.a(), top, &none, null);
    try t.expectEqual(@as(usize, 1), words.len);
    try t.expectEqualStrings("妳", words[0].text);
}

test "a sentence pick survives as pins" {
    const d = try Dec.init(boundary_rows);
    defer d.deinit();
    const input = try d.comp("294fu061l ");
    const list = try d.decodeSegs(input, .{});
    try t.expectEqualStrings("代錢包", list[0].text);
    var picked: ?candidate_mod.Candidate = null;
    for (list) |c| if (std.mem.eql(u8, c.text, "帶錢包")) {
        picked = c;
    };
    try t.expect(picked != null);
    var pins = UserLexicon.init(t.allocator);
    defer pins.deinit();
    try pins.pinDifferences(picked.?, list[0]);
    try t.expectEqual(@as(usize, 1), pins.count()); // only the differing word (帶), not 錢包
    try t.expectEqualStrings("帶錢包", (try d.decodeSegs(input, .{ .locked = &pins }))[0].text);
}

test "tone-run candidates carry decoded syllables" {
    // A toneless run ended by space is ONE fused syllable in the composition;
    // the candidate must expose the decoder's own split so the IME cursor can
    // index it (the rebuild check rejected all of these).
    const d = try dec();
    defer d.deinit();
    const input = try d.comp("sucl ");
    try t.expectEqual(@as(usize, 1), (try input.parsed(d.a())).complete.len);
    const top = (try d.decodeSegs(input, .{}))[0];
    try t.expectEqualStrings("你好", top.text);
    try expectStrings(&.{ "ㄋㄧ", "ㄏㄠ" }, try d.bases(top.syllables));
    try t.expectEqual(@as(u32, @intCast(top.syllables.len)), top.alignment[top.alignment.len - 1].syllables.end);
    try t.expect(top.run(1).?.eql(Range.of(0, 2)));
    try t.expectEqual(@as(?u32, 1), top.charOffset(1));
}

test "tone-run repair keeps a long final syllable" {
    // Regression: tail lengths were emitted shortest-first, so a one-symbol
    // tail (ㄟ 欸) with many lead splits filled the caller's top-6 and the
    // real final syllable (ㄉㄨㄟ) was never decoded.
    const d = try Dec.init(h.tsv(
        \\ㄨㄚ|挖|-4
        \\ㄨ|屋|-5
        \\ㄚ|啊|-5
        \\ㄉㄚˇ|打|-6
        \\ㄉㄨ|都|-6
        \\ㄟ|欸|-6
        \\ㄉㄨㄟˋ|對|-4
        \\ㄉㄚˇ-ㄉㄨㄟˋ|打對|-5
        \\
    ));
    defer d.deinit();
    const top = (try d.decodeSegs(try d.comp("j8j8j8282jo "), .{}))[0];
    try t.expectEqualStrings("挖挖挖打對", top.text);
}

test "a later tone run does not drop an earlier run split" {
    // User report 2026-10-06: ㄖㄨㄍㄨㄛˇ + ㄐㄧㄡㄓㄜㄧㄤㄧ␣ + ㄓˊ turned 如果
    // into 如故喔 once ㄓˊ completed. Round-robin lists the shorter tail
    // (ㄍㄨ|ㄛˇ) first; the cross-run product kept combos in arrival order, so
    // the third complete syllable truncated it to the first head option only
    // and ㄍㄨㄛˇ never reached decode.
    const d = try Dec.init(h.tsv(
        \\ㄖㄨˊ|如|-5
        \\ㄍㄨㄛˇ|果|-6
        \\ㄖㄨˊ-ㄍㄨㄛˇ|如果|-4
        \\ㄍㄨˋ|故|-5
        \\ㄖㄨˊ-ㄍㄨˋ|如故|-6
        \\ㄛ|喔|-5
        \\ㄐㄧㄡˋ|就|-4
        \\ㄓㄜˋ|這|-4
        \\ㄧㄤˋ|樣|-4
        \\ㄓㄜˋ-ㄧㄤˋ|這樣|-4
        \\ㄧ|一|-3
        \\ㄓˊ|直|-5
        \\ㄧ-ㄓˊ|一直|-5
        \\ㄐㄧ|機|-6
        \\ㄡ|歐|-7
        \\ㄓ|之|-6
        \\ㄜ|鵝|-7
        \\ㄤ|骯|-8
        \\
    ));
    defer d.deinit();
    const input = try d.comp("bjeji3ru.5ku;u 56");
    try t.expectEqual(@as(usize, 3), (try input.parsed(d.a())).complete.len);
    const top = (try d.decodeSegs(input, .{}))[0];
    try t.expectEqualStrings("如果就這樣一直", top.text);
    try t.expectEqual(@as(i32, 0), top.repairs);
}

test "a tone-closed run keeps its lead when the tail is invalid" {
    // 你好 + ㄉ + Space: the run must not collapse into ㄋㄧㄏㄠㄉ.
    const d = try dec();
    defer d.deinit();
    const top = (try d.decodeSegs(try d.comp("sucl2 "), .{ .fuzzy = false }))[0];
    try t.expectEqualStrings("你好ㄉ", top.text);
    try t.expectEqual(@as(i32, 1), top.unresolved);
    try expectStrings(&.{ "ㄋㄧ", "ㄏㄠ", "ㄉ" }, try d.bases(top.syllables));
}

test "settled pins freeze accepted text but not the tail" {
    const d = try Dec.init(boundary_rows);
    defer d.deinit();
    var input = try d.comp("2842jo4"); // 大對
    _ = try input.appendLiteral(d.a(), "，");
    for ("294fu061l ") |c| {
        if (c == ' ') _ = try input.appendSpace(d.a()) else _ = try input.append(d.a(), c);
    }
    const top = (try d.decodeSegs(input, .{}))[0];
    try t.expectEqualStrings("大對，代錢包", top.text);
    var settled = try UserLexicon.settled(t.allocator, top, 3, 3, null);
    defer settled.deinit();
    // The closed run settles whole; the run being typed is too short.
    var texts: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer texts.deinit(t.allocator);
    for (settled.entries.values()) |entry| for (entry.keys()) |text| try texts.put(t.allocator, text, {});
    try t.expectEqual(@as(usize, 2), texts.count());
    try t.expect(texts.contains("大") and texts.contains("對"));
    // The settled prefix holds the decode to 大對，… (live-preview behavior).
    const frozen = try d.decodeSegs(input, .{ .locked = &settled });
    for (frozen) |c| try t.expect(std.mem.startsWith(u8, c.text, "大對，"));
    // An explicit pin overrides a settled one on the same key.
    var explicit = UserLexicon.init(t.allocator);
    defer explicit.deinit();
    try explicit.pin(.{ .text = "打對", .span = Range.of(0, 2), .score = -16 }, top);
    try t.expectEqualStrings("打對，代錢包", (try d.decodeSegs(input, .{ .locked = &explicit }))[0].text);
    // One-character words wait longer: a transient split (處|過濾 for
    // 出國旅) must stay open until later keys can merge it back.
    var single = try UserLexicon.settled(t.allocator, top, 0, 3, null);
    defer single.deinit();
    texts.clearRetainingCapacity();
    for (single.entries.values()) |entry| for (entry.keys()) |text| try texts.put(t.allocator, text, {});
    try t.expect(texts.contains("錢") and texts.contains("包") and !texts.contains("代"));
}

test "the live pending cut leaves only the syllable in progress raw" {
    const d = try dec();
    defer d.deinit();
    const cut = struct {
        fn at(dd: *Dec, keys: []const u8) !usize {
            return dd.lex.livePendingCut(dd.a(), keys, true, true);
        }
    }.at;
    try t.expectEqual(@as(usize, 4), try cut(d, "sucl")); // 你好: all converts
    try t.expectEqual(@as(usize, 4), try cut(d, "sucl2")); // 你好 + raw ㄉ
    try t.expectEqual(@as(usize, 0), try cut(d, "2")); // lone initial stays raw
    try t.expectEqual(@as(usize, 0), try cut(d, ""));
    // A typo inside a run that starts clean: convert it all (repair).
    try t.expectEqual(@as(usize, 8), try cut(d, "su,,,,cl"));
    // No syllable can even start: 注音文, left raw whole (ㄏㄏㄏㄏ, ㄋㄝㄝ…).
    try t.expectEqual(@as(usize, 0), try cut(d, "cccc"));
    try t.expectEqual(@as(usize, 0), try cut(d, "s,,,,cl"));
}

test "segmentations split a pending run" {
    const d = try dec();
    defer d.deinit();
    const segmentations = try d.lex.segmentations(d.a(), "sucl", false, true);
    try t.expect(segmentations.len > 0);
    try expectStrings(&.{ "ㄋㄧ", "ㄏㄠ" }, try d.readings(segmentations[0]));
}

test "the node cap keeps candidates beyond the top three" {
    // Regression: per-node cap 3 hid daily chars (鍵 sat at #22 under
    // ㄐㄧㄢˋ, unreachable by paging or learning). Fixture 尼/泥 are 4th/5th
    // under ㄋㄧˇ and must be reachable; top-1 must not move.
    const d = try dec();
    defer d.deinit();
    const syllables = try d.syllables(try d.comp("su3"), true);
    const options = try d.lex.segmentOptions(d.a(), syllables, Range.of(0, 1), true, true);
    var ni = false;
    var ni2 = false;
    for (options) |o| {
        if (std.mem.eql(u8, o.text, "尼")) ni = true;
        if (std.mem.eql(u8, o.text, "泥")) ni2 = true;
    }
    try t.expect(ni and ni2);
    const decoded = try d.decode(syllables, .{});
    try t.expect(h.containsText(decoded, "尼"));
    try expectTop(decoded, "你");
}

// MARK: - Explicit tone weight

test "an explicit tone beats a frequency gap" {
    // 作ˋ outscores 左ˇ on frequency (-6 vs -8); the typed third tone must
    // still win top-1 (2026-09-18: mismatch 2.0 let 作 win).
    const d = try Dec.init(h.tsv(
        \\ㄗㄨㄛˇ|左|-8
        \\ㄗㄨㄛˋ|作|-6
        \\
    ));
    defer d.deinit();
    const toned = try d.decode(try d.syllables(try d.comp("yji3"), true), .{});
    try expectTop(toned, "左");
    try t.expect(toned[0].score - toned[1].score > 1.0);
    // Toneless stays frequency-first: no assertion, no penalty.
    try expectTop(try d.decode(try d.syllables(try d.comp("yji"), true), .{}), "作");
}

test "the neutral tone resolves via the toneless base" {
    // No ㄌㄨㄛ˙ entry anywhere: the neutral tone must fall back to the
    // toneless-base variants, not raw fallback.
    const d = try Dec.init(h.tsv(
        \\ㄌㄨㄛ|囉|-10
        \\
    ));
    defer d.deinit();
    const tops = try d.decode(try d.syllables(try d.comp("xji7"), true), .{});
    try expectTop(tops, "囉");
    try t.expectEqual(@as(i32, 0), tops[0].unresolved);
}

// MARK: - Shift tap

fn feed(tracker: *session_mod.ShiftTapTracker, shift: ?u1, held: bool, key_down: bool, other: bool, now: f64) bool {
    return tracker.feed(shift, held, key_down, other, now);
}

test "a Shift tap within the limit toggles" {
    var tracker: session_mod.ShiftTapTracker = .{};
    try t.expect(!feed(&tracker, 0, true, false, false, 100.0));
    try t.expect(feed(&tracker, 0, false, false, false, 100.1));
    // One-shot: release without press does nothing.
    try t.expect(!feed(&tracker, 0, false, false, false, 100.2));
}

test "a Shift hold past the limit does not toggle" {
    var tracker: session_mod.ShiftTapTracker = .{};
    try t.expect(!feed(&tracker, 1, true, false, false, 100.0));
    try t.expect(!feed(&tracker, 1, false, false, false, 100.5));
}

test "a Shift tap is cancelled by an intervening key down" {
    // Shift+A capital inline: press, real keyDown, release → no toggle.
    var tracker: session_mod.ShiftTapTracker = .{};
    try t.expect(!feed(&tracker, 0, true, false, false, 100.0));
    try t.expect(!feed(&tracker, null, true, true, false, 100.05));
    try t.expect(!feed(&tracker, 0, false, false, false, 100.1));
}

test "a Shift tap rejects chords and mismatched keys" {
    var tracker: session_mod.ShiftTapTracker = .{};
    // Cmd+Shift press never arms.
    try t.expect(!feed(&tracker, 0, true, false, true, 100.0));
    try t.expect(!feed(&tracker, 0, false, false, false, 100.1));
    // Left press + right release never completes.
    try t.expect(!feed(&tracker, 0, true, false, false, 101.0));
    try t.expect(!feed(&tracker, 1, false, false, false, 101.1));
}

test "the Shift tap duplicate-cycle guard" {
    // Electron-style duplicate press/release pair right after a trigger.
    var tracker: session_mod.ShiftTapTracker = .{};
    try t.expect(!feed(&tracker, 0, true, false, false, 100.0));
    try t.expect(feed(&tracker, 0, false, false, false, 100.1));
    try t.expect(!feed(&tracker, 0, true, false, false, 100.12));
    try t.expect(!feed(&tracker, 0, false, false, false, 100.14));
    // After cooldown, tapping works again.
    try t.expect(!feed(&tracker, 0, true, false, false, 101.0));
    try t.expect(feed(&tracker, 0, false, false, false, 101.1));
}

// MARK: - Local phrase supplement

test "a supplement concatenation parses and competes" {
    const base = "ㄒㄩㄢˇ\t選\t-12\n";
    const supplement = "# curated additions\n\nㄒㄩㄢˇ-ㄘˊ\t選詞\t-9.2\n";
    const d = try Dec.init(base ++ "\n" ++ supplement);
    defer d.deinit();
    // Toneless run: the supplemented word must beat the single-char fallback.
    var input: composition_mod.Composition = .{};
    for ("vm0h") |c| _ = try input.append(d.a(), c);
    try expectTop(try d.decodeSegs(input, .{}), "選詞");
}

const homophone_rows = h.tsv(
    \\ㄧ|一|-4
    \\ㄔㄨㄢˋ|串|-5
    \\ㄗˋ|自|-6.2
    \\ㄗˋ|字|-7.7
    \\
);

/// A homophone table holding previous -> current pairs worth `value` units
/// (4 units per nat), laid out as `homophone.zig` documents.
fn homophoneTable(a: std.mem.Allocator, pairs: []const struct { []const u8, []const u8, i8 }) ![]u8 {
    const homophone = @import("../homophone.zig");
    const entries = try a.alloc(u64, pairs.len);
    defer a.free(entries);
    for (pairs, entries) |p, *e| e.* = (homophone.Table.key(p[0], p[1]) << 8) | @as(u64, @as(u8, @bitCast(p[2])));
    std.mem.sort(u64, entries, {}, std.sort.asc(u64));
    const out = try a.alloc(u8, 16 + entries.len * 8);
    @memcpy(out[0..4], homophone.magic);
    std.mem.writeInt(u32, out[4..8], homophone.version, .little);
    std.mem.writeInt(u32, out[8..12], @intCast(entries.len), .little);
    std.mem.writeInt(u32, out[12..16], 4, .little);
    for (entries, 0..) |e, i| std.mem.writeInt(u64, out[16 + i * 8 ..][0..8], e, .little);
    return out;
}

test "homophone table reorders only the top candidate's homophone class" {
    const d = try Dec.init(homophone_rows);
    defer d.deinit();
    const syllables = try d.syllables(try d.comp("u tj04y4"), true);

    const before = try d.decode(syllables, .{});
    try expectTop(before, "一串自");

    const table = try homophoneTable(t.allocator, &.{.{ "串", "字", 16 }});
    defer t.allocator.free(table);
    try d.lex.setHomophoneTable(table);
    const after = try d.decode(syllables, .{});
    try expectTop(after, "一串字");
    // Same readings, same repairs: only the order within the class moved.
    try t.expectEqual(@as(i32, 0), after[0].repairs);
    try t.expectEqual(before.len, after.len);

    // A pair that is not in the table leaves the order alone.
    const other = try homophoneTable(t.allocator, &.{.{ "一", "字", 16 }});
    defer t.allocator.free(other);
    try d.lex.setHomophoneTable(other);
    try expectTop(try d.decode(syllables, .{}), "一串自");

    // Malformed tables are refused and leave the previous one in place.
    try t.expectError(error.BadHomophoneTable, d.lex.setHomophoneTable("MSHB"));
    try expectTop(try d.decode(syllables, .{}), "一串自");
}

test "toneless input reranks words that differ only by tone" {
    const d = try Dec.init(h.tsv(
        \\ㄒㄧㄤˇ|想|-4
        \\ㄏㄜ|喝|-6
        \\ㄏㄜˊ|何|-5
        \\
    ));
    defer d.deinit();
    const toneless = [_]keyboard.Syllable{ .{ .keys = "vu;", .tone = null }, .{ .keys = "ck", .tone = null } };
    try expectTop(try d.decode(&toneless, .{}), "想何");

    const table = try homophoneTable(t.allocator, &.{.{ "想", "喝", 16 }});
    defer t.allocator.free(table);
    try d.lex.setHomophoneTable(table);
    try expectTop(try d.decode(&toneless, .{}), "想喝");

    // A typed tone is evidence the table never overrides: 想 + ㄏㄜˊ stays 何.
    const toned = [_]keyboard.Syllable{ .{ .keys = "vu;", .tone = '3' }, .{ .keys = "ck", .tone = '6' } };
    try expectTop(try d.decode(&toned, .{}), "想何");

    // Weight 0 turns the cross-tone class off.
    d.lex.toneless_homophone_weight = 0;
    try expectTop(try d.decode(&toneless, .{}), "想何");
}

test "toneless input may re-split a rare word by context, a typed tone may not" {
    const d = try Dec.init(h.tsv(
        \\ㄑㄩˋ|去|-6.4
        \\ㄔ|吃|-7.9
        \\ㄑㄩˇ-ㄔˇ|齲齒|-14.2
        \\
    ));
    defer d.deinit();
    const toneless = [_]keyboard.Syllable{ .{ .keys = "fm", .tone = null }, .{ .keys = "t", .tone = null } };
    try expectTop(try d.decode(&toneless, .{}), "齲齒");

    const table = try homophoneTable(t.allocator, &.{.{ "去", "吃", 16 }});
    defer t.allocator.free(table);
    try d.lex.setHomophoneTable(table);
    // 4 nats of context at the default weight outweigh the one-word bonus.
    try expectTop(try d.decode(&toneless, .{}), "去吃");

    // With the tones typed, 齲齒 (ㄑㄩˇ ㄔˇ) is no longer in the class.
    const toned = [_]keyboard.Syllable{ .{ .keys = "fm", .tone = '3' }, .{ .keys = "t", .tone = '3' } };
    try expectTop(try d.decode(&toned, .{}), "齲齒");

    d.lex.toneless_segment_weight = 0;
    try expectTop(try d.decode(&toneless, .{}), "齲齒");
}

test "a learned pick reorders words but never picks the syllable split" {
    const d = try Dec.init(h.tsv(
        \\ㄊㄚ|他|-5
        \\ㄕˋ|是|-5
        \\ㄨㄛˇ|我|-5
        \\ㄕㄨㄛ|說|-6
        \\ㄊㄚ-ㄕˋ|它是|-10
        \\
    ));
    defer d.deinit();
    var learned = UserLexicon.init(t.allocator);
    defer learned.deinit();
    // Learned from 他是 -> 它是 (syllables ㄊㄚ ㄕ).
    try learned.record("ㄊㄚㄕ", "它是", 1);

    // Same split: the pick applies.
    try expectTop(try d.decodeParsed(try d.comp("w8 g4"), .{ .user_lexicon = &learned }), "它是");

    // Toneless ㄊㄚㄕㄨㄛ splits as 他說 without learning; the pick must not
    // carry the ㄊㄚ ㄕ ㄨㄛ split (它是我) past it.
    const toneless = try d.comp("w8gji");
    try expectTop(try d.decodeParsed(toneless, .{}), "他說");
    try expectTop(try d.decodeParsed(toneless, .{ .user_lexicon = &learned }), "他說");

    d.lex.learning_keeps_syllables = false;
    try expectTop(try d.decodeParsed(toneless, .{ .user_lexicon = &learned }), "它是我");
}

test "word model changes path ranking only at positive weight" {
    const decoder = try Dec.init(h.tsv(
        \\ㄋㄧˇ|你|-5
        \\ㄋㄧˇ|妳|-6
    ));
    defer decoder.deinit();
    const baseline = try decoder.decodeParsed(try decoder.comp("su3"), .{});
    try expectTop(baseline, "你");
    try decoder.lex.setWordModel(&@import("../word_lm.zig").fixture);
    const zero = try decoder.decodeParsed(try decoder.comp("su3"), .{});
    try expectTop(zero, "你");
    try t.expectEqual(baseline[0].score, zero[0].score);
    decoder.lex.word_model_weight = 0.5;
    const modeled = try decoder.decodeParsed(try decoder.comp("su3"), .{});
    try expectTop(modeled, "妳");
}

test "positional pick matches raw input when its word repairs a dropped key" {
    const d = try Dec.init(h.tsv(
        \\ㄍㄨ|估|-1
        \\ㄔㄜ|車|-2
        \\ㄍㄨㄥ-ㄔㄜ|公車|-4
    ));
    defer d.deinit();
    const input = try d.comp("ej tk ");
    const top = (try d.decodeSegs(input, .{}))[0];
    try t.expectEqualStrings("估車", top.text);
    var pins = UserLexicon.init(t.allocator);
    defer pins.deinit();
    try pins.pin(.{ .text = "公車", .span = Range.of(0, 2), .score = -10 }, top);
    const picked = (try d.decodeSegs(input, .{ .locked = &pins }))[0];
    try t.expectEqualStrings("公車", picked.text);
    try t.expectEqual(@as(i32, 1), picked.repairs);
    // Picking repairs the reconstruction; the original missing-key evidence stays.
    try t.expectEqualStrings("ej", picked.syllables[0].keys);
}

test "sparse word model uses the same optional decoder contract" {
    const d = try Dec.init(h.tsv(
        \\ㄋㄧˇ|你|-5
        \\ㄋㄧˇ|妳|-6
    ));
    defer d.deinit();
    const before = try d.decodeParsed(try d.comp("su3"), .{});
    try d.lex.setWordModel(&@import("../sparse_lm.zig").fixture);
    const zero = try d.decodeParsed(try d.comp("su3"), .{});
    try t.expectEqual(before[0].score, zero[0].score);
    d.lex.word_model_weight = 0.5;
    try expectTop(try d.decodeParsed(try d.comp("su3"), .{}), "妳");
}

/// Every entry, base and user overlay included, carries its word-model ID.
fn expectModelIds(lex: *const @import("../lexicon.zig").Lexicon) !void {
    const m = lex.word_model.?;
    if (lex.entry_count > 0) {
        const lms = lex.entry_lm.?;
        try t.expectEqual(lex.entry_count, lms.len);
        for (0..lex.entry_count) |i| {
            try t.expectEqual(m.target(lex.baseEntryText(@intCast(i))), lms[i]);
        }
    }
    var it = lex.user_nodes.valueIterator();
    while (it.next()) |unode| {
        for (unode.entries.items) |e| try t.expectEqual(m.target(e.text), e.lm);
        if (unode.toneless_entries) |tl| for (tl.items) |e| try t.expectEqual(m.target(e.text), e.lm);
    }
}

test "word model IDs hold whichever of model and user dictionary comes first" {
    const rows = h.tsv(
        \\ㄋㄧˇ|你|-5
        \\ㄋㄧˇ|妳|-6
    );
    const toneless = "ㄋㄧ\t妳\t-5.5\n";
    const user_words = [_]@import("../lexicon.zig").UserWord{.{ .reading = "ㄋㄧˇ", .text = "妳", .weight = 0 }};
    for ([_]bool{ true, false }) |model_first| {
        const d = try Dec.initWith(rows, toneless);
        defer d.deinit();
        if (model_first) try d.lex.setWordModel(&@import("../sparse_lm.zig").fixture);
        try d.lex.applyUserDictionary(&user_words, &.{});
        if (!model_first) try d.lex.setWordModel(&@import("../sparse_lm.zig").fixture);
        try expectModelIds(d.lex);
        // Restoring the pristine entries keeps their IDs too.
        try d.lex.applyUserDictionary(&.{}, &.{});
        try expectModelIds(d.lex);
        try d.lex.applyUserDictionary(&user_words, &.{});
        try expectModelIds(d.lex);
    }
}

test "an adopted word model and its log memo decode like a copied model" {
    const rows = h.tsv(
        \\ㄋㄧˇ|你|-5
        \\ㄋㄧˇ|妳|-6
    );
    inline for (.{ &@import("../sparse_lm.zig").fixture, &@import("../sparse_lm.zig").fixture_v3, &@import("../word_lm.zig").fixture }) |model| {
        const copied = try Dec.init(rows);
        defer copied.deinit();
        try copied.lex.setWordModel(model);
        copied.lex.word_model_weight = 0.5;
        const adopted = try Dec.init(rows);
        defer adopted.deinit();
        const bytes = try t.allocator.dupe(u8, model);
        try adopted.lex.adoptWordModel(try @import("../word_model.zig").Table.parse(bytes), bytes);
        adopted.lex.word_model_weight = 0.5;
        // Several words in a row: each scores against the previous one.
        const input = "su3su3su3";
        const want = try copied.decodeParsed(try copied.comp(input), .{});
        const got = try adopted.decodeParsed(try adopted.comp(input), .{});
        try t.expectEqual(want.len, got.len);
        for (want, got) |w, g| {
            try t.expectEqualStrings(w.text, g.text);
            try t.expectEqual(w.score, g.score);
        }
        // Without the memo: the very same scores (it only skips recomputing).
        for (0..2) |_| {
            const cache = adopted.lex.word_model_cache;
            adopted.lex.word_model_cache = null;
            const plain = try adopted.decodeParsed(try adopted.comp(input), .{});
            adopted.lex.word_model_cache = cache;
            const memo = try adopted.decodeParsed(try adopted.comp(input), .{});
            for (plain, memo) |p, q| {
                try t.expectEqualStrings(p.text, q.text);
                try t.expectEqual(p.score, q.score);
            }
        }
    }
}

test "single-syllable decode, decodeSegments, and segmentOptions keep all homophones past 64" {
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(t.allocator);
    var last_buf: [4]u8 = undefined;
    var last: []const u8 = "";
    for (0..80) |i| {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(@intCast(0x4E00 + i), &buf);
        try rows.print(t.allocator, "ㄩˋ\t{s}\t-{d}.{d}\n", .{ buf[0..n], 5 + i / 10, i % 10 });
        if (i == 79) {
            @memcpy(last_buf[0..n], buf[0..n]);
            last = last_buf[0..n];
        }
    }
    try rows.appendSlice(t.allocator, "ㄋㄧˇ\t你\t-5.0\nㄋㄧˇ-ㄩˋ\t擬玉\t-6.0\n");

    const d = try Dec.init(rows.items);
    defer d.deinit();

    const one = try d.decodeParsed(try d.comp("m4"), .{});
    try t.expect(one.len >= 80);
    try t.expect(h.containsText(one, last));

    const segs = try d.decodeSegs(try d.comp("m4"), .{});
    try t.expect(segs.len >= 80);
    try t.expect(h.containsText(segs, last));

    var punct_comp = composition_mod.Composition{};
    defer punct_comp.deinit(d.a());
    _ = try punct_comp.appendLiteral(d.a(), "「");
    for ("m4") |c| _ = try punct_comp.append(d.a(), c);
    const with_punct = try d.decodeSegs(punct_comp, .{});
    try t.expect(with_punct.len >= 80);
    const last_with_punct = try std.fmt.allocPrint(d.a(), "「{s}", .{last});
    try t.expect(h.containsText(with_punct, last_with_punct));

    const opts = try d.lex.segmentOptions(d.a(), &.{d.syl("m", h.t4)}, Range.of(0, 1), false, false);
    try t.expectEqual(@as(usize, 80), opts.len);
    try t.expectEqualStrings(last, opts[79].text);
}

test "unbounded single-syllable Merger.best picks top candidate across tone variants and repairs" {
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(t.allocator);
    for (0..25) |i| {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(@intCast(0x4E00 + i), &buf);
        try rows.print(t.allocator, "ㄩ\t{s}\t-{d}.0\n", .{ buf[0..n], 8 + i });
    }
    try rows.appendSlice(t.allocator, "ㄩˋ\t玉\t-3.0\n");

    const d = try Dec.init(rows.items);
    defer d.deinit();

    // Pending `"m"` expands alphabetically ("ㄩ" before "ㄩˋ"), so "玉"
    // enters Merger after the 25 "ㄩ" entries; unbounded finish() must
    // still rank "玉" first with no duplicates.
    const cands = try d.lex.decodeComposition(d.a(), &.{}, "m", .{});
    try t.expectEqual(@as(usize, 27), cands.len);
    try t.expectEqualStrings("玉", cands[0].text);
}

test "multi-run decodeSegments with >64 candidates in first run still offers second-run alternatives" {
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(t.allocator);
    for (0..80) |i| {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(@intCast(0x4E00 + i), &buf);
        try rows.print(t.allocator, "ㄩˋ\t{s}\t-{d}.{d}\n", .{ buf[0..n], 5 + i / 10, i % 10 });
    }
    try rows.appendSlice(t.allocator, "ㄏㄠˇ\t好\t-4.0\nㄏㄠˇ\t恏\t-4.5\n");

    const d = try Dec.init(rows.items);
    defer d.deinit();

    var comp = composition_mod.Composition{};
    defer comp.deinit(d.a());
    for ("m4") |c| _ = try comp.append(d.a(), c);
    _ = try comp.appendLiteral(d.a(), "！");
    for ("cl3") |c| _ = try comp.append(d.a(), c);

    const out = try d.decodeSegs(comp, .{});
    try t.expect(h.containsText(out, "一！好"));
    try t.expect(h.containsText(out, "一！恏"));
}

test "unattested readings stay directly typeable without hijacking repairs, sub-slices, or touch" {
    const touch = @import("../touch.zig");
    const rows = h.tsv(
        \\# unattested|ㄥ|ㄤˇ|ㄊㄨㄢˇ
        \\ㄥ|鞥|-17.0
        \\ㄤˇ|軮|-17.0
        \\ㄤˋ|盎|-14.5
        \\ㄨㄛˇ|我|-4.0
        \\ㄩˋ|用|-5.0
        \\ㄨㄛˇ-ㄩˋ|我用|-3.0
        \\ㄝˋ|誒|-21.0
        \\ㄝˊ|耶|-7.0
        \\ㄊㄧㄢ|天|-5.0
        \\ㄊㄨㄢˊ|團|-6.0
        \\ㄒㄩㄝˊ|學|-5.0
        \\ㄕㄥ|生|-5.0
        \\ㄒㄩㄝˊ-ㄕㄥ|學生|-3.0
        \\
    );
    const d = try Dec.init(rows);
    defer d.deinit();

    // 1. Direct exact / standalone single-syllable toneless probe works.
    try expectTop(try d.decodeParsed(try d.comp(";3"), .{}), "軮");
    try expectTop(try d.decodeParsed(try d.comp("/ "), .{}), "鞥");
    try expectTop(try d.decodeSegs(try d.comp("/"), .{}), "鞥");

    // 2. Unattested readings do not enter tone tolerance, repairs, or slotReorderable.
    const tone_alts = try d.lex.alternatives(d.a(), d.syl(";", h.t4), false, true);
    try t.expectEqual(@as(usize, 1), tone_alts.len);
    try t.expectEqualStrings("ㄤˋ", d.lex.readingName(tone_alts[0].reading));

    const repair_alts = try d.lex.alternatives(d.a(), d.syl(";", h.t2), true, false);
    for (repair_alts) |opt| {
        try t.expect(!std.mem.eql(u8, d.lex.readingName(opt.reading), "ㄤˇ"));
    }
    try t.expect(!try d.lex.slotReorderable(d.a(), d.syl(";", h.t3), false));

    // 3. Sub-slice `"/"` in `"ji/m4"` does not hijack multi-syllable decode.
    try expectTop(try d.decodeSegs(try d.comp("ji/m4"), .{}), "我用");

    // 4. Low-scored attested heterophone (not in `# unattested`) remains attested.
    const heterophone_alts = try d.lex.alternatives(d.a(), d.syl(",", h.t2), false, true);
    var saw_e4 = false;
    for (heterophone_alts) |opt| {
        if (std.mem.eql(u8, d.lex.readingName(opt.reading), "ㄝˋ")) saw_e4 = true;
    }
    try t.expect(saw_e4);

    // 5. Touch sub-slice `"/"` in `"vm,yv/"` does not emit unattested `ㄥ`.
    const vm_yv = try d.a().alloc(touch.Hypothesis, 6);
    for ("vm,yv/", 0..) |ch, i| {
        const pos = for (touch.positions) |p| {
            if (p.key == ch) break p;
        } else unreachable;
        vm_yv[i] = touch.hypothesis(pos.surface, pos.x, pos.y).?;
    }
    const touch_cands = try touch.decode(d.lex, d.a(), vm_yv, .{ .spatial = false });
    try t.expect(touch_cands.len > 0);
    for (touch_cands) |tc| {
        try t.expect(std.mem.indexOf(u8, tc.sentence.text, "鞥") == null);
    }

    // 6. Touch spatial neighbor combo (`wu0` near `wj0`) omits unattested `ㄊㄨㄢˇ`.
    const wu0 = try d.a().alloc(touch.Hypothesis, 3);
    for ("wu0", 0..) |ch, i| {
        const pos = for (touch.positions) |p| {
            if (p.key == ch) break p;
        } else unreachable;
        wu0[i] = touch.hypothesis(pos.surface, pos.x, pos.y).?;
    }
    const spatial_cands = try touch.decode(d.lex, d.a(), wu0, .{ .spatial = true });
    for (spatial_cands) |tc| {
        for (tc.sentence.syllables) |s| {
            var buf: [32]u8 = undefined;
            try t.expect(!std.mem.eql(u8, s.reading(&buf), "ㄊㄨㄢˇ"));
        }
    }
}

const cut_rows = h.tsv(
    \\ㄧㄢˊ|言|-4
    \\ㄧㄢˊ|嚴|-8
    \\ㄧㄢˊ-ㄈㄨˋ|嚴復|-5
    \\ㄈㄨˋ-ㄏㄜˊ|復合|-6
    \\ㄏㄜˊ-ㄐㄧˊ|合輯|-5
    \\ㄐㄧˊ|集|-4
    \\ㄐㄧˊ|輯|-9
    \\
);

test "a pick keeps the shown text before it and lets the text after it re-decode" {
    const d = try Dec.init(cut_rows);
    defer d.deinit();
    const input = try d.comp("u06zj4ck6ru6");
    const top = (try d.decodeSegs(input, .{}))[0];
    try t.expectEqualStrings("嚴復合輯", top.text);
    // Picking 復合 cuts both shown words: 嚴 (before the pick) stays,
    // 輯 (after it) re-decodes; on its own 言 would win syllable 0.
    var pins = UserLexicon.init(t.allocator);
    defer pins.deinit();
    try pins.pin(.{ .text = "復合", .span = Range.of(1, 3), .score = -6 }, top);
    const picked = (try d.decodeSegs(input, .{ .locked = &pins }))[0];
    try t.expectEqualStrings("嚴復合集", picked.text);
    // The kept 嚴 holds the text but is not learned as the typist's choice.
    for (try user_lexicon.learnedWords(d.a(), picked, &pins, null)) |w| try t.expect(!std.mem.eql(u8, w.text, "嚴"));
}

test "a mapped word model decodes like a copied one" {
    const storage = @import("../storage.zig");
    const fixture = &@import("../sparse_lm.zig").fixture;
    var tmp = try h.TmpPath.init(t.allocator, "word_model.bin");
    defer tmp.deinit();
    defer t.allocator.free(tmp.path);
    var threaded: std.Io.Threaded = .init_single_threaded;
    try tmp.tmp.dir.writeFile(threaded.io(), .{ .sub_path = "word_model.bin", .data = fixture });
    const mapped = storage.mapBytes(threaded.io(), tmp.path) orelse
        return if (storage.can_map) error.TestUnexpectedResult else error.SkipZigTest;
    const rows = h.tsv(
        \\ㄋㄧˇ|你|-5
        \\ㄋㄧˇ|妳|-6
    );
    const copied = try Dec.init(rows);
    defer copied.deinit();
    try copied.lex.setWordModel(fixture);
    const d = try Dec.init(rows);
    defer d.deinit();
    try d.lex.adoptMappedWordModel(try @import("../word_model.zig").Table.parse(mapped), mapped);
    try expectModelIds(d.lex);
    copied.lex.word_model_weight = 0.5;
    d.lex.word_model_weight = 0.5;
    const want = try copied.decodeParsed(try copied.comp("su3"), .{});
    const got = try d.decodeParsed(try d.comp("su3"), .{});
    try t.expectEqualStrings(want[0].text, got[0].text);
    try t.expectEqual(want[0].score, got[0].score);
}

test "trigram rerank flips candidate order, respects before context, and ignores absent/malformed files" {
    const trigram = @import("../trigram_lm.zig");
    const storage = @import("../storage.zig");
    const rows = h.tsv(
        \\ㄨㄛˇ|我|-3
        \\ㄑㄩˋ|去|-3
        \\ㄉㄚˇ|答|-3
        \\ㄉㄚˇ|打|-3.2
    );
    const vocab = &[_][]const u8{ "<s>", "</s>", "<unk>", "我", "去", "答", "打" };
    // Bigram prefers 答 after 去 (0.6 vs 0.1), matching lexicon order (我去答 > 我去打).
    const bigrams = &[_]trigram.TestBigram{
        .{ .h = "去", .w = "答", .direct = 0.6 },
        .{ .h = "去", .w = "打", .direct = 0.1 },
    };
    // Trigram (我, 去) -> 打 overrides bigram and flips 我去答 -> 我去打.
    const trigrams = &[_]trigram.TestTrigram{
        .{ .w1 = "我", .w2 = "去", .w3 = "打", .direct = 0.85 },
    };
    const bi_only = try trigram.buildTestFixture(t.allocator, vocab, bigrams, &.{}, false);
    defer t.allocator.free(bi_only);
    const with_tri = try trigram.buildTestFixture(t.allocator, vocab, bigrams, trigrams, false);
    defer t.allocator.free(with_tri);

    const base = try Dec.init(rows);
    defer base.deinit();
    try base.lex.setWordModel(bi_only);
    base.lex.word_model_weight = 0.5;
    const base_cands = try base.decodeSegs(try base.comp("ji3fm4283"), .{});
    try t.expectEqualStrings("我去答", base_cands[0].text);

    // Unified MSTL word_model flips to 我去打.
    const unified = try Dec.init(rows);
    defer unified.deinit();
    try unified.lex.setWordModel(with_tri);
    unified.lex.word_model_weight = 0.5;
    const uni_cands = try unified.decodeSegs(try unified.comp("ji3fm4283"), .{});
    try t.expectEqualStrings("我去打", uni_cands[0].text);

    // Separate rerank_model over a bigram word_model produces the same flip.
    const split = try Dec.init(rows);
    defer split.deinit();
    try split.lex.setWordModel(bi_only);
    try split.lex.setRerankModel(with_tri);
    split.lex.word_model_weight = 0.5;
    const split_cands = try split.decodeSegs(try split.comp("ji3fm4283"), .{});
    try t.expectEqualStrings("我去打", split_cands[0].text);
    try t.expectApproxEqAbs(uni_cands[0].score, split_cands[0].score, 1e-12);

    // Committed left context (`before = .word`) feeds the trigram history:
    // typing 去打 after committed 我 triggers (我, 去) -> 打.
    const after_commit = try unified.decodeSegs(try unified.comp("fm4283"), .{ .before = .{ .word = "我" } });
    try t.expectEqualStrings("去打", after_commit[0].text);
    const no_commit = try unified.decodeSegs(try unified.comp("fm4283"), .{});
    try t.expectEqualStrings("去答", no_commit[0].text);

    // Absent or malformed MSTL leaves decoding untouched.
    const untouched = try Dec.init(rows);
    defer untouched.deinit();
    const before_bad = try untouched.decodeSegs(try untouched.comp("ji3fm4283"), .{});
    try t.expectError(error.BadTrigramModel, untouched.lex.setWordModel("MSTL\x01garbage"));
    try t.expectError(error.BadTrigramModel, untouched.lex.setRerankModel("MSTL\x01garbage"));
    var tmp = try h.TmpPath.init(t.allocator, "missing_trigram.bin");
    defer tmp.deinit();
    defer t.allocator.free(tmp.path);
    var threaded: std.Io.Threaded = .init_single_threaded;
    try t.expect(storage.mapBytes(threaded.io(), tmp.path) == null);
    const after_bad = try untouched.decodeSegs(try untouched.comp("ji3fm4283"), .{});
    try t.expectEqualStrings(before_bad[0].text, after_bad[0].text);
    try t.expectEqual(before_bad[0].score, after_bad[0].score);
}

test "trigram rerank never promotes a repaired candidate above a cleaner top-1" {
    const trigram = @import("../trigram_lm.zig");
    // Typing 我去答 with exact 4th tone on ㄉㄚˋ: 答 (ㄉㄚˋ) is clean, 打 (ㄉㄚˇ) requires a tone repair.
    const rows = h.tsv(
        \\ㄨㄛˇ|我|-3
        \\ㄑㄩˋ|去|-3
        \\ㄉㄚˋ|大|-4
        \\ㄉㄚˇ|打|-3
    );
    const vocab = &[_][]const u8{ "<s>", "</s>", "<unk>", "我", "去", "大", "打" };
    const bigrams = &[_]trigram.TestBigram{
        .{ .h = "去", .w = "大", .direct = 0.2 },
        .{ .h = "去", .w = "打", .direct = 0.2 },
    };
    // Huge trigram bonus for (我, 去) -> 打, while 大 gets almost nothing.
    const trigrams = &[_]trigram.TestTrigram{
        .{ .w1 = "我", .w2 = "去", .w3 = "打", .direct = 0.99 },
    };
    const model = try trigram.buildTestFixture(t.allocator, vocab, bigrams, trigrams, false);
    defer t.allocator.free(model);

    const d = try Dec.init(rows);
    defer d.deinit();
    try d.lex.setWordModel(model);
    d.lex.word_model_weight = 0.5;
    const cands = try d.decodeSegs(try d.comp("ji3fm4284"), .{});
    try t.expectEqualStrings("我去大", cands[0].text);
    try t.expectEqual(@as(i32, 0), cands[0].repairs);
}

test "OOV words keep lexicon score instead of inheriting <unk> mass" {
    const trigram = @import("../trigram_lm.zig");
    // In-vocab 常 has score -5 and small LM prob; rare OOV 㕞 has score -15.
    // Even if <unk> carries large aggregate mass, 㕞 must not overtake 常.
    const rows = h.tsv(
        \\ㄔㄤˊ|常|-5
        \\ㄔㄤˊ|㕞|-15
    );
    const vocab = &[_][]const u8{ "<s>", "</s>", "<unk>", "常" };
    const bigrams = &[_]trigram.TestBigram{
        .{ .h = "<s>", .w = "常", .direct = 0.01 },
    };
    const model = try trigram.buildTestFixture(t.allocator, vocab, bigrams, &.{}, false);
    defer t.allocator.free(model);

    const d = try Dec.init(rows);
    defer d.deinit();
    try d.lex.setWordModel(model);
    d.lex.word_model_weight = 0.8;
    const cands = try d.decodeSegs(try d.comp("t;6"), .{});
    try t.expectEqualStrings("常", cands[0].text);
    // OOV entry retains its exact lexicon score (-15 - word_penalty).
    for (cands) |c| {
        if (std.mem.eql(u8, c.text, "㕞")) {
            try t.expectApproxEqAbs(@as(f64, -15.0), c.score, 1e-9);
        }
    }
}

test "toned clean single-syllable cap admits homophones past rank 4 with a word model" {
    const trigram = @import("../trigram_lm.zig");
    const rows = h.tsv(
        \\ㄏㄣˇ|很|-4
        \\ㄐㄧˊ|及|-5
        \\ㄐㄧˊ|即|-5.1
        \\ㄐㄧˊ|集|-5.2
        \\ㄐㄧˊ|級|-5.3
        \\ㄐㄧˊ|極|-5.4
        \\ㄐㄧˊ|吉|-5.5
        \\ㄐㄧˊ|急|-5.6
    );
    const vocab = &[_][]const u8{ "<s>", "</s>", "<unk>", "很", "及", "即", "集", "級", "極", "吉", "急" };
    const bigrams = &[_]trigram.TestBigram{
        .{ .h = "很", .w = "急", .direct = 0.9 },
    };
    const model = try trigram.buildTestFixture(t.allocator, vocab, bigrams, &.{}, false);
    defer t.allocator.free(model);

    const d = try Dec.init(rows);
    defer d.deinit();
    try d.lex.setWordModel(model);
    d.lex.word_model_weight = 0.5;
    const cands = try d.decodeSegs(try d.comp("cp3ru6"), .{});
    try t.expectEqualStrings("很急", cands[0].text);
}

test "right-boundary <latin> rerank flips before Latin without lowering the run top score" {
    const trigram = @import("../trigram_lm.zig");
    const rows = h.tsv(
        \\ㄓㄜˋ|這|-4
        \\ㄊㄞˋ|太|-4.5
        \\ㄊㄞˊ|台|-5.0
    );
    const vocab = &[_][]const u8{ "<s>", "</s>", "<unk>", "<latin>", "這", "太", "台" };
    const bigrams = &[_]trigram.TestBigram{
        .{ .h = "這", .w = "太", .direct = 0.35 },
        .{ .h = "這", .w = "台", .direct = 0.25 },
        .{ .h = "台", .w = "<latin>", .direct = 0.8 },
        .{ .h = "太", .w = "<latin>", .direct = 0.01 },
    };
    const trigrams = &[_]trigram.TestTrigram{
        .{ .w1 = "這", .w2 = "台", .w3 = "<latin>", .direct = 0.9 },
    };
    const model = try trigram.buildTestFixture(t.allocator, vocab, bigrams, trigrams, false);
    defer t.allocator.free(model);

    const d = try Dec.init(rows);
    defer d.deinit();
    try d.lex.setWordModel(model);
    d.lex.word_model_weight = 0.5;
    // Without Latin right boundary, toneless ㄓㄜ ㄊㄞ prefers 這太.
    const plain = try d.decodeSegs(try d.comp("5kw9"), .{});
    try t.expectEqualStrings("這太", plain[0].text);
    // Immediately before Latin ("Mac"), right-boundary <latin> flips to 這台
    // while keeping the run's top score identical to the un-penalized run.
    const before_latin = try d.decodeSegs(try d.comp("5kw9"), .{ .after = .latin });
    try t.expectEqualStrings("這台", before_latin[0].text);
    try t.expectApproxEqAbs(plain[0].score, before_latin[0].score, 1e-12);
}
