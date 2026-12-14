//! Typos that used to leave the intended text out of reach (issue #142):
//! the recovery lane keeps typo readings one pick away, and live
//! conversion stops leaving a typo raw.

const std = @import("std");
const t = std.testing;
const h = @import("harness.zig");
const Dec = h.Dec;
const Harness = h.Harness;
const Candidate = h.Candidate;

fn indexOf(result: []const Candidate, text: []const u8) ?usize {
    for (result, 0..) |c, i| if (std.mem.eql(u8, c.text, text)) return i;
    return null;
}

// ㄗㄣˇ ㄇㄜ˙ ㄅㄢˋ with a stray ㄟ (o, next to ㄢ on 0) reads 怎麼北岸.
const stray_rows = h.tsv(
    \\ㄗㄣˇ|怎|-8
    \\ㄇㄜ˙|麼|-5
    \\ㄗㄣˇ-ㄇㄜ˙|怎麼|-6
    \\ㄗㄣˇ-ㄇㄜ˙-ㄅㄢˋ|怎麼辦|-7
    \\ㄅㄢˋ|辦|-7
    \\ㄅㄟˇ|北|-6
    \\ㄢˋ|岸|-8
    \\ㄅㄟˇ-ㄢˋ|北岸|-9
    \\
);

test "a stray key that spells valid syllables stays one pick away" {
    const d = try Dec.init(stray_rows);
    defer d.deinit();
    const input = try d.comp("ypak1o0");
    const plain = try d.decodeParsed(input, .{ .recover = false });
    try t.expectEqualStrings("怎麼北岸", plain[0].text);
    try t.expect(indexOf(plain, "怎麼辦") == null);

    const result = try d.decodeParsed(input, .{});
    // The exact reading still comes first; the repair is the next pick.
    try t.expectEqualStrings("怎麼北岸", result[0].text);
    const at = indexOf(result, "怎麼辦") orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(usize, 1), at);
    try t.expect(result[at].recovered and result[at].repairs > 0);
    try t.expect(!result[0].recovered);
}

// ㄅ (1) for ㄉ (2): 比方 is a word too, so nothing looked wrong.
const neighbor_rows = h.tsv(
    \\ㄅㄧˇ|比|-6
    \\ㄉㄧˋ|地|-6
    \\ㄈㄤ|方|-6
    \\ㄅㄧˇ-ㄈㄤ|比方|-9
    \\ㄉㄧˋ-ㄈㄤ|地方|-2
    \\
);

test "a neighbor key that spells another word stays one pick away and never wins" {
    const d = try Dec.init(neighbor_rows);
    defer d.deinit();
    const input = try d.comp("1uz;");
    try t.expect(indexOf(try d.decodeParsed(input, .{ .recover = false }), "地方") == null);
    const result = try d.decodeParsed(input, .{});
    // 地方 is far more common, and with the repair cost scores above 比方;
    // the lane still places it below the exact reading.
    try t.expectEqualStrings("比方", result[0].text);
    try t.expectEqual(@as(?usize, 1), indexOf(result, "地方"));
    try t.expect(result[1].score < result[0].score);
}

test "the lane needs fuzzy repair and keeps the clean candidates" {
    const d = try Dec.init(neighbor_rows);
    defer d.deinit();
    const input = try d.comp("1uz;");
    try t.expect(indexOf(try d.decodeParsed(input, .{ .fuzzy = false }), "地方") == null);
    // Every candidate of the plain decode survives, in the same order.
    const plain = try d.decodeParsed(input, .{ .recover = false });
    const result = try d.decodeParsed(input, .{});
    var kept: usize = 0;
    for (result) |c| {
        if (c.recovered) continue;
        try t.expectEqualStrings(plain[kept].text, c.text);
        kept += 1;
    }
    try t.expectEqual(plain.len, kept);
}

const live_rows = h.tsv(
    \\ㄍㄜˋ|個|-5
    \\ㄖㄣˊ|人|-5
    \\ㄍㄜˋ-ㄖㄣˊ|個人|-4
    \\ㄍㄨˇ|古|-7
    \\ㄏㄜ|喝|-7
    \\
);

