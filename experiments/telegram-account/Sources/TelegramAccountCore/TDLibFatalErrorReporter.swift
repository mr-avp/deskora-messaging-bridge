import Foundation
import Darwin

/// Content-free diagnostic extracted from TDLib's fatal-error callback.
///
/// TDLib installs a process-wide callback (`td_set_log_fatal_error_callback`)
/// and calls it right before `abort()` — for example after a failed binlog
/// write in `Binlog::flush()`. The message itself is untrusted and may contain
/// absolute paths, session details or arbitrary text, so it is never kept:
/// only an allowlisted category, a sanitized source basename and a bounded
/// line number survive.
public struct TDLibFatalDiagnostic: Equatable, Sendable {
    /// Closed set derived from message keywords only. Raw text never leaves
    /// `parse(_:)`.
    public enum Category: String, Codable, CaseIterable, Sendable {
        case disk
        case io
        case permission
        case other
    }

    /// The callback argument is bounded to this many bytes before any parsing.
    public static let maxMessageBytes = 4096
    /// Hard cap for the source basename kept in the record.
    public static let maxSourceLength = 40

    public let category: Category
    /// Basename only (for example `Binlog.cpp`); never a full path.
    public let source: String?
    /// 1-based line, bounded to 1...999_999.
    public let line: Int?

    public init(category: Category, source: String? = nil, line: Int? = nil) {
        self.category = category
        self.source = Self.sanitizedBasename(source)
        self.line = line.flatMap { (1...999_999).contains($0) ? $0 : nil }
    }

    /// Parse an untrusted fatal message into a content-free diagnostic.
    public static func parse(_ message: String) -> TDLibFatalDiagnostic {
        let capped = Self.capped(message)
        let location = Self.sourceLocation(in: capped)
        return TDLibFatalDiagnostic(category: Self.category(in: capped),
                                    source: location?.source,
                                    line: location?.line)
    }

    // MARK: - Bounds and categories

    /// Cut to a hard byte budget (and at the first NUL) so a huge or binary
    /// message cannot slow the abort path or leak more than the cap.
    static func capped(_ message: String) -> String {
        let bytes = message.utf8.prefix(maxMessageBytes)
        if let nul = bytes.firstIndex(of: 0) {
            return String(decoding: bytes[..<nul], as: UTF8.self)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Keyword-only classification, most specific first. No message text is
    /// retained in the result.
    static func category(in message: String) -> Category {
        let lower = capped(message).lowercased()
        for keyword in permissionKeywords where lower.contains(keyword) { return .permission }
        for keyword in diskKeywords where lower.contains(keyword) { return .disk }
        for keyword in ioKeywords where lower.contains(keyword) { return .io }
        return .other
    }

    private static let permissionKeywords = [
        "permission denied", "operation not permitted", "access denied",
        "eacces", "eperm", "read-only file system"
    ]
    private static let diskKeywords = [
        "no space left", "enospc", "disk full", "disk quota", "quota exceeded",
        "not enough space", "out of disk space"
    ]
    private static let ioKeywords = [
        "input/output error", "i/o error", "io error", "eio", "cannot write",
        "can't write", "failed to write", "write failed", "binlog", "flush",
        "fsync", "not writable"
    ]

    // MARK: - Source location (basename + line only)

    private static let colon = UInt8(ascii: ":")
    private static let dot = UInt8(ascii: ".")
    private static let slash = UInt8(ascii: "/")
    private static let backslash = UInt8(ascii: "\\")
    private static let sourceExtensions = [".cpp", ".hpp", ".cxx", ".cc", ".mm", ".h", ".c"]

    /// Find the last `Name.ext:LINE` occurrence in the capped message and keep
    /// only the basename plus the number. Anything unparseable yields `nil`.
    static func sourceLocation(in message: String) -> (source: String, line: Int)? {
        let bytes = Array(message.utf8)
        guard !bytes.isEmpty else { return nil }
        var best: (source: String, line: Int)?
        var index = 0
        while index < bytes.count {
            defer { index += 1 }
            guard bytes[index] == colon else { continue }
            var cursor = index + 1
            var digits = 0
            while cursor < bytes.count, isASCIIDigit(bytes[cursor]), digits < 6 {
                digits += 1
                cursor += 1
            }
            guard digits > 0 else { continue }
            if cursor < bytes.count, isASCIIDigit(bytes[cursor]) { continue }
            var start = index
            while start > 0, isSourceTokenByte(bytes[start - 1]) { start -= 1 }
            guard start < index, index - start <= 96 else { continue }
            let token = String(decoding: bytes[start..<index], as: UTF8.self)
            let unixBase = token.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? token
            let base = unixBase.split(separator: "\\", omittingEmptySubsequences: false).last.map(String.init) ?? unixBase
            guard hasSourceExtension(base), let valid = sanitizedBasename(base) else { continue }
            let number = String(decoding: bytes[(index + 1)..<cursor], as: UTF8.self)
            guard let line = Int(number), (1...999_999).contains(line) else { continue }
            best = (valid, line)
            index = cursor - 1
        }
        return best
    }

    /// Basenames are limited to an allowlisted character set and length, so no
    /// path separator, whitespace, secret or message fragment can pass through.
    static func sanitizedBasename(_ raw: String?) -> String? {
        guard let value = raw, !value.isEmpty, value.utf8.count <= maxSourceLength else { return nil }
        let allowed: (Character) -> Bool = { character in
            character.isASCII && (character.isLetter || character.isNumber
                || character == "_" || character == "+" || character == "-" || character == ".")
        }
        guard value.allSatisfy(allowed), !value.contains(".."),
              value.first != ".", value.last != "." else { return nil }
        return value
    }

    private static func hasSourceExtension(_ name: String) -> Bool {
        sourceExtensions.contains { name.hasSuffix($0) }
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool { byte >= 48 && byte <= 57 }

    private static func isSourceTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 48...57, 65...90, 97...122,
             UInt8(ascii: "_"), UInt8(ascii: "+"), UInt8(ascii: "-"),
             dot, slash, backslash:
            return true
        default:
            return false
        }
    }
}

/// Process-wide registration for TDLib's fatal-error callback.
///
/// Registration happens once per transport initialization; delivery is a
/// single optional sink installed by the host app (the journal). The handler
/// must be safe inside TDLib's abort path: it never logs, never throws, never
/// waits for a lock another thread may hold (a try-lock skips the record on
/// contention) and never re-enters itself. When no sink is installed the
/// diagnostic is simply dropped.
public enum TDLibFatalErrorReporting {
    /// Callback signature from `td_set_log_fatal_error_callback`.
    typealias Callback = @convention(c) (UnsafePointer<CChar>?) -> Void

