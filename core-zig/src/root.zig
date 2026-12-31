//! The Misstype core in Zig (docs/zig-port.md): decoding, the session and the
//! C ABI for every platform. It replaced the Swift `MisstypeCore` on
//! 2026-10-09; "port of Sources/MisstypeCore/X.swift" comments name the Swift
//! files this was ported from (last present at commit c89b857).

pub const unicode = @import("unicode.zig");
pub const keyboard = @import("keyboard.zig");
pub const punctuation = @import("punctuation.zig");
pub const composition = @import("composition.zig");
pub const candidate = @import("candidate.zig");
pub const user_lexicon = @import("user_lexicon.zig");
pub const user_dictionary = @import("user_dictionary.zig");
pub const channel = @import("channel.zig");
pub const sparse_lm = @import("sparse_lm.zig");
pub const trigram_lm = @import("trigram_lm.zig");
pub const neural_lm = @import("neural_lm.zig");
pub const electra_rerank = @import("electra_rerank.zig");
pub const syl_enc = @import("syl_enc.zig");
pub const rerank26 = @import("rerank26.zig");
pub const word_model = @import("word_model.zig");
pub const word_lm = @import("word_lm.zig");
pub const homophone = @import("homophone.zig");
pub const lexicon = @import("lexicon.zig");
pub const english = @import("english.zig");
pub const layout = @import("layout.zig");
pub const storage = @import("storage.zig");
pub const touch = @import("touch.zig");
pub const keybindings = @import("keybindings.zig");
pub const session = @import("session.zig");
pub const Lexicon = lexicon.Lexicon;
pub const Syllable = keyboard.Syllable;

test {
    @import("std").testing.refAllDecls(@This());
    // Behavior suites ported from the retired Swift MisstypeCoreTests.
    _ = @import("tests/session_test.zig");
    _ = @import("tests/core_test.zig");
    _ = @import("tests/caret_test.zig");
    _ = @import("tests/latin_digit_test.zig");
    _ = @import("tests/bindings_test.zig");
    _ = @import("tests/keymap_test.zig");
    _ = @import("tests/mixed_test.zig");
    _ = @import("tests/repair_test.zig");
    _ = @import("tests/touch_test.zig");
    _ = @import("tests/channel_test.zig");
    _ = @import("tests/dictionary_test.zig");
    _ = @import("tests/recovery_test.zig");
    _ = @import("dev.zig");
}