test "live conversion reads a typo in the first syllable instead of leaving the run raw" {
    const d = try Dec.init(live_rows);
    defer d.deinit();
    const cut = struct {
        fn at(dd: *Dec, keys: []const u8) !usize {
            return dd.lex.livePendingCut(dd.a(), keys, true, true);
        }
    }.at;
    // ㄍㄛㄖㄣ: ㄛ (i) for ㄜ (k), its neighbor.
    try t.expectEqual(@as(usize, 4), try cut(d, "eibp"));
    try t.expectEqual(@as(usize, 0), try d.lex.livePendingCut(d.a(), "eibp", false, true));
    // A dropped extra key also counts: ㄍㄌㄜ (x is a stray) reads ㄍㄜ.
    try t.expectEqual(@as(usize, 5), try cut(d, "exkbp"));
    // 注音文 stays raw: no edit reads ㄏㄏㄏㄏ, and ㄍㄛㄛㄛ is stretched
    // (ㄍㄛ alone would read as ㄍㄜ).
    try t.expectEqual(@as(usize, 0), try cut(d, "cccc"));
    try t.expectEqual(@as(usize, 0), try cut(d, "eiiibp"));
}

test "a tail that cannot grow into a syllable converts with the run" {
    const d = try Dec.init(live_rows);
    defer d.deinit();
    const cut = struct {
        fn at(dd: *Dec, keys: []const u8) !usize {
            return dd.lex.livePendingCut(dd.a(), keys, true, true);
        }
    }.at;
    // ㄍ after 個人 may still become ㄍㄨ: it stays raw.
    try t.expectEqual(@as(usize, 4), try cut(d, "ekbpe"));
    // ㄍㄩ starts no reading but is ㄍㄨ with ㄩ (m) for its neighbor ㄨ (j).
    try t.expectEqual(@as(usize, 6), try cut(d, "ekbpem"));
    try t.expectEqual(@as(usize, 4), try d.lex.livePendingCut(d.a(), "ekbpem", false, true));
    // ㄏㄏ is 注音文 after the words, not a typo: no single edit reads it.
    try t.expectEqual(@as(usize, 4), try cut(d, "ekbpcc"));
}

test "the session converts a first-syllable typo and commits the reading" {
    const s = try Harness.init(live_rows);
    defer s.deinit();
    try s.typed("eibp");
    try s.expectPreedit("個人");
    try t.expectEqualStrings("個人", (try s.enter()).commit.?);
}

test "Shift after a run that repair converted still reads the keys as English" {
    const s = try Harness.init(live_rows);
    defer s.deinit();
    try s.typed("eibp");
    try s.expectPreedit("個人");
    _ = try s.tapShift(10);
    try s.expectPreedit("eibp");
}

test "tone-mismatch repair does not block neighbor edit on an invalid syllable" {
    // ㄊㄥˊ exists, so ㄊㄥˋ (w/4) gets a tone-mismatch option (cost 5), yet
    // ㄊㄥˋ itself has no exact reading; neighbor 2 (ㄉ) -> ㄉㄥˋ must still
    // be explored so ㄉㄥˋ-ㄓㄨㄛ (凳桌) rescues the typo.
    const d = try Dec.init(h.tsv(
        \\ㄊㄥˊ|疼|-6
        \\ㄉㄥˋ|凳|-6
        \\ㄓㄨㄛ|桌|-6
        \\ㄉㄥˋ-ㄓㄨㄛ|凳桌|-2
        \\
    ));
    defer d.deinit();
    const res = try d.decodeParsed(try d.comp("w/45ji "), .{});
    try t.expectEqualStrings("凳桌", res[0].text);
    try t.expectEqual(@as(i32, 1), res[0].repairs);
}

test "atomic invalid syllable repairs alongside a clean split without shortening partial tones" {
    // u-6 (ㄧㄦˊ) can split into ㄧ + ㄦˊ, yet keeping atomic u-6 lets neighbor
    // repair (`-` -> `0`) recover 延伸. Conversely, partial-tone gu83 (ㄕ + ㄧㄚˇ)
    // must keep both syllables (是亞) rather than deleting ㄕ to yield 亞.
    const d = try Dec.init(h.tsv(
        \\ㄧ|一|-4
        \\ㄦˊ|而|-5
        \\ㄧㄢˊ|延|-6
        \\ㄕㄣ|伸|-6
        \\ㄧㄢˊ-ㄕㄣ|延伸|-1
        \\ㄕˋ|是|-3
        \\ㄧㄚˇ|亞|-5
        \\ㄕˋ-ㄧㄚˇ|是亞|-7
        \\
    ));
    defer d.deinit();
    const typo = try d.decodeParsed(try d.comp("u-6gp "), .{});
    try t.expectEqualStrings("延伸", typo[0].text);
    const partial = try d.decodeParsed(try d.comp("gu83"), .{});
    try t.expectEqualStrings("是亞", partial[0].text);
}