    private static let state = State()

    /// Install or clear the host sink. Safe from any thread; the journal sink
    /// itself appends off the main actor and skips on contention.
    public static func install(_ sink: ((TDLibFatalDiagnostic) -> Void)?) {
        state.setSink(sink)
    }

    /// Register our callback on a freshly opened libtdjson handle. Called from
    /// `DlopenTDLibTransport.init` before the client exists, so a fatal error
    /// during initialization is captured too. Missing Symbols are tolerated:
    /// an older library simply leaves the feature off.
    @discardableResult
    public static func registerOnce(handle: UnsafeMutableRawPointer) -> Bool {
        guard let symbol = dlsym(handle, "td_set_log_fatal_error_callback") else { return false }
        let setter = unsafeBitCast(symbol, to: (@convention(c) (Callback) -> Void).self)
        setter(tdFatalErrorCallback)
        return true
    }

    /// The `@convention(c)` entry point. Internal so tests can drive it with
    /// synthetic messages without loading TDLib.
    static func handle(_ message: UnsafePointer<CChar>?) {
        guard let message else { return }
        let length = strnlen(message, TDLibFatalDiagnostic.maxMessageBytes)
        let text = String(decoding: UnsafeRawBufferPointer(start: message, count: length), as: UTF8.self)
        state.deliver(TDLibFatalDiagnostic.parse(text))
    }

    private final class State {
        private var lock = os_unfair_lock_s()
        private var sink: ((TDLibFatalDiagnostic) -> Void)?

        func setSink(_ newSink: ((TDLibFatalDiagnostic) -> Void)?) {
            os_unfair_lock_lock(&lock)
            sink = newSink
            os_unfair_lock_unlock(&lock)
        }

        /// Try-lock only: a re-entrant or concurrent fatal delivery skips its
        /// record instead of deadlocking or waiting behind another thread.
        func deliver(_ diagnostic: TDLibFatalDiagnostic) {
            guard os_unfair_lock_trylock(&lock) else { return }
            let handler = sink
            handler?(diagnostic)
            os_unfair_lock_unlock(&lock)
        }
    }
}

/// Free function so it can be passed to C without captures.
private func tdFatalErrorCallback(_ message: UnsafePointer<CChar>?) {
    TDLibFatalErrorReporting.handle(message)
}
