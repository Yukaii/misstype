//! Port of tests/MisstypeCoreTests/InputSessionTests.swift: replayable key
//! traces through the platform-neutral session, the rules every adapter
//! (IMK, fcitx5) inherits.

const std = @import("std");
const t = std.testing;
const h = @import("harness.zig");
const session_mod = @import("../session.zig");
const keybindings = @import("../keybindings.zig");
const Harness = h.Harness;
const Range = h.Range;
const expectRes = h.expectRes;

const learning_lexicon = h.tsv(
    \\ㄋㄧˇ|你|-5
    \\ㄏㄠˇ|好|-5
    \\ㄏㄠˇ|郝|-9
    \\ㄋㄧˇ-ㄏㄠˇ|你好|-3
    \\
);

/// 10 homophones of ㄋㄧˇ: two pages (8 + 2) in the focused list.
fn homophoneSession() !*Harness {
    const rows = try h.homophones(t.allocator, "ㄋㄧˇ", &h.ten_ni);
    defer t.allocator.free(rows);
    const s = try Harness.init(rows);
    errdefer s.deinit();
    try s.typed("su3");
    return s;
}

fn expectRanges(want: []const Range, got: []const Range) !void {
    try t.expectEqual(want.len, got.len);
    for (want, got) |w, g| try t.expect(w.eql(g));
}

test "typing converts live and Return commits the preview" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    for (try s.typeKeys("su3cl3")) |r| {
        try t.expect(r.consumed);
        try t.expect(r.commit == null);
    }
    try s.expectPreedit("你好");
    try t.expectEqual(@as(u32, 2), (try s.view()).caret);
    try s.expectRaw("ㄋㄧˇㄏㄠˇ");
    try expectRes(.{ .consumed = true, .commit = "你好" }, try s.enter());
    const v = try s.view();
    try t.expectEqualStrings("", v.preedit);
    try t.expectEqual(@as(u32, 0), v.caret);
    try t.expectEqual(@as(usize, 0), v.candidates.len);
    try t.expect(!v.shows_candidates);
}

test "an empty composition passes keys through" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try expectRes(.{ .consumed = false }, try s.enter());
    try expectRes(.{ .consumed = false }, try s.backspace());
    try expectRes(.{ .consumed = false }, try s.key(.left, 0, "\u{F702}"));
    // Space is inserted by the IME itself (never a tone without keys).
    try expectRes(.{ .consumed = true, .commit = " " }, try s.space());
}

test "backspace edits without committing" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3cl3");
    try expectRes(.{ .consumed = true }, try s.backspace());
    try s.expectPreedit("你");
    try s.typed("cl");
    try expectRes(.{ .consumed = true }, try s.key(.backspace, h.command, "\x7f"));
    try s.expectPreedit("");
    try s.expectRaw("");
}

test "tab selects and selection keys pick then learn" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    var v = try s.view();
    try t.expect(v.shows_candidates);
    try t.expect(!v.keys_active);
    // One page: Tab arms the selection keys without moving the highlight.
    try expectRes(.{ .consumed = true }, try s.tab());
    v = try s.view();
    try t.expectEqual(@as(usize, 0), v.selected);
    try t.expect(v.keys_active);
    // Home-row "d" is slot 2 in selection mode (it types ㄎ elsewhere).
    try expectRes(.{ .consumed = true }, try s.chr("d", 0, "d"));
    v = try s.view();
    try t.expectEqualStrings("尼", v.preedit);
    try t.expect(!v.keys_active);
    const r = try s.enter();
    try t.expectEqualStrings("尼", r.commit.?);
    try t.expectEqual(@as(usize, 1), s.engine.user_lexicon.count());
}

test "the panel stays closed until selection when auto-show is off" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().auto_show_candidates = false;
    try s.typed("su3");
    try t.expect(!(try s.view()).shows_candidates);
    try expectRes(.{ .consumed = true }, try s.tab());
    const v = try s.view();
    try t.expect(v.shows_candidates);
    try t.expect(v.keys_active);
    // Esc leaves selection and the panel closes again.
    _ = try s.escape();
    try t.expect(!(try s.view()).shows_candidates);
}

test "arrows and the symbol menu open the panel when auto-show is off" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().auto_show_candidates = false;
    try s.typed("su3");
    try expectRes(.{ .consumed = true }, try s.key(.down, 0, "\u{F701}"));
    var v = try s.view();
    try t.expect(v.shows_candidates);
    try t.expectEqual(@as(usize, 1), v.selected);
    _ = try s.escape();
    try expectRes(.{ .consumed = true }, try s.key(.up, 0, "\u{F700}"));
    try t.expect((try s.view()).shows_candidates);
    _ = try s.escape();
    _ = try s.escape();
    try s.typed("su3");
    _ = try s.chr(",", h.shift, "<");
    try t.expect(!(try s.view()).shows_candidates);
    _ = try s.tab();
    v = try s.view();
    try t.expect(v.shows_candidates);
    try t.expect(v.keys_active);
}

test "arrows still open the list after space then backspace" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    var before: std.ArrayList([]const u8) = .empty;
    for ((try s.view()).candidates) |c| try before.append(s.scratch.allocator(), try s.scratch.allocator().dupe(u8, c));
    _ = try s.space();
    _ = try s.backspace();
    try s.expectCandidates(before.items);
    try expectRes(.{ .consumed = true }, try s.key(.down, 0, "\u{F701}"));
    try t.expect((try s.view()).keys_active);
}

test "Return confirms the selection before committing when enabled" {
    {
        const s = try Harness.init(h.nihao);
        defer s.deinit();
        s.settings().return_confirms_selection = true;
        try s.typed("su3");
        _ = try s.key(.down, 0, "\u{F701}");
        try s.expectPreedit("妳");
        try expectRes(.{ .consumed = true }, try s.enter());
        try t.expect(!(try s.view()).keys_active);
        try s.expectPreedit("妳");
        try t.expectEqualStrings("妳", (try s.enter()).commit.?);
    }
    {
        // Without a selection Return still commits at once.
        const plain = try Harness.init(h.nihao);
        defer plain.deinit();
        plain.settings().return_confirms_selection = true;
        try plain.typed("su3");
        try t.expectEqualStrings("你", (try plain.enter()).commit.?);
    }
    {
        // Symbol menu: Return accepts the stepped mark, the next one commits.
        const menu = try Harness.init(h.nihao);
        defer menu.deinit();
        menu.settings().return_confirms_selection = true;
        try menu.typed("su3");
        _ = try menu.chr(",", h.shift, "<");
        _ = try menu.key(.down, 0, "\u{F701}");
        try expectRes(.{ .consumed = true }, try menu.enter());
        try t.expectEqualStrings("你、", (try menu.enter()).commit.?);
    }
}

test "Return commits at once when confirm is off" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    _ = try s.key(.down, 0, "\u{F701}");
    try t.expectEqualStrings("妳", (try s.enter()).commit.?);
}

test "a selection key picks from the second page in a sentence" {
    // Homophones past the decoder's per-node cap (page 2 of the picker)
    // must still win once picked; they used to be pinned but unreachable.
    const rows = try h.homophones(t.allocator, "ㄋㄧˇ", &h.ten_ni);
    defer t.allocator.free(rows);
    const all = try std.mem.concat(t.allocator, u8, &.{ rows, "ㄏㄠˇ\t好\t-5\n" });
    defer t.allocator.free(all);
    const s = try Harness.init(all);
    defer s.deinit();
    try s.typed("su3cl3");
    _ = try s.key(.left, 0, null);
    _ = try s.key(.left, 0, null);
    for (0..8) |_| _ = try s.down();
    try t.expectEqual(@as(usize, 8), (try s.view()).selected);
    try t.expect((try s.chr("a", 0, "a")).consumed);
    try s.expectPreedit("溺好");
}

test "page keys flip pages keeping the row" {
    const s = try homophoneSession();
    defer s.deinit();
    try expectRes(.{ .consumed = true }, try s.key(.page_down, 0, null));
    var v = try s.view();
    try t.expectEqual(@as(usize, 8), v.selected);
    try t.expect(v.keys_active);
    _ = try s.key(.page_down, 0, null); // wraps to page 1, row 0
    v = try s.view();
    try t.expectEqual(@as(usize, 0), v.selected);
    try t.expectEqual(@as(usize, 11), v.candidates.len); // 10 homophones + the raw fallback
    for (0..5) |_| _ = try s.down(); // row 5
    _ = try s.key(.page_down, 0, null); // page 2 has 3 rows: clamp to last
    try t.expectEqual(@as(usize, 10), (try s.view()).selected);
    _ = try s.key(.page_up, 0, null);
    try t.expectEqual(@as(usize, 2), (try s.view()).selected);
}

