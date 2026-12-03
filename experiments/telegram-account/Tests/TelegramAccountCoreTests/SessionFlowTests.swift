import XCTest
@testable import TelegramAccountCore

/// Проверка ПОТОКА состояний на поддельных обновлениях: какой запрос уходит после
/// каждого шага закреплённого TDLib. Живая авторизация здесь не выполняется.
final class SessionFlowTests: XCTestCase {
    private final class CapturingTransport: TDLibTransport {
        private let lock = NSLock()
        private(set) var sent: [String] = []

        func send(_ json: String) {
            lock.lock()
            sent.append(json)
            lock.unlock()
        }

        func receive(timeout: Double) -> String? { nil }
        func execute(_ json: String) -> String? { nil }
        func close() {}

        func snapshot() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return sent
        }
    }

    private final class EventLog {
        var events: [SessionEvent] = []
    }

    private func authUpdate(_ name: String) -> String {
        "{\"@type\":\"updateAuthorizationState\",\"authorization_state\":{\"@type\":\"\(name)\"}}"
    }

    private func lastSent(_ transport: CapturingTransport) -> String {
        guard let last = transport.snapshot().last else {
            XCTFail("запрос не отправлен")
            return ""
        }
        return last
    }

    func testKeyTravelsWithParametersAndPhoneStepDoesNotSendAnything() {
        let transport = CapturingTransport()
        let log = EventLog()
        let controller = SessionController(transport: transport) { log.events.append($0) }
        let key = Data(repeating: 3, count: 32)

        controller.applyParameters(
            apiID: 123, apiHash: SecretString("MOCK_HASH"), key: key,
            databaseDirectory: "/SYNTHETIC/tdlib"
        )
        controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))

        let requests = transport.snapshot()
        XCTAssertEqual(requests.count, 1)
        let parameters = TDJSON.parse(lastSent(transport)) ?? [:]
        XCTAssertEqual(TDJSON.string(parameters, "@type"), "setTdlibParameters")
        XCTAssertEqual(TDJSON.string(parameters, "database_encryption_key"), key.base64EncodedString())
        XCTAssertTrue(log.events.contains(.safe(.authSucceeded(.parameters))))
        XCTAssertFalse(log.events.map(String.init(describing:)).joined().contains(key.base64EncodedString()))
    }

    func testEachAuthStepSendsCorrectPinnedFunction() {
        let transport = CapturingTransport()
        let controller = SessionController(transport: transport) { _ in }

        controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))
        controller.submitPhone(SecretString("+10000000000"))
        controller.processIncoming("{\"@type\":\"mockFlush\"}")
        XCTAssertTrue(lastSent(transport).contains("\"@type\":\"setAuthenticationPhoneNumber\""))

        controller.processIncoming(authUpdate("authorizationStateWaitEmailAddress"))
        XCTAssertEqual(transport.snapshot().count, 1)
        controller.submitEmailAddress(SecretString("mock@example.invalid"))
        controller.processIncoming("{\"@type\":\"mockFlush\"}")
        XCTAssertEqual(TDJSON.string(TDJSON.parse(lastSent(transport)) ?? [:], "@extra"), "SPIKE_AUTH_EMAIL_ADDRESS:2")

        controller.processIncoming(authUpdate("authorizationStateWaitEmailCode"))
        XCTAssertEqual(transport.snapshot().count, 2)
        controller.submitEmailCode(SecretString("MOCK_EMAIL_CODE"))
        controller.processIncoming("{\"@type\":\"mockFlush\"}")
        XCTAssertEqual(TDJSON.string(TDJSON.parse(lastSent(transport)) ?? [:], "@extra"), "SPIKE_AUTH_EMAIL_CODE:3")

        controller.processIncoming(authUpdate("authorizationStateWaitCode"))
        controller.submitCode(SecretString("000000"))
        controller.processIncoming("{\"@type\":\"mockFlush\"}")
        XCTAssertTrue(lastSent(transport).contains("\"@type\":\"checkAuthenticationCode\""))

        controller.processIncoming(authUpdate("authorizationStateWaitPassword"))
        controller.submitPassword(SecretString("MOCK_2FA"))
        controller.processIncoming("{\"@type\":\"mockFlush\"}")
        XCTAssertTrue(lastSent(transport).contains("\"@type\":\"checkAuthenticationPassword\""))

        controller.processIncoming(authUpdate("authorizationStateReady"))
        controller.requestGroups()
        controller.processIncoming("{\"@type\":\"mockFlush\"}")
        let groups = lastSent(transport)
        XCTAssertTrue(groups.contains("\"@type\":\"getChats\""))
        XCTAssertFalse(groups.contains("offset_order"))
        XCTAssertFalse(groups.contains("offset_chat_id"))
    }

    func testStartupUpdateAndExtraResponseAreDistinguished() {
        let transport = CapturingTransport()
        let log = EventLog()
        let controller = SessionController(transport: transport) { log.events.append($0) }

        controller.processIncoming(
            "{\"@type\":\"updateOption\",\"name\":\"version\","
                + "\"value\":{\"@type\":\"optionValueString\",\"value\":\"MOCK_VERSION\"}}"
        )
        XCTAssertTrue(log.events.contains(.safe(.startupOptionVersion("MOCK_VERSION"))))
        XCTAssertFalse(log.events.contains(.safe(.optionVersionResponse("MOCK_VERSION"))))

        controller.processIncoming(
            "{\"@type\":\"optionValueString\",\"value\":\"MOCK_VERSION\","
                + "\"@extra\":\"SPIKE_VERSION_PROBE\"}"
        )
        XCTAssertTrue(log.events.contains(.safe(.optionVersionResponse("MOCK_VERSION"))))
    }
}
