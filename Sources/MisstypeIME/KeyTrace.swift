import AppKit

/// Opt-in local key trace for calibrating typist models
/// (tools/keylog_calibrate.py). Off unless the user turns on Settings >
/// Learning > "Record key codes for calibration" (`MisstypeKeyTrace`).
/// One line per key press: macOS virtual keycode, raw modifier flags and
/// mode bits, never characters or committed text. It stays on this Mac
/// (~/Library/Logs/MisstypeIME-keys.log inside the IME's container) and is
/// never uploaded; the user copies it out to share it.
enum KeyTrace {
    static let defaultsKey = "MisstypeKeyTrace"
    /// About 300k presses per file (several weeks of typing); one rotation.
    private static let maxBytes = 20_000_000

    static var enabled: Bool { UserDefaults.standard.bool(forKey: defaultsKey) }

    private static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MisstypeIME-keys.log")
    }

    /// Format read by tools/keylog_calibrate.py:
    /// `<epoch> key=<code> flags=<NSEvent flags> en=<0|1> latin=<0|1> comp=<0|1>`
    /// where `comp` is whether a composition was open before this key.
    static func record(keyCode: Int, flags: NSEvent.ModifierFlags, english: Bool, latin: Bool, composing: Bool) {
        guard enabled else { return }
        let line = String(format: "%.3f key=%d flags=%lu en=%d latin=%d comp=%d\n",
                          Date().timeIntervalSince1970, keyCode, flags.rawValue,
                          english ? 1 : 0, latin ? 1 : 0, composing ? 1 : 0)
        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > maxBytes {
            let old = url.appendingPathExtension("1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}