test "minus and equals page only in selection mode" {
    const s = try homophoneSession();
    defer s.deinit();
    // Not selecting: `-` is ㄦ and types.
    _ = try s.chr("-", 0, "-");
    var v = try s.view();
    try t.expect(!v.keys_active);
    try t.expect(std.mem.endsWith(u8, v.preedit, "ㄦ"));
    _ = try s.key(.backspace, 0, null);
    _ = try s.down();
    _ = try s.chr("=", 0, "=");
    try t.expectEqual(@as(usize, 9), (try s.view()).selected);
    _ = try s.chr("-", 0, "-");
    v = try s.view();
    try t.expectEqual(@as(usize, 1), v.selected);
}

test "page size sets rows, selection keys and paging" {
    const rows = try h.homophones(t.allocator, "ㄋㄧˇ", &h.ten_ni);
    defer t.allocator.free(rows);
    const s = try Harness.init(rows);
    defer s.deinit();
    s.settings().page_size = 5;
    try s.typed("su3");
    _ = try s.down(); // row 1
    var v = try s.view();
    try t.expectEqual(@as(usize, 5), v.page_size);
    try t.expectEqual(@as(usize, 5), v.selection_keys.len);
    for ([_][]const u8{ "a", "s", "d", "f", "g" }, v.selection_keys) |want, got| try t.expectEqualStrings(want, got);
    _ = try s.key(.page_down, 0, null);
    try t.expectEqual(@as(usize, 6), (try s.view()).selected);
    // Selection keys address the visible page of 5: `d` is row 3 → 7.
    _ = try s.chr("d", 0, "d");
    v = try s.view();
    try t.expectEqual(@as(usize, 7), v.selected);
    try t.expect(!v.keys_active);
    try t.expectEqualStrings(v.candidates[7], v.preedit);
    // Out-of-range sizes clamp.
    try t.expectEqual(@as(usize, 10), session_mod.clampPageSize(99));
    try t.expectEqual(@as(usize, 4), session_mod.clampPageSize(0));
}

test "a selection key wins over the page key" {
    const rows = try h.homophones(t.allocator, "ㄋㄧˇ", &h.ten_ni);
    defer t.allocator.free(rows);
    const s = try Harness.init(rows);
    defer s.deinit();
    try s.engine.setCandidateKeys("asdfghj-");
    try s.typed("su3");
    _ = try s.down();
    _ = try s.chr("-", 0, "-"); // slot 7, not previous page
    const v = try s.view();
    try t.expectEqual(@as(usize, 7), v.selected);
    try t.expect(!v.keys_active);
}

test "a page key on one page enters selection then beeps" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    try expectRes(.{ .consumed = true }, try s.key(.page_down, 0, null));
    const v = try s.view();
    try t.expect(v.keys_active);
    try t.expectEqual(@as(usize, 0), v.selected);
    try expectRes(.{ .consumed = true, .beep = true }, try s.key(.page_down, 0, null));
}

test "tab and shift-tab turn pages" {
    const s = try homophoneSession();
    defer s.deinit();
    try expectRes(.{ .consumed = true }, try s.tab());
    var v = try s.view();
    try t.expectEqual(@as(usize, 8), v.selected);
    try t.expect(v.keys_active);
    _ = try s.key(.tab, h.shift, "\t");
    v = try s.view();
    try t.expectEqual(@as(usize, 0), v.selected);
}

test "a page key passes through without a composition" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try expectRes(.{ .consumed = false }, try s.key(.page_down, 0, null));
}

test "escape leaves selection first then clears" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    _ = try s.key(.down, 0, "\u{F701}");
    try s.expectPreedit("妳");
    try expectRes(.{ .consumed = true }, try s.escape());
    try s.expectPreedit("妳");
    try t.expect(!(try s.view()).keys_active);
    try expectRes(.{ .consumed = true }, try s.escape());
    try s.expectPreedit("");
}

test "punctuation and shift-Latin stay inside the composition" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    try expectRes(.{ .consumed = true }, try s.chr(",", h.shift, "<"));
    try s.expectPreedit("你，");
    try expectRes(.{ .consumed = true }, try s.chr("a", h.shift, "A"));
    try s.expectPreedit("你，A");
    try t.expectEqualStrings("你，A", (try s.enter()).commit.?);
}

test "view segments tile the preedit at word boundaries" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3`hi");
    // 你 | hi : the decoded word and the Latin run underline separately.
    try s.expectPreedit("你hi");
    var v = try s.view();
    try expectRanges(&.{ Range.of(0, 1), Range.of(1, 3) }, v.segments);
    try t.expect(v.focus == null);
    _ = try s.key(.escape, 0, null);
    try s.typed("`su3cl3"); // Esc keeps the run open; the backtick closes it
    v = try s.view();
    try expectRanges(&.{Range.of(0, 2)}, v.segments); // one word 你好
    _ = try s.key(.left, 0, null);
    v = try s.view();
    try t.expect(v.focus != null and v.focus.?.eql(Range.of(0, 2)));
}

test "a backtick opens a Latin run" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3`hi");
    try s.expectPreedit("你hi");
    // Letters and digits stay latin (a tone key is just a digit here; the run
    // used to end on it, which turned "mp3" into Zhuyin). The closing
    // backtick returns to Zhuyin.
    try expectRes(.{ .consumed = true }, try s.chr("3", 0, "3"));
    try s.expectPreedit("你hi3");
    try s.typed("`cl3");
    try s.expectPreedit("你hi3好");
}

test "periods inside a Latin run stay literal" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    // `.` is ㄡ in Zhuyin but plain text inside a latin run ("..." used to
    // become 歐歐歐).
    try s.typed("su3`hi...");
    try s.expectPreedit("你hi...");
}

test "a comma and friends inside a Latin run stay literal" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    // `,` is ㄝ (誒) in Zhuyin; mid-run it is the comma of the sentence.
    try s.typed("su3`hi, a-b/c;");
    try s.expectPreedit("你hi, a-b/c;");
    try t.expect(s.session.latinActive());
    // Shifted and unshifted ASCII symbols stay half-width inside the run.
    _ = try s.chr("1", h.shift, "!");
    _ = try s.chr(",", h.shift, "<");
    _ = try s.chr("'", 0, "'");
    _ = try s.chr("`", h.shift, "~");
    try s.expectPreedit("你hi, a-b/c;!<'~");
    try t.expect(s.session.latinActive());
    // Closing the run returns to full-width CJK punctuation.
    _ = try s.chr("`", 0, "`");
    try t.expect(!s.session.latinActive());
    _ = try s.chr("1", h.shift, "!");
    _ = try s.chr(",", h.shift, "<");
    try s.expectPreedit("你hi, a-b/c;!<'~！，");
}

test "Shift-tap English mode types half-width symbols" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    try t.expect((try s.tapShift(100)).latin_toggled);
    try s.typed("hi");
    _ = try s.chr("1", h.shift, "!");
    _ = try s.chr("/", h.shift, "?");
    _ = try s.chr("2", h.shift, "@");
    _ = try s.chr("=", 0, "=");
    _ = try s.chr("[", 0, "[");
    _ = try s.chr("]", 0, "]");
    try s.expectPreedit("你hi!?@=[]");
    try t.expect(s.session.latinActive());
    // Return commits the half-width symbols and keeps global English mode,
    // where subsequent symbols pass through half-width too.
    const r = try s.enter();
    try t.expectEqualStrings("你hi!?@=[]", r.commit.?);
    try t.expect(r.mode_changed);
    try t.expect(s.engine.english);
    try t.expect(!(try s.chr("1", h.shift, "!")).consumed);
}

