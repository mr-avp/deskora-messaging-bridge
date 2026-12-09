import XCTest
@testable import TelegramAccountCore

/// Synthetic messages only. No TDLib is loaded, no file is read and no real
/// session, log or crash report is touched.
final class TDLibFatalDiagnosticTests: XCTestCase {
    override func tearDown() {
        TDLibFatalErrorReporting.install(nil)
        super.tearDown()
    }

    func testCategoryComesFromKeywordsOnly() {
        let fixtures: [(String, TDLibFatalDiagnostic.Category)] = [
            ("Binlog.cpp:432: r_written.ensure() failed: Can't write to binlog file", .io),
            ("flush failed: input/output error", .io),
            ("open /private/x/td.binlog: Permission denied", .permission),
            ("EPERM: operation not permitted", .permission),
            ("Read-only file system", .permission),
            ("write failed: No space left on device", .disk),
            ("ENOSPC while growing database", .disk),
            ("disk quota exceeded", .disk),
            ("some unrelated failure", .other),
            ("", .other)
        ]
        for (message, expected) in fixtures {
            XCTAssertEqual(TDLibFatalDiagnostic.parse(message).category, expected, message)
        }
    }

    func testSourceIsBasenameAndLineIsBounded() {
        let fullPath = TDLibFatalDiagnostic.parse(
            "Check failed: /Users/PRIVATE/td/tddb/Binlog.cpp:432: write failed")
        XCTAssertEqual(fullPath.source, "Binlog.cpp")
        XCTAssertEqual(fullPath.line, 432)

        let windows = TDLibFatalDiagnostic.parse(#"C:\build\td\Binlog.cpp:12: failed"#)
        XCTAssertEqual(windows.source, "Binlog.cpp")
        XCTAssertEqual(windows.line, 12)

        let noLocation = TDLibFatalDiagnostic.parse("cannot write binlog")
        XCTAssertNil(noLocation.source)
        XCTAssertNil(noLocation.line)

        // A candidate without an allowlisted extension is not a source location.
        XCTAssertNil(TDLibFatalDiagnostic.parse("version 12:30:45 crashed").source)
        XCTAssertNil(TDLibFatalDiagnostic.parse("https://example.invalid:8443 failed").source)
        // Too many digits is not a line number.
        XCTAssertNil(TDLibFatalDiagnostic.parse("Binlog.cpp:1234567 failed").line)
    }

    func testPathTraversalAndOverlongBasenamesAreRejected() {
        XCTAssertNil(TDLibFatalDiagnostic.parse("../../etc/passwd:1 failed").source)
        let overlong = String(repeating: "a", count: 200) + ".cpp"
        XCTAssertNil(TDLibFatalDiagnostic.parse("/tmp/\(overlong):2 failed").source)
        // Constructor sanitizes even when fields are supplied directly.
        XCTAssertNil(TDLibFatalDiagnostic(category: .io, source: "../secret", line: 1).source)
        XCTAssertNil(TDLibFatalDiagnostic(category: .io, source: "Binlog.cpp", line: 0).line)
        XCTAssertNil(TDLibFatalDiagnostic(category: .io, source: "Binlog.cpp", line: 1_000_000).line)
    }

    func testUnparseableAndHugeInputStaysOtherAndBounded() {
        let unparseable = "\u{FFFD}\u{0}not a known failure"
        let diagnostic = TDLibFatalDiagnostic.parse(unparseable)
        XCTAssertEqual(diagnostic, TDLibFatalDiagnostic(category: .other))

        let huge = String(repeating: "x", count: 1_000_000)
        XCTAssertEqual(TDLibFatalDiagnostic.parse(huge), TDLibFatalDiagnostic(category: .other))

        // Keywords beyond the byte cap are deliberately ignored.
        let keywordBeyondCap = String(repeating: "x", count: TDLibFatalDiagnostic.maxMessageBytes)
            + " permission denied Binlog.cpp:9"
        let capped = TDLibFatalDiagnostic.parse(keywordBeyondCap)
        XCTAssertEqual(capped, TDLibFatalDiagnostic(category: .other))

        // A source location may sit anywhere inside the capped prefix.
        let withLocation = String(repeating: "x", count: 100) + " /tmp/Binlog.cpp:77 write failed"
        XCTAssertEqual(TDLibFatalDiagnostic.parse(withLocation).source, "Binlog.cpp")
        XCTAssertEqual(TDLibFatalDiagnostic.parse(withLocation).line, 77)
    }

    func testHandlerWithoutSinkDropsMessage() {
        TDLibFatalErrorReporting.install(nil)
        withFatalMessage("Binlog.cpp:432: cannot write binlog") { pointer in
            TDLibFatalErrorReporting.handle(pointer)
        }
        withFatalMessage("") { pointer in
            TDLibFatalErrorReporting.handle(pointer)
        }
        TDLibFatalErrorReporting.handle(nil)
        // Reaching this point without a crash is the assertion.
    }

    func testHandlerDeliversContentFreeRecord() {
        var received: [TDLibFatalDiagnostic] = []
        TDLibFatalErrorReporting.install { received.append($0) }
        let message = "Check failed: /Users/PRIVATE/td/tddb/Binlog.cpp:432: "
            + "PRIVATE_TOKEN 123456789:AAsecretvalue write failed"
        withFatalMessage(message) { pointer in
            TDLibFatalErrorReporting.handle(pointer)
        }
        XCTAssertEqual(received, [TDLibFatalDiagnostic(category: .io, source: "Binlog.cpp", line: 432)])
        let described = String(describing: received)
        for leaked in ["PRIVATE", "Users", "123456789", "AAsecretvalue", "/"] {
            XCTAssertFalse(described.contains(leaked), leaked)
        }
    }

    func testHandlerToleratesInvalidUTF8() {
        var received: [TDLibFatalDiagnostic] = []
        TDLibFatalErrorReporting.install { received.append($0) }
        var bytes: [UInt8] = [0xFF, 0xFE, 0xC0, 0x20]
        bytes.append(contentsOf: Array("Binlog.cpp:5 write failed".utf8))
        bytes.append(0)
        bytes.withUnsafeBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: bytes.count) { pointer in
                TDLibFatalErrorReporting.handle(pointer)
            }
        }
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.category, .io)
        XCTAssertEqual(received.first?.source, "Binlog.cpp")
        XCTAssertEqual(received.first?.line, 5)
    }

    func testReentrantDeliverySkipsInsteadOfDeadlocking() {
        var deliveries = 0
        var nestedDeliveries = 0
        TDLibFatalErrorReporting.install { _ in
            deliveries += 1
            self.withFatalMessage("Binlog.cpp:1: write failed") { pointer in
                TDLibFatalErrorReporting.handle(pointer)
                nestedDeliveries += 1 // runs, but the nested record must be skipped
            }
        }
        withFatalMessage("Binlog.cpp:2: write failed") { pointer in
            TDLibFatalErrorReporting.handle(pointer)
        }
        XCTAssertEqual(deliveries, 1)
        XCTAssertEqual(nestedDeliveries, 1)
    }

    func testRegistrationWithoutSymbolIsTolerated() throws {
        TDLibFatalErrorReporting.install(nil)
        let handle = try XCTUnwrap(dlopen("/usr/lib/libSystem.B.dylib", RTLD_NOW | RTLD_LOCAL))
        defer { dlclose(handle) }
        XCTAssertFalse(TDLibFatalErrorReporting.registerOnce(handle: handle))
    }

    // MARK: - Helpers

    private func withFatalMessage(_ text: String, _ body: (UnsafePointer<CChar>) -> Void) {
        text.withCString { pointer in body(pointer) }
    }
}