test "calibrated recovery promotion requires a word model, >=3 syllables, and margin" {
    const rows = h.tsv(
        \\ㄅㄧˋ|必|-12
        \\ㄉㄧˋ|地|-12
        \\ㄈㄤ|方|-12
        \\ㄏㄠˇ|好|-4
        \\ㄅㄧˋ-ㄈㄤ|必方|-14
        \\ㄉㄧˋ-ㄈㄤ|地方|-1
        \\ㄉㄧˋ-ㄈㄤ-ㄏㄠˇ|地方好|-1
        \\
    );
    const d = try Dec.init(rows);
    defer d.deinit();
    // Without a word model, 3-syllable valid-reading typo stays below exact clean reading.
    const no_lm = try d.decodeParsed(try d.comp("1u4z; cl3"), .{});
    try t.expectEqualStrings("必方好", no_lm[0].text);
    try t.expectEqual(@as(?usize, 1), indexOf(no_lm, "地方好"));

    try d.lex.setWordModel(&@import("../word_lm.zig").fixture);
    d.lex.word_model_weight = 0.5;
    // 2-syllable input stays guarded even with a word model.
    const short = try d.decodeParsed(try d.comp("1u4z; "), .{});
    try t.expectEqualStrings("必方", short[0].text);
    try t.expectEqual(@as(?usize, 1), indexOf(short, "地方"));

    // 3-syllable input promotes when clearing recover_promote_margin, and stays #2 above it.
    const promoted = try d.decodeParsed(try d.comp("1u4z; cl3"), .{});
    try t.expectEqualStrings("地方好", promoted[0].text);
    try t.expectEqual(@as(i32, 1), promoted[0].repairs);
    d.lex.recover_promote_margin = std.math.inf(f64);
    const guarded = try d.decodeParsed(try d.comp("1u4z; cl3"), .{});
    try t.expectEqualStrings("必方好", guarded[0].text);
    try t.expectEqual(@as(?usize, 1), indexOf(guarded, "地方好"));
}

test "toneless slip recovery promotes shorter-by-1 joins and isolated slot completions, gated by slip_recovery" {
    const rows = h.tsv(
        \\ㄅ|不|-12
        \\ㄅㄟ|北|-12
        \\ㄢ|岸|-12
        \\ㄅㄢ|辦|-1
        \\ㄗㄜ|這|-10
        \\ㄗㄣ|怎|-10
        \\ㄇㄜ|麼|-10
        \\ㄏㄠ|好|-10
        \\ㄋㄜ|呢|-10
        \\ㄉㄜ|的|-10
        \\ㄗㄣ-ㄇㄜ|怎麼|-1
        \\ㄅㄢ-ㄉㄜ|辦的|-1
        \\ㄏㄠ-ㄋㄜ|好呢|-1
        \\ㄅㄟ-ㄢ|北岸|-12
        \\
    );
    const d = try Dec.init(rows);
    defer d.deinit();
    try d.lex.setWordModel(&@import("../word_lm.zig").fixture);
    d.lex.word_model_weight = 0.5;

    // 6-syllable bare run with a stray `ㄟ` turning 怎麼辦的好呢 into 怎麼北岸的好呢:
    // shorter-by-1 join recovery promotes when slip_recovery is ON, stays below top-1 when OFF.
    const stray_input = try d.comp("ypak1o02kclsk");
    const on_stray = try d.decodeParsed(stray_input, .{});
    try t.expectEqualStrings("怎麼辦的好呢", on_stray[0].text);
    try t.expect(on_stray[0].recovered);

    d.lex.slip_recovery = false;
    const off_stray = try d.decodeParsed(stray_input, .{});
    try t.expect(!off_stray[0].recovered);
    try t.expect(indexOf(off_stray, "怎麼辦的好呢") != null);
    try t.expect(indexOf(off_stray, "怎麼辦的好呢").? > 0);
    d.lex.slip_recovery = true;

    // 5-syllable bare run with a dropped final (`ㄅ` instead of `ㄅㄢ` in 怎麼辦的好):
    // isolated-word slotCompletions rescues 怎麼辦的好 when slip_recovery is ON, absent when OFF.
    const del_input = try d.comp("ypak12kcl");
    const on_del = try d.decodeParsed(del_input, .{});
    try t.expectEqualStrings("怎麼辦的好", on_del[0].text);
    try t.expect(on_del[0].recovered);

    d.lex.slip_recovery = false;
    const off_del = try d.decodeParsed(del_input, .{});
    try t.expect(!off_del[0].recovered);
    try t.expect(indexOf(off_del, "怎麼辦的好") == null);
}