test "backspace inside a Latin run keeps the run" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3`hx");
    try expectRes(.{ .consumed = true }, try s.backspace());
    try s.typed("i");
    try s.expectPreedit("你hi");
    // Deleting the whole word keeps the run open for retyping.
    _ = try s.backspace();
    _ = try s.backspace();
    try s.typed("yo");
    try s.expectPreedit("你yo");
    // Ended by punctuation after closing the run, then edited back into the word: the run resumes.
    _ = try s.chr("`", 0, "`");
    _ = try s.chr(",", h.shift, "<");
    try s.expectPreedit("你yo，");
    _ = try s.backspace();
    try s.typed("u");
    try s.expectPreedit("你you");
}

test "backspace after a fused toneless run deletes one syllable" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    // Toneless continuous typing, then one first-tone Space: the raw keys are
    // a single fused body (ㄋㄧㄏㄠ + Space) but the user typed two syllables,
    // so one Backspace must not drop both.
    try s.typed("sucl ");
    try s.expectPreedit("你好");
    _ = try s.backspace();
    try s.expectRaw("ㄋㄧ");
}

test "a long composition commits the settled head in chunks" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().auto_commit_syllables = 6;
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(t.allocator);
    var chunks: usize = 0;
    for (0..20) |_| {
        for (try s.typeKeys("su3")) |r| {
            try t.expect(r.consumed);
            if (r.commit) |text| {
                try committed.appendSlice(t.allocator, text);
                chunks += 1;
            }
        }
        // The composition stays bounded and keeps its look-ahead tail.
        try t.expect(try std.unicode.utf8CountCodepoints(try s.raw()) <= 6 * 3);
    }
    try t.expect(chunks > 1); // one chunk per overflow, not one big commit
    try t.expect(committed.items.len != 0);
    try t.expect(try std.unicode.utf8CountCodepoints(try s.preedit()) >= 3);
    // Chunks plus the final Return reproduce everything that was typed.
    const rest = (try s.enter()).commit orelse "";
    try committed.appendSlice(t.allocator, rest);
    const want = try std.mem.concat(t.allocator, u8, &@as([20][]const u8, @splat("你")));
    defer t.allocator.free(want);
    try t.expectEqualStrings(want, committed.items);
}

test "auto-commit off keeps everything in the composition" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().auto_commit_syllables = 0;
    for (0..10) |_| {
        for (try s.typeKeys("su3")) |r| try t.expect(r.commit == null);
    }
    const want = try std.mem.concat(t.allocator, u8, &@as([10][]const u8, @splat("你")));
    defer t.allocator.free(want);
    try s.expectPreedit(want);
}

test "unresolved tail does not strand an exact head after earlier chunks" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().auto_commit_syllables = 6;
    s.settings().repair_strength = .off;
    for (0..8) |_| try s.typed("su3");
    // Simulate a long tail entered while auto-commit is disabled, then turn
    // it back on. The last syllable is absent from this synthetic lexicon.
    s.settings().auto_commit_syllables = 0;
    for (0..8) |_| try s.typed("su3");
    try s.typed("g0");
    s.settings().auto_commit_syllables = 6;
    const r = try s.chr("4", 0, "4");
    try t.expect(r.commit != null);
    try t.expect(std.mem.indexOf(u8, r.commit.?, "ㄕ") == null);
    try t.expect(std.mem.endsWith(u8, try s.raw(), "ㄕㄢˋ"));
    try t.expect(s.session.candidates[s.session.selected].unresolved > 0);
}

test "chunking preserves inline Latin punctuation and spaces" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().auto_commit_syllables = 6;
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(t.allocator);
    for (0..5) |_| for (try s.typeKeys("su3cl3`hello `su3cl3su3cl3")) |r| {
        if (r.commit) |text| try committed.appendSlice(t.allocator, text);
    };
    try t.expect(committed.items.len > 0);
    try committed.appendSlice(t.allocator, (try s.enter()).commit orelse "");
    const want = try std.mem.concat(t.allocator, u8, &@as([5][]const u8, @splat("你好hello 你好你好")));
    defer t.allocator.free(want);
    try t.expectEqualStrings(want, committed.items);
}

test "auto-commit keeps a repaired head available for correction" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().auto_commit_syllables = 6;
    for (0..10) |_| for (try s.typeKeys("wu3")) |r| try t.expect(r.commit == null);
    try t.expect(s.session.candidates[s.session.selected].repairs > 0);
}

test "chunking resumes after a manually shifted Latin run" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().auto_commit_syllables = 6;
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(t.allocator);
    for (0..4) |_| {
        for (try s.typeKeys("su3cl3")) |r| if (r.commit) |text| try committed.appendSlice(t.allocator, text);
        for ("hello") |ch| {
            const label = [_]u8{ch};
            const r = try s.chr(&label, h.shift, &label);
            if (r.commit) |text| try committed.appendSlice(t.allocator, text);
        }
        for (try s.typeKeys(" su3cl3su3cl3")) |r| if (r.commit) |text| try committed.appendSlice(t.allocator, text);
    }
    try t.expect(committed.items.len > 0);
    try committed.appendSlice(t.allocator, (try s.enter()).commit orelse "");
    try t.expect(std.mem.indexOf(u8, committed.items, "hello") != null);
}

test "smart quotes open then close and nest with shift" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    _ = try s.chr("'", 0, "'");
    try s.typed("su3cl3");
    try s.expectPreedit("「你好");
    _ = try s.chr("'", 0, "'");
    try s.expectPreedit("「你好」");
    // Balanced again, so the next one opens; Shift pairs 『』 on its own.
    _ = try s.chr("'", h.shift, "\"");
    _ = try s.chr("'", h.shift, "\"");
    try s.expectPreedit("「你好」『』");
    // The direct bracket keys type the single corner brackets.
    _ = try s.chr("[", 0, "[");
    try s.expectPreedit("「你好」『』「");
}

test "Ctrl reaches the marks alongside Shift" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    // Ctrl+, pins the pick and continues, like Shift+, (no commit).
    try expectRes(.{ .consumed = true }, try s.chr(",", h.control, ","));
    try s.expectPreedit("你，");
    try s.typed("cl3");
    _ = try s.chr(".", h.control, ".");
    _ = try s.chr("/", h.control, "/");
    _ = try s.chr(";", h.control | h.shift, ":");
    try s.expectPreedit("你，好。？：");
    // Other Ctrl chords still commit and pass through.
    try expectRes(.{ .consumed = false, .commit = "你，好。？：" }, try s.chr("a", h.control, "\x01"));
}

test "Ctrl+, with nothing composed types the mark" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try expectRes(.{ .consumed = true }, try s.chr(",", h.control, ","));
    try s.expectPreedit("，");
}

test "the symbol menu steps, picks and accepts on any other key" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    _ = try s.chr(",", h.shift, "<");
    try s.expectPreedit("你，");
    var v = try s.view();
    try t.expect(v.shows_candidates);
    for ([_][]const u8{ "，", "、", "；" }, v.candidates[0..3]) |want, got| try t.expectEqualStrings(want, got);
    try t.expect(!v.keys_active);
    // Down swaps the mark live and arms the selection keys.
    _ = try s.key(.down, 0, "\u{F701}");
    try s.expectPreedit("你、");
    try t.expect((try s.view()).keys_active);
    // Selection key `d` = slot 2 on the page: 「；」.
    try expectRes(.{ .consumed = true }, try s.chr("d", 0, "d"));
    try s.expectPreedit("你；");
    v = try s.view();
    try t.expect(!v.shows_candidates);
    try t.expectEqualStrings("你；", (try s.enter()).commit.?);
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |c| if (std.mem.eql(u8, c, item)) return true;
    return false;
}

test "the symbol menu: any other key accepts, Esc keeps, a click picks" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    _ = try s.chr(".", h.shift, ">");
    try s.expectPreedit("你。");
    // Typing on accepts the mark and composes normally.
    try s.typed("cl3");
    try s.expectPreedit("你。好");
    try t.expect(!contains((try s.view()).candidates, "．"));
    // Esc closes the menu but keeps the composition.
    _ = try s.chr("1", h.shift, "!");
    try t.expect(contains((try s.view()).candidates, "‼"));
    try expectRes(.{ .consumed = true }, try s.escape());
    try s.expectPreedit("你。好！");
    try t.expect(!contains((try s.view()).candidates, "‼"));
    // Panel click picks a row.
    _ = try s.chr("/", h.shift, "?");
    try s.session.pick(1);
    try s.expectPreedit("你。好！⁇");
    try t.expect(!(try s.view()).shows_candidates);
}

test "the syllable cursor focuses a word" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3cl3");
    try expectRes(.{ .consumed = true, .beep = true }, try s.key(.right, 0, "\u{F703}"));
    try expectRes(.{ .consumed = true }, try s.key(.left, 0, "\u{F702}"));
    // The cursor shows the focused list but types there (issue #32);
    // Tab arms the selection keys.
    var v = try s.view();
    try t.expect(!v.keys_active);
    try t.expect(v.shows_candidates);
    try t.expectEqualStrings("你好", v.candidates[0]);
    try t.expectEqual(@as(u32, 1), v.caret);
    try expectRes(.{ .consumed = true }, try s.tab());
    try t.expect((try s.view()).keys_active);
    try expectRes(.{ .consumed = true }, try s.key(.right, 0, "\u{F703}"));
    v = try s.view();
    try t.expectEqual(@as(u32, 2), v.caret);
}

test "Return on an unchanged focused word does not learn" {
    // User report 2026-10-06: walking the cursor back and pressing Return on
    // each word confirmed the decoder's own split, and learning stored it
    // (如故|ㄛ -> 喔). A pin that changes nothing must not train.
    for ([_]bool{ true, false }) |confirms| {
        const s = try Harness.init(learning_lexicon);
        defer s.deinit();
        s.settings().return_confirms_selection = confirms;
        try s.typed("su3cl3");
        _ = try s.key(.left, 0, "\u{F702}");
        try t.expectEqualStrings("你好", (try s.view()).candidates[0]);
        var result = try s.enter();
        if (confirms) result = try s.enter();
        try t.expectEqualStrings("你好", result.commit.?);
        try t.expectEqual(@as(usize, 0), s.engine.user_lexicon.count());
    }
}

test "a focused pick that changes text still learns only that word" {
    const s = try Harness.init(learning_lexicon);
    defer s.deinit();
    s.settings().cursor_candidates = .ending_at;
    try s.typed("su3cl3");
    _ = try s.key(.left, 0, "\u{F702}");
    try s.expectCandidates(&.{ "你好", "好", "郝" });
    _ = try s.tab();
    _ = try s.chr("d", 0, "d"); // row 3: 郝
    try s.expectPreedit("你郝");
    try t.expectEqualStrings("你郝", (try s.enter()).commit.?);
    const entries = s.engine.user_lexicon.entries;
    try t.expectEqual(@as(usize, 1), entries.count());
    try t.expectEqualStrings("你|ㄏㄠ", entries.keys()[0]);
    try t.expect(entries.values()[0].contains("郝"));
}

test "a cursor before the caret lists words ending there" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().cursor_candidates = .ending_at;
    try s.typed("su3cl3");
    // First Left: caret stays after 好, the words ending there are listed.
    _ = try s.key(.left, 0, "\u{F702}");
    try s.expectCandidates(&.{ "你好", "好" });
    var v = try s.view();
    try t.expectEqual(@as(usize, 0), v.selected);
    try t.expectEqual(@as(u32, 2), v.caret);
    // Second Left: words ending after 你; 你好 does not, so 你 is highlighted.
    _ = try s.key(.left, 0, "\u{F702}");
    try s.expectCandidates(&.{ "你", "妳", "尼", "泥" });
    v = try s.view();
    try t.expectEqual(@as(u32, 1), v.caret);
    _ = try s.tab();
    _ = try s.chr("d", 0, "d"); // row 3: 尼
    try s.expectPreedit("尼好");
}

test "a cursor after the caret lists words starting there" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().cursor_candidates = .beginning_at;
    try s.typed("su3cl3");
    _ = try s.key(.left, 0, "\u{F702}");
    try s.expectCandidates(&.{"好"});
    try t.expectEqual(@as(u32, 1), (try s.view()).caret);
    _ = try s.key(.left, 0, "\u{F702}");
    const v = try s.view();
    try t.expectEqualStrings("你好", v.candidates[0]);
    try t.expect(!contains(v.candidates, "好"));
    try t.expectEqual(@as(u32, 0), v.caret);
}

test "chords and caps lock commit then pass through" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    try expectRes(.{ .consumed = false, .commit = "你" }, try s.chr("c", h.command, "c"));
    try s.typed("su3");
    try expectRes(.{ .consumed = false, .commit = "你" }, try s.chr("a", h.caps_lock, "A"));
    // A bare modifier press is swallowed and leaves the composition alone.
    try s.typed("su3");
    try expectRes(.{ .consumed = true }, try s.key(.modifier, h.control, null));
    try s.expectPreedit("你");
}

test "Shift+Space toggles English, committing first" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    try expectRes(.{ .consumed = true, .commit = "你", .mode_changed = true }, try s.key(.space, h.shift, " "));
    try t.expect(s.engine.english);
    try expectRes(.{ .consumed = false }, try s.chr("s", 0, "s"));
    _ = try s.key(.space, h.shift, " ");
    try t.expect(!s.engine.english);
}

test "a lone Shift tap toggles unless disabled" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try expectRes(.{ .consumed = true }, try s.send(.{ .kind = .shift_left, .mods = h.shift, .timestamp = 100 }));
    try expectRes(.{ .consumed = true, .mode_changed = true }, try s.send(.{ .kind = .shift_left, .release = true, .timestamp = 100.1 }));
    try t.expect(s.engine.english);
    // Shift+letter in between is a capital, not a tap.
    _ = try s.send(.{ .kind = .shift_left, .mods = h.shift, .timestamp = 101 });
    _ = try s.send(.{ .kind = .character, .label = "a", .mods = h.shift, .text = "A", .timestamp = 101.05 });
    try t.expect(!(try s.send(.{ .kind = .shift_left, .release = true, .timestamp = 101.1 })).mode_changed);
    s.settings().shift_toggle = false;
    _ = try s.send(.{ .kind = .shift_right, .mods = h.shift, .timestamp = 102 });
    try t.expect(!(try s.send(.{ .kind = .shift_right, .release = true, .timestamp = 102.1 })).mode_changed);
}

test "the Shift+Space toggle can be turned off" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.engine.bindings = keybindings.Bindings.parse("toggleEnglish =\n");
    try s.typed("su3");
    const result = try s.key(.space, h.shift, " ");
    try t.expect(!result.mode_changed);
    try t.expect(result.commit == null);
    try t.expect(!s.engine.english);
    try t.expectEqualStrings("你", (try s.enter()).commit.?);
}

test "a Latin run survives Escape and delete-all until a Shift tap closes it" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    try t.expect((try s.tapShift(100)).latin_toggled);
    try s.typed("hi");
    // Esc wipes the text but the user is still typing English.
    _ = try s.key(.escape, 0, null);
    try t.expect(s.session.latinActive());
    try s.typed("ok");
    try s.expectPreedit("ok");
    // Delete-all, then one more Backspace on the empty composition.
    _ = try s.key(.backspace, 0, null);
    _ = try s.key(.backspace, 0, null);
    _ = try s.key(.backspace, 0, null);
    try t.expect(s.session.latinActive());
    try s.typed("a");
    try s.expectPreedit("a");
    // With the run open and nothing composed, the tap closes the run (no
    // global flip).
    _ = try s.key(.escape, 0, null);
    const closed = try s.tapShift(101);
    try t.expect(closed.latin_toggled);
    try t.expect(!closed.mode_changed);
    try t.expect(!s.session.latinActive());
}

test "a Shift tap rereads stranded Zhuyin as English keys" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    // "world is" typed in Zhuyin mode: nothing decodes, raw Zhuyin stays.
    try s.typed("world is");
    try t.expect(!std.mem.eql(u8, try s.raw(), "world is"));
    try expectRes(.{ .consumed = true, .latin_toggled = true }, try s.tapShift(100));
    try s.expectPreedit("world is");
    try t.expect(s.session.latinActive());
    // The run stays open: more English keeps typing verbatim.
    try s.typed("ok");
    try s.expectPreedit("world isok");
    try t.expectEqualStrings("world isok", (try s.enter()).commit.?);
}

test "a Shift tap after decoded Chinese re-reads only the unfinished syllable" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3c"); // 你 + one raw syllable in progress
    try t.expect((try s.tapShift(100)).latin_toggled);
    // Shift is explicit: the unfinished syllable is English, 你 stays.
    try s.expectPreedit("你c");
    try s.expectRaw("ㄋㄧˇc");
}

test "a lone Shift tap mid-composition opens a Latin run without committing" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    _ = try s.send(.{ .kind = .shift_left, .mods = h.shift, .timestamp = 100 });
    // No commit, no global mode flip.
    try expectRes(.{ .consumed = true, .latin_toggled = true }, try s.send(.{ .kind = .shift_left, .release = true, .timestamp = 100.1 }));
    try t.expect(s.session.latinActive());
    try t.expect(!s.engine.english);
    try s.typed("hi");
    try s.expectPreedit("你hi");
    // A second tap closes the run: letters are Zhuyin again.
    _ = try s.send(.{ .kind = .shift_left, .mods = h.shift, .timestamp = 101 });
    try t.expect((try s.send(.{ .kind = .shift_left, .release = true, .timestamp = 101.1 })).latin_toggled);
    try t.expect(!s.session.latinActive());
    try s.typed("cl3");
    try s.expectPreedit("你hi好");
    try t.expectEqualStrings("你hi好", (try s.enter()).commit.?);
    // With nothing composed the tap still flips 中/英.
    _ = try s.send(.{ .kind = .shift_left, .mods = h.shift, .timestamp = 102 });
    try t.expect((try s.send(.{ .kind = .shift_left, .release = true, .timestamp = 102.1 })).mode_changed);
}

test "a panel pick and a host commit" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    try s.session.pick(3);
    try s.expectPreedit("泥");
    try t.expectEqualStrings("泥", (try s.session.commit()).?);
    try t.expect((try s.session.commit()) == null);
}

test "a Shift tap re-reads a short stranded syllable so Space is not a tone" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    // "ni" decodes cleanly as ㄙㄛ, so the Shift tap leaves it as Zhuyin.
    try s.typed("ni");
    try t.expect((try s.tapShift(100)).latin_toggled);
    // The first Space must not vanish into a first-tone mark.
    _ = try s.key(.space, 0, " ");
    try s.expectPreedit("ni ");
    try s.typed("ok");
    try s.expectPreedit("ni ok");
    try t.expectEqualStrings("ni ok", (try s.enter()).commit.?);
}

test "a Shift tap keeps toneless Chinese that is already converted" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("sucl"); // toneless 你好: every key is pending, none shown raw
    const before = try t.allocator.dupe(u8, try s.preedit());
    defer t.allocator.free(before);
    try t.expect((try s.tapShift(100)).latin_toggled);
    try s.expectPreedit(before);
    try s.typed("ok");
    try t.expect(std.mem.endsWith(u8, try s.preedit(), "ok"));
    try t.expect(!std.mem.startsWith(u8, try s.preedit(), "sucl"));
}

/// ㄐㄧㄢ reads 間 only with tone 1; toneless, 見 wins on frequency.
const jian_lexicon = h.tsv(
    \\ㄨㄛˇ|我|-4
    \\ㄐㄧㄢ|間|-7
    \\ㄐㄧㄢˋ|見|-4
    \\
);

test "Space after a Shift tap is a space, not tone 1 for the pending syllable" {
    const s = try Harness.init(jian_lexicon);
    defer s.deinit();
    // Control: Space straight after the keys is tone 1 (documented rule).
    try s.typed("ji3ru0 ");
    try s.expectPreedit("我間");
    _ = try s.key(.escape, 0, null);
    // After the tap the user is typing English: the syllable stays toneless
    // (decoder's pick) and Space is text.
    try s.typed("ji3ru0");
    try t.expect((try s.tapShift(100)).latin_toggled);
    _ = try s.space();
    try s.expectPreedit("我見 ");
    try s.typed("ok");
    try s.expectPreedit("我見 ok");
    try s.expectRaw("ㄨㄛˇㄐㄧㄢ ok");
    // Backspace takes the space back, then the letters stay Latin.
    _ = try s.backspace();
    _ = try s.backspace();
    _ = try s.backspace();
    try s.expectPreedit("我見");
    try t.expectEqualStrings("我見", (try s.enter()).commit.?);
}

test "Space in a backtick Latin run over a pending syllable is a space too" {
    const s = try Harness.init(jian_lexicon);
    defer s.deinit();
    try s.typed("ji3ru0`");
    try t.expect(s.session.latinActive());
    try s.typed(" ok");
    try t.expectEqualStrings("我見 ok", (try s.enter()).commit.?);
}

