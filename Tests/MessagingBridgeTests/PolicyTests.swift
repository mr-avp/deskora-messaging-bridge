import XCTest
@testable import MessagingBridge
final class PolicyTests: XCTestCase {
    func testPrivateChatNeverPasses() {
        XCTAssertFalse(RelayPolicy.accept(chat: "private", allowed: "family", text: "Код 123456"))
        XCTAssertFalse(RelayPolicy.accept(chat: "", allowed: "", text: "hello"))
    }
    func testEchoAndBotsNeverPass() {
        let echo = "Анна · MAX:\nПривет\u{2063}семейный-мост\u{2063}"
        XCTAssertFalse(RelayPolicy.accept(chat: "family", allowed: "family", text: echo))
        XCTAssertFalse(RelayPolicy.accept(chat: "family", allowed: "family", text: "hello", bot: true))
    }
    func testVisibleAndInvisibleServiceMarkersNeverPass() {
        XCTAssertFalse(RelayPolicy.accept(chat: "family", allowed: "family", text: "привет\u{2063}семейный-мост\u{2063}"))
        XCTAssertFalse(RelayPolicy.accept(chat: "family", allowed: "family", text: "привет\u{2063}\u{200B}\u{2063}\u{200B}\u{2063}"))
    }
    func testRenderUsesRealNameWithoutGenericSource() {
        let text = RelayPolicy.render(author: "Анна", text: "Привет")
        XCTAssertFalse(text.contains("семейный-мост"))
        XCTAssertFalse(text.contains("Участник"))
        XCTAssertTrue(text.hasPrefix("Анна:\n"))
    }
    func testTelegramRenderBoldEscapesHTML() {
        let text = RelayPolicy.renderTelegram(author: "Анна <тест>", text: "a & b")
        XCTAssertEqual(text, "<b>Анна &lt;тест&gt;</b>:\na &amp; b")
        XCTAssertTrue(text.hasPrefix("<b>"))
    }
    func testFamilyTextPasses() {
        XCTAssertTrue(RelayPolicy.accept(chat: "family", allowed: "family", text: "Привет"))
    }
    func testMediaWithoutTextPasses() {
        XCTAssertTrue(RelayPolicy.accept(chat: "family", allowed: "family", text: "", hasMedia: true))
        XCTAssertFalse(RelayPolicy.accept(chat: "family", allowed: "family", text: "", hasMedia: false))
    }

    // MARK: - Forward signature (none / author / author + source)

    /// Explicit `.author` defaults must reproduce the historical behavior byte
    /// for byte, so existing renders never change when the setting is absent.
    func testDefaultSignatureMatchesHistoricalRender() {
        XCTAssertEqual(
            RelayPolicy.render(author: "Анна", text: "Привет"),
            RelayPolicy.render(author: "Анна", text: "Привет", source: .max, signature: .author))
        XCTAssertEqual(
            RelayPolicy.renderTelegram(author: "Анна", text: "Привет"),
            RelayPolicy.renderTelegram(author: "Анна", text: "Привет", source: .telegram, signature: .author))
        XCTAssertEqual(
            RelayPolicy.plainParts(author: "Анна", text: "Привет", limit: 100),
            RelayPolicy.plainParts(author: "Анна", text: "Привет", limit: 100, source: .max, signature: .author))
        XCTAssertEqual(
            RelayPolicy.telegramParts(author: "Анна", text: "Привет", limit: 100),
            RelayPolicy.telegramParts(author: "Анна", text: "Привет", limit: 100, source: .telegram, signature: .author))
    }

    /// No signature: no label, no colon, no empty line — in every renderer.
    func testSignatureNoneRemovesLabelColonAndEmptyLine() {
        XCTAssertEqual(RelayPolicy.render(author: "Анна", text: "Привет", source: .max, signature: .none),
                       "Привет")
        XCTAssertEqual(RelayPolicy.renderTelegram(author: "Анна", text: "Привет", source: .telegram, signature: .none),
                       "Привет")
        XCTAssertEqual(RelayPolicy.plainParts(author: "Анна", text: "Привет", limit: 100, source: .max, signature: .none),
                       ["Привет"])
        XCTAssertEqual(RelayPolicy.telegramParts(author: "Анна", text: "Привет", limit: 100, source: .telegram, signature: .none),
                       ["Привет"])
        // An empty body yields no parts at all — no label-only caption remains.
        XCTAssertEqual(RelayPolicy.plainParts(author: "Анна", text: "", limit: 100, source: .max, signature: .none), [])
        XCTAssertEqual(RelayPolicy.telegramParts(author: "Анна", text: "", limit: 100, source: .telegram, signature: .none), [])
    }

    /// Author + source: the brand label follows the name in parentheses.
    func testSignatureAuthorAndSourceAppendsBrand() {
        XCTAssertEqual(RelayPolicy.render(author: "Анна", text: "Привет", source: .max, signature: .authorAndSource),
                       "Анна (MAX):\nПривет")
        XCTAssertEqual(RelayPolicy.render(author: "Анна", text: "Привет", source: .telegram, signature: .authorAndSource),
                       "Анна (Telegram):\nПривет")
        XCTAssertEqual(RelayPolicy.plainParts(author: "Анна", text: "Привет", limit: 100,
                                              source: .telegram, signature: .authorAndSource),
                       ["Анна (Telegram):\nПривет"])
        XCTAssertEqual(RelayPolicy.telegramParts(author: "Анна", text: "Привет", limit: 100,
                                                 source: .max, signature: .authorAndSource),
                       ["<b>Анна (MAX)</b>:\nПривет"])
    }

