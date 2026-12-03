import Foundation
import TelegramAccountCore
import XCTest
@testable import MessagingBridge

final class LocalizationTests: XCTestCase {
    private func catalog(_ language: AppLanguage) throws -> [String: String] {
        let l10n = L10n(language: language)
        XCTAssertEqual(l10n.bundle.bundleURL.lastPathComponent, "\(language.rawValue).lproj")
        let url = try XCTUnwrap(l10n.bundle.url(forResource: "Localizable", withExtension: "strings"))
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
    }

    func testResourceKeysAndFormatSlotsMatchAndRender() throws {
        let russian = try catalog(.ru)
        let english = try catalog(.en)
        XCTAssertFalse(russian.isEmpty)
        XCTAssertEqual(Set(russian.keys), Set(english.keys))
        let regex = try NSRegularExpression(pattern: "%(?:([1-9][0-9]*)\\$@|%)")
        for (key, ru) in russian {
            let en = try XCTUnwrap(english[key], key)
            let slots: (String) -> [Int] = { template in
                let fullRange = NSRange(template.startIndex..., in: template)
                let remainder = regex.stringByReplacingMatches(in: template, range: fullRange, withTemplate: "")
                XCTAssertFalse(remainder.contains("%"), key)
                return regex.matches(in: template, range: fullRange).compactMap { match in
                    Range(match.range(at: 1), in: template).flatMap { Int(template[$0]) }
                }.sorted()
            }
            let positions = slots(ru)
            XCTAssertEqual(positions, slots(en), key)
            guard let count = positions.max() else { continue }
            let args = (1...count).map { "[slot\($0)%99$@]" }
            XCTAssertEqual(Set(positions), Set(1...count), key)
            for language in AppLanguage.allCases {
                let rendered = L10n(language: language).render(key, arguments: args)
                for arg in args { XCTAssertTrue(rendered.contains(arg), key) }
            }
        }
        let dynamicKeys = RelayStage.allCases.map { "relay_stage.\($0.rawValue)" }
            + TelegramErrorCategory.allCases.map { "auth.error.\($0.rawValue)" }
            + AuthRequestKind.allCases.map { "auth.request.\($0.rawValue)" }
        for key in dynamicKeys { XCTAssertNotNil(english[key], key) }
    }

    func testSignedCandidateLoadsBothCatalogsWhenProvided() throws {
        guard let app = ProcessInfo.processInfo.environment["BRIDGE_STICKER_TEST_APP"] else { return }
        let application = try XCTUnwrap(Bundle(path: app))
        let resourceURL = try XCTUnwrap(application.url(forResource: "MessagingBridge_MessagingBridge",
                                                       withExtension: "bundle"))
        let resources = try XCTUnwrap(Bundle(url: resourceURL))
        XCTAssertEqual(L10n(language: .ru, resources: resources).render("settings"), "Настройки")
        XCTAssertEqual(L10n(language: .en, resources: resources).render("settings"), "Settings")
        XCTAssertEqual(L10n(language: .en, resources: resources).render("pair.active"), "active")
    }

    func testLanguagePreferencePersistsInIsolatedDomain() throws {
        let name = "MessagingBridgeTests.Language.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        XCTAssertEqual(AppLanguage.load(from: defaults), .ru)
        AppLanguage.en.save(to: defaults)
        XCTAssertEqual(AppLanguage.load(from: try XCTUnwrap(UserDefaults(suiteName: name))), .en)
        AppLanguage.ru.save(to: defaults)
        XCTAssertEqual(AppLanguage.load(from: defaults), .ru)
    }

    @MainActor
    func testRenderedConnectionsAuthRecoveryAndLegacyJournal() {
        let event = AccountTwoRoutesJournal.Event.parse("routeSend.a.toTG.success")
        let auth = BridgeStatus.authFailed(.phone, .phoneInvalid, code: 400)
        let page = MaxPageLoad.recovering(attempt: 2, waiting: true)

        L10n.$override.withValue(L10n(language: .ru)) {
            XCTAssertEqual(ServiceConnection.connected.title, "Подключено")
            XCTAssertEqual(ServiceConnection.authenticationRequired.title, "Требуется вход")
            XCTAssertEqual(page.title, "Ожидаем восстановления MAX. Следующая попытка: 2 из 3.")
            XCTAssertEqual(auth.displayText, "Ошибка на шаге «номер телефона»: неверный номер телефона (код 400)")
            XCTAssertEqual(event.displayText, "Маршрут A · MAX → Telegram: подтверждено")
            XCTAssertEqual(L10n.days(1), "1 день")
            XCTAssertEqual(L10n.days(7), "7 дней")
        }
        L10n.$override.withValue(L10n(language: .en)) {
            XCTAssertEqual(ServiceConnection.connected.title, "Connected")
            XCTAssertEqual(ServiceConnection.authenticationRequired.title, "Sign-in required")
            XCTAssertEqual(page.title, "Waiting to recover MAX. Next attempt: 2 of 3.")
            XCTAssertEqual(auth.displayText, "Error at “phone number”: invalid phone number (code 400)")
            XCTAssertEqual(BridgeStatus.authPending(.code, seconds: 20).displayText,
                           "Waiting up to 20 s for TDLib to respond to “Telegram code”. You can retry manually.")
            XCTAssertEqual(event.displayText, "Route A · MAX → Telegram: confirmed")
            XCTAssertEqual(L10n.days(1), "1 day")
            XCTAssertEqual(L10n.days(7), "7 days")
            XCTAssertEqual(L10n.text("service_status", "Чат %2$@", "Connected"), "Чат %2$@: Connected")
        }
    }
}