test "auto space is off by default" {
    const s = try Harness.init(jian_lexicon);
    defer s.deinit();
    try t.expect(!s.settings().auto_space);
    try s.typed("ji3ru0");
    _ = try s.tapShift(100);
    try s.typed("ok");
    _ = try s.tapShift(101);
    try s.typed("ji3");
    try t.expectEqualStrings("我見ok我", (try s.enter()).commit.?);
}

test "auto space separates a Latin run from Chinese on both sides" {
    const s = try Harness.init(jian_lexicon);
    defer s.deinit();
    s.settings().auto_space = true;
    try s.typed("ji3ru0");
    _ = try s.tapShift(100);
    try s.typed("o");
    // The space also ends the pending syllable toneless.
    try s.expectPreedit("我見 o");
    try s.typed("k");
    _ = try s.tapShift(101);
    try s.typed("ji3");
    try s.expectPreedit("我見 ok 我");
    // Inserted spaces are not typed keys.
    try s.expectRaw("ㄨㄛˇㄐㄧㄢokㄨㄛˇ");
    try t.expectEqualStrings("我見 ok 我", (try s.enter()).commit.?);
}

test "auto space never doubles a typed space or touches punctuation" {
    const s = try Harness.init(jian_lexicon);
    defer s.deinit();
    s.settings().auto_space = true;
    try s.typed("ji3");
    _ = try s.tapShift(100);
    try s.typed(" ok ");
    _ = try s.tapShift(101);
    try s.typed("ji3");
    try t.expectEqualStrings("我 ok 我", (try s.enter()).commit.?);
    // Latin punctuation ends the run: no space before the Chinese.
    try s.typed("ji3");
    _ = try s.tapShift(102);
    try s.typed("ok.");
    _ = try s.tapShift(103);
    try s.typed("ji3");
    try t.expectEqualStrings("我 ok.我", (try s.enter()).commit.?);
    // CJK punctuation before the run: no space after it.
    try s.typed("ji3");
    _ = try s.chr(",", h.shift, "<");
    _ = try s.tapShift(104);
    try s.typed("ok");
    try t.expectEqualStrings("我，ok", (try s.enter()).commit.?);
}