    /// Escaping is preserved exactly as before in all signature modes.
    func testSignatureKeepsHTMLEscaping() {
        XCTAssertEqual(RelayPolicy.renderTelegram(author: "Анна <x>", text: "a & b",
                                                  source: .telegram, signature: .none),
                       "a &amp; b")
        XCTAssertEqual(RelayPolicy.renderTelegram(author: "Анна <x>", text: "a & b",
                                                  source: .telegram, signature: .authorAndSource),
                       "<b>Анна &lt;x&gt; (Telegram)</b>:\na &amp; b")
        XCTAssertEqual(RelayPolicy.plainParts(author: "Анна", text: "<b> &amp; a", limit: 100,
                                              source: .max, signature: .none),
                       ["<b> &amp; a"], "plain parts stay verbatim in every mode")
    }

    /// Without a signature the whole limit is available on every part,
    /// grapheme clusters are never split, and plain parts round-trip.
    func testSignatureNoneSplitLimitsGraphemesAndRoundtrip() {
        let text = String(repeating: "а", count: 17)
        let parts = RelayPolicy.plainParts(author: "Имя", text: text, limit: 10,
                                           source: .max, signature: .none)
        XCTAssertEqual(parts, ["аааааааааа", "ааааааа"], "the full limit is usable without a prefix")
        XCTAssertEqual(parts.joined(), text, "plain parts round-trip the original text")

        let flag = "🇷🇺🇷🇺🇷🇺" // each flag is 2 graphemes / 4 UTF-16 units
        let flagParts = RelayPolicy.telegramParts(author: "Имя", text: flag, limit: 8,
                                                  source: .telegram, signature: .none)
        XCTAssertTrue(flagParts.allSatisfy { RelayPolicy.visibleUTF16Count($0) <= 8 })
        XCTAssertEqual(flagParts.joined(), flag, "flags are never split across parts")

        let zwj = "👨‍👩‍👧‍👦x" // one wide ZWJ family + one plain character
        let zwjParts = RelayPolicy.plainParts(author: "Имя", text: zwj, limit: 2,
                                              source: .max, signature: .none)
        XCTAssertEqual(zwjParts, ["👨‍👩‍👧‍👦", "x"], "a ZWJ cluster wider than the budget stays whole")
    }

    /// The signed path still respects its own budget accounting: the label is
    /// trimmed to half the limit and the first part absorbs the remainder.
    func testSignatureAuthorAndSourceSplitRespectsBudget() {
        let text = String(repeating: "b", count: 30)
        let parts = RelayPolicy.telegramParts(author: "Анна", text: text, limit: 20,
                                              source: .max, signature: .authorAndSource)
        // "Анна (MAX)" (10 units) is trimmed to the 20/2-2 = 8-unit budget.
        XCTAssertEqual(parts.first, "<b>Анна (MA</b>:\n" + String(repeating: "b", count: 10))
        XCTAssertTrue(parts.allSatisfy { RelayPolicy.visibleUTF16Count($0) <= 20 })
        XCTAssertTrue(parts.dropFirst().allSatisfy { !$0.contains(":") },
                      "continuation parts never repeat the label")
    }

    /// The setting round-trips through UserDefaults; unknown or missing values
    /// fall back to the historical default.
    func testForwardSignaturePersistenceRoundTripAndFallback() {
        let suite = "MessagingBridgeTests.Signature.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ForwardSignature.load(from: defaults), .author, "missing key keeps the default")
        for signature in ForwardSignature.allCases {
            signature.save(to: defaults)
            XCTAssertEqual(defaults.string(forKey: ForwardSignature.defaultsKey), signature.rawValue)
            XCTAssertEqual(ForwardSignature.load(from: defaults), signature)
        }
        defaults.set("not-a-signature", forKey: ForwardSignature.defaultsKey)
        XCTAssertEqual(ForwardSignature.load(from: defaults), .author, "unknown value falls back to .author")
    }

    /// The localized picker titles resolve to their catalog keys and the
    /// examples mirror the rendered layout in both languages.
    func testForwardSignatureUITextsResolve() {
        let keys: [ForwardSignature: String] = [
            .none: "forward_signature_none",
            .author: "forward_signature_author",
            .authorAndSource: "forward_signature_author_and_source"
        ]
        for (signature, key) in keys {
            XCTAssertEqual(signature.pickerTitle, L10n.text(key))
            XCTAssertFalse(signature.pickerTitle.isEmpty)
            XCTAssertFalse(signature.exampleText.isEmpty)
        }
        // Layout mirrors: none has no separator; the others look like the render.
        XCTAssertFalse(ForwardSignature.none.exampleText.contains(":"))
        XCTAssertTrue(ForwardSignature.author.exampleText.contains(": "))
        XCTAssertTrue(ForwardSignature.authorAndSource.exampleText.contains(" (MAX): "))
    }
}