test "auto space leaves with the letter it preceded and skips Shift-held letters" {
    const s = try Harness.init(jian_lexicon);
    defer s.deinit();
    s.settings().auto_space = true;
    try s.typed("ji3");
    _ = try s.tapShift(100);
    try s.typed("o");
    try s.expectPreedit("我 o");
    _ = try s.backspace();
    try s.expectPreedit("我");
    _ = try s.key(.escape, 0, null);
    _ = try s.key(.escape, 0, null);
    _ = try s.tapShift(101); // close the run Escape kept open
    // A Shift-held capital has no explicit end: no space either side.
    try s.typed("ji3");
    _ = try s.chr("h", h.shift, "H");
    try s.typed("ji3");
    try s.expectPreedit("我H我");
}

test "Return after a correction mid-sentence leaves the cursor in one press" {
    // Going back to fix an early word must not cost one Return per word
    // after it: a pick advances the cursor, Return ends the walk, the next
    // Return commits.
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().return_confirms_selection = true;
    try s.typed("su3cl3a87");
    try s.expectPreedit("你好嗎");
    for (0..3) |_| _ = try s.key(.left, 0, "\u{F702}");
    _ = try s.tab();
    try s.expectCandidates(&.{ "你好", "你", "妳", "尼", "泥" });
    _ = try s.chr("d", 0, "d"); // row 3: 妳
    try s.expectPreedit("妳好嗎");
    try t.expect((try s.view()).focus != null); // the pick advanced to 好
    try expectRes(.{ .consumed = true }, try s.enter());
    const v = try s.view();
    try t.expect(v.focus == null);
    try t.expect(!v.keys_active);
    try s.expectPreedit("妳好嗎");
    try t.expectEqualStrings("妳好嗎", (try s.enter()).commit.?);
}

test "Return on a stepped focused word pins it and leaves the cursor" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().return_confirms_selection = true;
    try s.typed("su3cl3a87");
    for (0..3) |_| _ = try s.key(.left, 0, "\u{F702}");
    _ = try s.down(); // 你好 -> 你
    _ = try s.down(); // -> 妳
    try expectRes(.{ .consumed = true }, try s.enter());
    try t.expect((try s.view()).focus == null);
    try s.expectPreedit("妳好嗎");
    try t.expectEqualStrings("妳好嗎", (try s.enter()).commit.?);
}

test "Cmd+Right leaves the cursor walk from any word without confirming" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().return_confirms_selection = true;
    try s.typed("su3cl3a87");
    for (0..3) |_| _ = try s.key(.left, 0, "\u{F702}");
    _ = try s.down(); // highlight moves, nothing confirmed
    try t.expect((try s.view()).focus != null);
    try expectRes(.{ .consumed = true }, try s.key(.right, h.command, null));
    const v = try s.view();
    try t.expect(v.focus == null);
    try t.expect(!v.keys_active);
    try s.expectPreedit("你好嗎");
    try t.expectEqual(@as(u32, 3), v.caret);
    // At the end with nothing open there is nowhere to go.
    try t.expect((try s.key(.right, h.command, null)).beep);
    try t.expectEqualStrings("你好嗎", (try s.enter()).commit.?);
}

test "Cmd+Left focuses the first word" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3cl3a87");
    try expectRes(.{ .consumed = true }, try s.key(.left, h.command, null));
    const v = try s.view();
    try t.expect(v.focus != null);
    try t.expectEqual(@as(u32, 0), v.caret);
    try s.expectCandidates(&.{ "你好", "你", "妳", "尼", "泥" });
    try t.expect((try s.key(.left, h.command, null)).beep);
}

test "Cmd+arrows with an empty composition still go to the app" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try t.expect(!(try s.key(.right, h.command, null)).consumed);
    try t.expect(!(try s.key(.left, h.command, null)).consumed);
}

test "single-syllable candidates page and pick past 64 both alone and at cursor" {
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
    try rows.appendSlice(t.allocator, "ㄋㄧˇ\t你\t-5.0\nㄋㄧˇ-ㄩˋ\t擬玉\t-4.0\n");

    const s = try Harness.init(rows.items);
    defer s.deinit();

    // 1. Standalone single syllable: >64 candidates, page to index 79 and pick it.
    try s.typed("m4");
    const v1 = try s.view();
    try t.expect(v1.candidates.len >= 80);
    try t.expectEqualStrings(last, v1.candidates[79]);
    try s.session.pick(79);
    try t.expectEqualStrings(last, (try s.enter()).commit.?);

    // 2. Cursor-focused single syllable inside a multi-syllable composition.
    s.settings().return_confirms_selection = true;
    try s.typed("su3m4");
    try s.expectPreedit("擬玉");
    _ = try s.key(.left, 0, "\u{F702}"); // caret 1 -> focuses 玉 (span 1..2)
    const v2 = try s.view();
    try t.expect(v2.candidates.len >= 81);
    try t.expectEqualStrings(last, v2.candidates[80]);
    for (0..10) |_| _ = try s.key(.page_down, 0, null); // page 10: row 0 -> index 80
    try t.expectEqual(@as(usize, 80), (try s.view()).selected);
    _ = try s.enter();
    const expected_joined = try std.fmt.allocPrint(t.allocator, "你{s}", .{last});
    defer t.allocator.free(expected_joined);
    try t.expectEqualStrings(expected_joined, (try s.enter()).commit.?);
}

test "Cmd+Left drops a stepped word highlight without accepting it" {
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    s.settings().return_confirms_selection = true;
    try s.typed("su3cl3a87");
    _ = try s.key(.left, 0, "\u{F702}");
    _ = try s.key(.left, 0, "\u{F702}"); // focus 好 inside 你好
    try s.expectCandidates(&.{ "你好", "好" });
    _ = try s.down(); // highlight 好 alone, not confirmed
    try t.expectEqual(@as(usize, 1), (try s.view()).selected);
    try expectRes(.{ .consumed = true }, try s.key(.left, h.command, null));
    const v = try s.view();
    try t.expectEqual(@as(u32, 0), v.caret);
    try t.expectEqual(@as(usize, 0), v.selected); // the shown word, not the stepped one
    try s.expectPreedit("你好嗎");
    _ = try s.key(.right, h.command, null);
    try t.expectEqualStrings("你好嗎", (try s.enter()).commit.?);
    try t.expectEqual(@as(usize, 0), s.engine.user_lexicon.count());
}

test "grid: Left/Right turn columns only while an armed list has 2+ pages" {
    {
        // Armed, 11 candidates over two pages: columns, row kept, wrapping.
        const s = try homophoneSession();
        defer s.deinit();
        s.settings().arrows_turn_pages = true;
        _ = try s.down(); // row 1, armed
        try expectRes(.{ .consumed = true }, try s.key(.right, 0, null));
        var v = try s.view();
        try t.expectEqual(@as(usize, 9), v.selected);
        try t.expect(v.focus == null);
        _ = try s.key(.left, 0, null);
        try t.expectEqual(@as(usize, 1), (try s.view()).selected);
        _ = try s.key(.left, 0, null); // wraps to the last column, clamped row
        try t.expectEqual(@as(usize, 9), (try s.view()).selected);
        // Escape disarms: Left is the syllable cursor again.
        _ = try s.key(.escape, 0, null);
        _ = try s.key(.left, 0, null);
        v = try s.view();
        try t.expect(v.focus != null);
        try t.expect(!v.keys_active);
    }
    {
        // Not armed: the cursor, even with a multi-page list showing.
        const s = try homophoneSession();
        defer s.deinit();
        s.settings().arrows_turn_pages = true;
        _ = try s.key(.left, 0, null);
        try t.expect((try s.view()).focus != null);
    }
    {
        // Armed but one page (one column): the cursor.
        const s = try Harness.init(h.nihao);
        defer s.deinit();
        s.settings().arrows_turn_pages = true;
        try s.typed("su3cl3");
        _ = try s.key(.left, 0, null); // focus 好: 你好, 好
        _ = try s.down();
        var v = try s.view();
        try t.expect(v.keys_active);
        try t.expectEqual(@as(u32, 1), v.caret);
        _ = try s.key(.left, 0, null); // the cursor moves to 你
        v = try s.view();
        try t.expect(v.focus != null);
        try t.expectEqual(@as(u32, 0), v.caret);
    }
    {
        // Setting off (single-column panel): the cursor, as before.
        const s = try homophoneSession();
        defer s.deinit();
        _ = try s.down();
        _ = try s.key(.left, 0, null);
        try t.expect((try s.view()).focus != null);
    }
    {
        // Cmd+arrows stay first word / leave, never columns.
        const s = try homophoneSession();
        defer s.deinit();
        s.settings().arrows_turn_pages = true;
        _ = try s.down();
        _ = try s.key(.right, h.command, null);
        const v = try s.view();
        try t.expect(!v.keys_active);
        try t.expectEqual(@as(usize, 1), v.selected); // the stepped sentence stays, as with Escape
    }
}

test "grid: a focused word's multi-page list turns columns once armed" {
    const rows = try h.homophones(t.allocator, "ㄋㄧˇ", &h.ten_ni);
    defer t.allocator.free(rows);
    const all = try std.mem.concat(t.allocator, u8, &.{ rows, "ㄏㄠˇ\t好\t-5\n" });
    defer t.allocator.free(all);
    const s = try Harness.init(all);
    defer s.deinit();
    s.settings().arrows_turn_pages = true;
    try s.typed("su3cl3");
    _ = try s.key(.left, 0, null);
    _ = try s.key(.left, 0, null); // focus 你: ten options, two pages
    try t.expect(!(try s.view()).keys_active);
    _ = try s.tab(); // arms (auto-show on: also turns to page 2)
    const before = (try s.view()).selected;
    _ = try s.key(.right, 0, null);
    const v = try s.view();
    try t.expect(v.focus != null); // still on 你
    try t.expect(v.selected != before);
    try t.expectEqual(before % 8, v.selected % 8);
}
test "Return with a Shift-tap run open keeps English mode after the commit" {
    // The tap flashed 英, so accepting must not quietly flip back to 中.
    const s = try Harness.init(h.nihao);
    defer s.deinit();
    try s.typed("su3");
    try t.expect((try s.tapShift(100)).latin_toggled);
    try s.typed("hi");
    const r = try s.enter();
    try t.expectEqualStrings("你hi", r.commit.?);
    try t.expect(r.mode_changed);
    try t.expect(s.engine.english);
    try t.expect(!s.session.latinActive());
    // English mode: the next keys go to the application.
    try t.expect(!(try s.chr("d", 0, "d")).consumed);
    try t.expect(!(try s.key(.backspace, 0, null)).consumed);
    try t.expect(s.engine.english);
}

test "Return after the run is closed, or on a backtick run, stays Chinese" {
    {
        const s = try Harness.init(h.nihao);
        defer s.deinit();
        try s.typed("su3");
        _ = try s.tapShift(100);
        try s.typed("hi");
        _ = try s.tapShift(101); // closes the run
        const r = try s.enter();
        try t.expect(!r.mode_changed);
        try t.expect(!s.engine.english);
    }
    {
        const s = try Harness.init(h.nihao);
        defer s.deinit();
        try s.typed("su3");
        _ = try s.chr("`", 0, "`"); // an inline English chunk, not a mode
        try s.typed("hi");
        const r = try s.enter();
        try t.expectEqualStrings("你hi", r.commit.?);
        try t.expect(!r.mode_changed);
        try t.expect(!s.engine.english);
    }
}

// MARK: Committed context, settling, picks in a cursor walk (2026-12-08)

/// MWLM built by tools/word_lm.py `export` from 4 x 跑 得 快, 6 x 我 的 書,
/// 6 x 好: 的 is the commoner word, but 得 follows 跑.
const context_model = [_]u8{ 77, 87, 76, 77, 1, 0, 0, 0, 11, 0, 0, 0, 10, 0, 0, 0, 52, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 232, 63, 235, 209, 181, 129, 242, 91, 91, 25, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 70, 169, 99, 102, 27, 204, 27, 26, 6, 0, 0, 0, 6, 0, 0, 0, 1, 0, 0, 0, 23, 10, 170, 102, 27, 178, 111, 26, 4, 0, 0, 0, 4, 0, 0, 0, 1, 0, 0, 0, 210, 224, 174, 102, 27, 62, 116, 26, 4, 0, 0, 0, 4, 0, 0, 0, 1, 0, 0, 0, 80, 111, 35, 109, 27, 193, 212, 39, 6, 0, 0, 0, 6, 0, 0, 0, 1, 0, 0, 0, 250, 161, 108, 116, 27, 74, 75, 51, 6, 0, 0, 0, 6, 0, 0, 0, 1, 0, 0, 0, 118, 203, 153, 116, 27, 91, 127, 51, 6, 0, 0, 0, 6, 0, 0, 0, 1, 0, 0, 0, 18, 76, 227, 47, 24, 138, 212, 111, 0, 0, 0, 0, 16, 0, 0, 0, 3, 0, 0, 0, 153, 234, 39, 212, 26, 1, 212, 123, 16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 67, 36, 217, 165, 27, 241, 86, 138, 4, 0, 0, 0, 4, 0, 0, 0, 1, 0, 0, 0, 225, 185, 111, 214, 77, 224, 1, 230, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 70, 169, 99, 102, 27, 204, 27, 26, 153, 234, 39, 212, 26, 1, 212, 123, 6, 0, 0, 0, 23, 10, 170, 102, 27, 178, 111, 26, 210, 224, 174, 102, 27, 62, 116, 26, 4, 0, 0, 0, 210, 224, 174, 102, 27, 62, 116, 26, 153, 234, 39, 212, 26, 1, 212, 123, 4, 0, 0, 0, 80, 111, 35, 109, 27, 193, 212, 39, 250, 161, 108, 116, 27, 74, 75, 51, 6, 0, 0, 0, 250, 161, 108, 116, 27, 74, 75, 51, 153, 234, 39, 212, 26, 1, 212, 123, 6, 0, 0, 0, 118, 203, 153, 116, 27, 91, 127, 51, 80, 111, 35, 109, 27, 193, 212, 39, 6, 0, 0, 0, 18, 76, 227, 47, 24, 138, 212, 111, 70, 169, 99, 102, 27, 204, 27, 26, 6, 0, 0, 0, 18, 76, 227, 47, 24, 138, 212, 111, 118, 203, 153, 116, 27, 91, 127, 51, 6, 0, 0, 0, 18, 76, 227, 47, 24, 138, 212, 111, 67, 36, 217, 165, 27, 241, 86, 138, 4, 0, 0, 0, 67, 36, 217, 165, 27, 241, 86, 138, 23, 10, 170, 102, 27, 178, 111, 26, 4, 0, 0, 0 };

const context_rows = h.tsv(
    \\ㄆㄠˇ|跑|-5
    \\ㄉㄜ˙|的|-4
    \\ㄉㄜ˙|得|-4
    \\ㄨㄛˇ|我|-5
    \\ㄏㄠˇ|好|-5
    \\
);

fn contextSession() !*Harness {
    const s = try Harness.init(context_rows);
    errdefer s.deinit();
    try s.engine.decoder.setWordModel(&context_model);
    s.engine.decoder.word_model_weight = 0.5;
    return s;
}

test "the word committed before a composition is its context" {
    const s = try contextSession();
    defer s.deinit();
    // Fresh: 的, the commoner word.
    try s.typed("2k7");
    try s.expectPreedit("的");
    _ = try s.escape();
    try s.typed("ql3");
    try t.expectEqualStrings("跑", (try s.enter()).commit.?);
    // After a committed 跑 the model reads 得.
    try s.typed("2k7");
    try s.expectPreedit("得");
    try t.expectEqualStrings("得", (try s.enter()).commit.?);
    // Off: sentence start again.
    s.engine.decoder.committed_context = false;
    try s.typed("ql3");
    _ = try s.enter();
    try s.typed("2k7");
    try s.expectPreedit("的");
}

test "committed context ends with focus loss, Escape, a passed key or punctuation" {
    const s = try contextSession();
    defer s.deinit();
    const Step = enum { host_commit, escape, passed_key, punctuation };
    for ([_]Step{ .host_commit, .escape, .passed_key, .punctuation }) |step| {
        try s.typed("ql3");
        switch (step) {
            // Focus loss and client resets reach the core as `commit()`.
            .host_commit => _ = try s.session.commit(),
            .escape => {
                _ = try s.enter();
                try s.typed("ji3");
                _ = try s.escape();
            },
            .passed_key => {
                _ = try s.enter();
                try t.expect(!(try s.left()).consumed);
            },
            .punctuation => {
                _ = try s.chr(",", session_mod.mod_shift, ",");
                _ = try s.escape(); // the punctuation menu
                try t.expectEqualStrings("跑，", (try s.enter()).commit.?);
            },
        }
        try s.typed("2k7");
        s.session.settings = s.engine.settings;
        try s.expectPreedit("的");
        _ = try s.escape();
    }
}

test "a chunked auto-commit leaves its last word as the rest's context" {
    const s = try contextSession();
    defer s.deinit();
    s.settings().auto_commit_syllables = 2;
    var chunk: ?[]const u8 = null;
    for (try s.typeKeys("ji3ql32k7")) |r| if (r.commit) |c| {
        chunk = c;
    };
    // The head went out as a chunk; the rest is decoded after its last word.
    try t.expect(chunk != null);
    try t.expectEqual(.word, s.session.before);
    try t.expect(std.mem.endsWith(u8, chunk.?, s.session.before_word[0..s.session.before_len]));
}

const settle_rows = h.tsv(
    \\ㄋㄧˇ|你|-5
    \\ㄏㄠˇ|好|-5
    \\ㄋㄧˇ-ㄏㄠˇ|你好|-3
    \\ㄇㄚ˙|嗎|-4
    \\
);

test "only the clean head of a run settles" {
    const s = try Harness.init(settle_rows);
    defer s.deinit();
    // Typed right: 你好 is three syllables back and settles.
    try s.typed("su3cl3a87su3cl3a87");
    try s.expectPreedit("你好嗎你好嗎");
    try t.expect(!s.session.settled_pins.isEmpty());
    _ = try s.escape();
    // ㄇ for ㄋ: the same text through a repair. Its split may still change,
    // and characters after it are pinned by offset behind it, so nothing in
    // the run settles.
    try s.typed("au3cl3a87su3cl3a87");
    try s.expectPreedit("你好嗎你好嗎");
    try t.expect(s.session.settled_pins.isEmpty());
    _ = try s.escape();
    s.engine.decoder.settle_requires_clean = false;
    try s.typed("au3cl3a87su3cl3a87");
    try t.expect(!s.session.settled_pins.isEmpty());
}

/// 步行到那裡去 only reads as one phrase at its last syllable, by which time
/// 不行 (three syllables back) has settled.
const revise_rows = h.tsv(
    \\ㄅㄨˋ|不|-2
    \\ㄅㄨˋ|步|-5
    \\ㄒㄧㄥˊ|行|-4
    \\ㄅㄨˋ-ㄒㄧㄥˊ|不行|-3
    \\ㄅㄨˋ-ㄒㄧㄥˊ|步行|-4.5
    \\ㄉㄠˋ|到|-3
    \\ㄋㄚˋ|那|-3
    \\ㄌㄧˇ|裡|-3
    \\ㄑㄩˋ|去|-3
    \\ㄅㄨˋ-ㄒㄧㄥˊ-ㄉㄠˋ-ㄋㄚˋ-ㄌㄧˇ-ㄑㄩˋ|步行到那裡去|-9
    \\
);
const revise_keys = "1j4vu/62l4s84xu3fm4";

test "a commit re-decides the settled words of the run being typed" {
    const s = try Harness.init(revise_rows);
    defer s.deinit();
    try s.typed(revise_keys);
    // The preview stays settled while typing ...
    try s.expectPreedit("不行到那裡去");
    try t.expect(!s.session.settled_pins.isEmpty());
    // ... and the commit takes the whole-run reading.
    try expectRes(.{ .consumed = true, .commit = "步行到那裡去" }, try s.enter());
    // Off: the commit is the preview, as before.
    s.engine.decoder.commit_revise_margin = std.math.inf(f64);
    try s.typed(revise_keys);
    try expectRes(.{ .consumed = true, .commit = "不行到那裡去" }, try s.enter());
}

test "commit revision off commits exactly the preview" {
    const s = try Harness.init(revise_rows);
    defer s.deinit();
    // The user setting, with the decoder margin as shipped: the pre-Part-15
    // commit, byte for byte, and the same left context afterwards.
    s.settings().commit_revision = false;
    try s.typed(revise_keys);
    try s.expectPreedit("不行到那裡去");
    try expectRes(.{ .consumed = true, .commit = "不行到那裡去" }, try s.enter());
    try t.expectEqualStrings("去", s.session.before_word[0..s.session.before_len]);
    // Back on: the same keys revise again.
    s.settings().commit_revision = true;
    try s.typed(revise_keys);
    try expectRes(.{ .consumed = true, .commit = "步行到那裡去" }, try s.enter());
}

test "a commit after a pick keeps what was picked" {
    const s = try Harness.init(revise_rows);
    defer s.deinit();
    try s.typed(revise_keys);
    try s.expectPreedit("不行到那裡去");
    // Picking the shown row is still a choice: nothing is revised.
    try s.session.pick(0);
    try expectRes(.{ .consumed = true, .commit = "不行到那裡去" }, try s.enter());
}

test "a commit revises only past the margin" {
    const s = try Harness.init(revise_rows);
    defer s.deinit();
    s.engine.decoder.commit_revise_margin = 1e6;
    try s.typed(revise_keys);
    try expectRes(.{ .consumed = true, .commit = "不行到那裡去" }, try s.enter());
}

test "a selection key in the word cursor decodes without the walk's caret" {
    const s = try Harness.init(h.tsv(
        \\ㄋㄧˇ|你|-5
        \\ㄏㄠˇ|好|-5
        \\ㄋㄧˇ-ㄏㄠˇ|你好|-3
        \\ㄇㄚ˙|嗎|-4
        \\ㄇㄚˊ|麻|-6
        \\
    ));
    defer s.deinit();
    // Toneless, the first syllable mistyped (ㄇ for ㄋ).
    try s.typed("aucla8");
    try s.expectPreedit("你好嗎");
    _ = try s.left(); // focus 嗎: the caret parks after ㄇㄧㄏㄠ
    _ = try s.down();
    // Picking 麻 with a selection key re-decodes; with the caret still
    // there ㄇㄧㄏㄠ was one raw syllable (ㄇㄧㄏㄠ麻).
    const listed = (try s.view()).candidates;
    var slot: ?usize = null;
    for (listed, 0..) |c, i| if (std.mem.eql(u8, c, "麻")) {
        slot = i;
    };
    _ = try s.chr(session_mod.default_keys[slot.?..][0..1], 0, session_mod.default_keys[slot.?..][0..1]);
    try s.expectPreedit("你好麻");
}

test "Part 37: a speculated reranker decision is reused only for the committing key, with equal output" {
    const rerank26 = @import("../rerank26.zig");
    const rows = h.tsv(
        \\ㄋㄧˇ|你|-5
        \\ㄋㄧˇ|妳|-6
        \\ㄏㄠˇ|好|-5
        \\ㄋㄧˇ-ㄏㄠˇ|你好|-3
        \\ㄋㄧˇ-ㄏㄠˇ|妳好|-3.2
        \\
    );
    var commits: [3][]const u8 = undefined;
    var hits: [3]u64 = undefined;
    for (0..3) |mode| {
        const s = try Harness.init(rows);
        defer s.deinit();
        const rr = try rerank26.Reranker.create(t.allocator, try rerank26.testModelDims(t.allocator, 3, 16, 32), 2, false);
        rr.gate = .{ .w = 1e6, .stick = -1e9, .tau = -std.math.inf(f64) };
        s.engine.decoder.rerank26 = rr;
        if (mode == 2) {
            try s.typed("su3");
            _ = try s.session.speculate(); // later keys make it stale
            try s.typed("cl3");
        } else {
            try s.typed("su3cl3");
            if (mode == 1) _ = try s.session.speculate();
        }
        const res = try s.enter();
        commits[mode] = try t.allocator.dupe(u8, res.commit orelse "");
        hits[mode] = rr.stats.spec_hits;
        try t.expect(rr.stats.scored > 0);
    }
    defer for (commits) |c| t.allocator.free(c);
    try t.expectEqualStrings(commits[0], commits[1]);
    try t.expectEqualStrings(commits[0], commits[2]);
    try t.expectEqual(@as(u64, 0), hits[0]);
    try t.expectEqual(@as(u64, 1), hits[1]);
    try t.expectEqual(@as(u64, 0), hits[2]);
}

test "Part 47: a cancelled speculation leaves no decision, and Return computes as usual" {
    const rerank26 = @import("../rerank26.zig");
    const Base = @import("../electra_rerank.zig").Base;
    const rows = h.tsv(
        \\ㄋㄧˇ|你|-5
        \\ㄋㄧˇ|妳|-6
        \\ㄏㄠˇ|好|-5
        \\ㄋㄧˇ-ㄏㄠˇ|你好|-3
        \\ㄋㄧˇ-ㄏㄠˇ|妳好|-3.2
        \\
    );
    var commits: [2][]const u8 = undefined;
    for (0..2) |mode| {
        const s = try Harness.init(rows);
        defer s.deinit();
        const rr = try rerank26.Reranker.create(t.allocator, try rerank26.testModelDims(t.allocator, 3, 16, 32), 2, false);
        rr.gate = .{ .w = 1e6, .stick = -1e9, .tau = -std.math.inf(f64) };
        s.engine.decoder.rerank26 = rr;
        try s.typed("su3cl3");
        if (mode == 1) {
            Base.cancel_requested.store(true, .release);
            const ran = s.session.speculate();
            Base.cancel_requested.store(false, .release);
            try t.expect(!try ran);
            try t.expect(s.session.spec_shown == null);
        }
        const res = try s.enter();
        commits[mode] = try t.allocator.dupe(u8, res.commit orelse "");
        try t.expectEqual(@as(u64, 0), rr.stats.spec_hits);
    }
    defer for (commits) |c| t.allocator.free(c);
    try t.expectEqualStrings(commits[0], commits[1]);
}

test "Part 70: Return may commit a homophone the decoder's pool lacks; the preview and the default do not change" {
    const rerank26 = @import("../rerank26.zig");
    const rows = h.tsv(
        \\ㄋㄧˇ|你|-5
        \\ㄋㄧˇ|妳|-5.5
        \\ㄋㄧˇ|擬|-6
        \\ㄏㄠˇ|好|-5
        \\ㄋㄧˇ-ㄏㄠˇ|你好|-3
        \\
    );
    const Case = struct { positions: usize, off: f64, alone: f64, want: []const u8 };
    for ([_]Case{
        .{ .positions = 0, .off = 0, .alone = -std.math.inf(f64), .want = "你好" }, // off
        .{ .positions = 2, .off = 0, .alone = -std.math.inf(f64), .want = "擬好" }, // never 妳: the keys cannot decide it
        .{ .positions = 2, .off = 500, .alone = -std.math.inf(f64), .want = "你好" }, // handicap too large
        .{ .positions = 2, .off = 0, .alone = std.math.inf(f64), .want = "你好" }, // nothing in the pool, no pass of its own
    }) |c| {
        const s = try Harness.init(rows);
        defer s.deinit();
        const rr = try rerank26.Reranker.create(t.allocator, try rerank26.testModelDims(t.allocator, 3, 16, 32), 1, false);
        // The pool holds the decode top only; score and stay bonus decide (w = 0).
        rr.gate = .{ .w = 0, .stick = -100, .tau = -1e9, .packed_pass = true, .pool_gap = 0 };
        try rr.eval.keepSentence();
        s.engine.decoder.rerank26 = rr;
        s.engine.decoder.rerank26_propose = .{ .positions = c.positions, .min_logit = -std.math.inf(f64), .w = 1, .off = c.off, .alone_min = c.alone };
        try s.typed("su3cl3");
        try s.expectPreedit("你好");
        const res = try s.enter();
        try t.expectEqualStrings(c.want, res.commit orelse "");
        try t.expectEqual(@as(u64, @intFromBool(std.mem.eql(u8, c.want, "擬好"))), rr.stats.proposed_changed);
    }
}

test "Part 76: the head of a long composition is judged before it is committed by itself, only when asked to" {
    const rerank26 = @import("../rerank26.zig");
    const rows = h.tsv(
        \\ㄋㄧˇ|你|-5
        \\ㄏㄠˇ|好|-5
        \\ㄨㄛˇ|我|-5
        \\ㄨㄛˇ|婐|-5.5
        \\ㄋㄧˇ-ㄏㄠˇ|你好|-8
        \\
    );
    var heads: [3][]const u8 = undefined;
    defer for (heads) |x| t.allocator.free(x);
    for (0..3) |mode| { // without a judge, judge without the setting, with it
        const s = try Harness.init(rows);
        defer s.deinit();
        s.engine.settings.auto_commit_syllables = 6;
        if (mode > 0) {
            const rr = try rerank26.Reranker.create(t.allocator, try rerank26.testModelDims(t.allocator, 3, 16, 32), 1, false);
            // Score and stay bonus decide (w = 0): any other reading wins.
            rr.gate = .{ .w = 0, .stick = -100, .tau = -1e9, .packed_pass = true };
            s.engine.decoder.rerank26 = rr;
            s.engine.decoder.rerank26_head = mode == 2;
        }
        var head: ?[]const u8 = null;
        for ("ji3cl3su3cl3su3cl3su3cl3") |ch| {
            const r = try s.chr(&.{ch}, 0, &.{ch});
            if (r.commit) |c| {
                try t.expect(head == null);
                head = try t.allocator.dupe(u8, c);
            }
        }
        heads[mode] = head.?;
    }
    try t.expectEqualStrings(heads[0], heads[1]);
    try t.expect(!std.mem.eql(u8, heads[0], heads[2]));
    try t.expectEqual(heads[0].len, heads[2].len);
    try t.expect(std.mem.indexOf(u8, heads[2], "婐") != null);
}

test "Part 76: one decode at Return serves the revision and the judge" {
    const rerank26 = @import("../rerank26.zig");
    const rows = h.tsv(
        \\ㄋㄧˇ|你|-5
        \\ㄏㄠˇ|好|-5
        \\ㄏㄠˇ|郝|-5.5
        \\ㄇㄚ˙|嗎|-4
        \\ㄨㄛˇ|我|-4
        \\ㄋㄧˇ-ㄏㄠˇ|你好|-8
        \\
    );
    // Toned, with a correction, toneless, and twice in a row (nothing of the first list may reach the second Return).
    for ([_][]const u8{ "su3cl3a87ji3", "su3cl3a87ji3su3cl3" }) |keys| {
        var commits: [2][2][]const u8 = undefined;
        defer for (commits) |x| for (x) |c| t.allocator.free(c);
        for (0..2) |mode| {
            const s = try Harness.init(rows);
            defer s.deinit();
            const rr = try rerank26.Reranker.create(t.allocator, try rerank26.testModelDims(t.allocator, 3, 16, 32), 1, false);
            rr.gate = .{ .w = 0, .stick = -100, .tau = -1e9, .packed_pass = true };
            s.engine.decoder.rerank26 = rr;
            s.engine.decoder.commit_one_decode = mode == 1;
            for (0..2) |i| {
                try s.typed(if (i == 0) keys else "ji3cl3");
                commits[mode][i] = try t.allocator.dupe(u8, (try s.enter()).commit orelse "");
                try t.expect(s.session.commit_list == null);
            }
        }
        for (commits[0], commits[1]) |x, y| try t.expectEqualStrings(x, y);
    }
}
