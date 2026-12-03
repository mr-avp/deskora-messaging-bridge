import XCTest
@testable import TelegramAccountCore

/// Синтетические ответы/ошибки TDLib. Живая авторизация, сеть и реальные секреты
/// здесь не используются: проверяется только путь UI -> очередь -> транспорт и
/// безопасная обработка ответов.
final class AuthCorrelationTests: XCTestCase {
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

        func count(containing marker: String) -> Int {
            snapshot().filter { $0.contains(marker) }.count
        }
    }

    private final class EventLog {
        private let lock = NSLock()
        private var storage: [SessionEvent] = []

        func append(_ event: SessionEvent) {
            lock.lock()
            storage.append(event)
            lock.unlock()
        }

        var events: [SessionEvent] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }

        func contains(_ event: SessionEvent) -> Bool {
            events.contains(event)
        }
    }

    private final class ManualTimeoutScheduler: AuthTimeoutScheduling {
        private let lock = NSLock()
        private var actions: [(token: UUID, seconds: Double, action: () -> Void)] = []
        private var cancelledTokens: [UUID] = []

        func schedule(after seconds: Double, _ action: @escaping () -> Void) -> UUID {
            let token = UUID()
            lock.lock()
            actions.append((token, seconds, action))
            lock.unlock()
            return token
        }

        func cancel(_ token: UUID) {
            lock.lock()
            cancelledTokens.append(token)
            lock.unlock()
        }

        func fireAll() {
            lock.lock()
            let pending = actions.map(\.action)
            actions.removeAll()
            lock.unlock()
            pending.forEach { $0() }
        }

        var lastDelay: Double? {
            lock.lock()
            defer { lock.unlock() }
            return actions.last?.seconds
        }

        var cancelledCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return cancelledTokens.count
        }
    }

    private final class Harness {
        let transport = CapturingTransport()
        let log = EventLog()
        let timeouts = ManualTimeoutScheduler()
        let controller: SessionController

        init(timeoutSeconds: Double = 20) {
            let transport = self.transport
            let log = self.log
            let timeouts = self.timeouts
            controller = SessionController(
                transport: transport,
                onEvent: { log.append($0) },
                authTimeoutSeconds: timeoutSeconds,
                timeoutScheduler: timeouts
            )
        }

        var lastExtra: String? {
            transport.snapshot().last.flatMap(TDJSON.parse).flatMap { TDJSON.string($0, "@extra") }
        }

        /// Сливает serial-очередь контроллера перед проверкой событий.
        func drain() {
            controller.processIncoming("{\"@type\":\"mockFlush\"}")
        }
    }

    private func authUpdate(_ name: String) -> String {
        "{\"@type\":\"updateAuthorizationState\",\"authorization_state\":{\"@type\":\"\(name)\"}}"
    }

    private func errorUpdate(code: Int, message: String, extra: String? = nil) -> String {
        var fields: [(String, JSONValue)] = [
            ("@type", .string("error")),
            ("code", .int(code)),
            ("message", .string(message))
        ]
        if let extra { fields.append(("@extra", .string(extra))) }
        return TDJSON.object(fields)
    }

    // MARK: - Корреляция запросов

    func testParametersCarryExtraAndReportPendingThenSuccess() {
        let h = Harness()
        h.controller.applyParameters(
            apiID: 123, apiHash: SecretString("MOCK_HASH"),
            key: Data(repeating: 1, count: 32), databaseDirectory: "/SYNTHETIC/tdlib"
        )
        h.drain()

        XCTAssertTrue(h.transport.snapshot()[0].contains("\"@extra\":\"SPIKE_AUTH_PARAMETERS:1\""))
        XCTAssertTrue(h.log.contains(.safe(.authPending(.parameters, timeoutSeconds: 20))))

        h.controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))
        XCTAssertTrue(h.log.contains(.safe(.authSucceeded(.parameters))))
        XCTAssertEqual(h.timeouts.lastDelay, 20)
        XCTAssertEqual(h.timeouts.cancelledCount, 1)
    }

    func testPhoneCodePasswordCarryDistinctExtras() {
        let h = Harness()
        h.controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))
        h.controller.submitPhone(SecretString("+10000000000"))
        h.drain()
        XCTAssertTrue(h.transport.snapshot().last?.contains("\"@extra\":\"SPIKE_AUTH_PHONE:1\"") ?? false)
        h.controller.processIncoming(authUpdate("authorizationStateWaitCode"))

        h.controller.submitCode(SecretString("000000"))
        h.drain()
        XCTAssertTrue(h.transport.snapshot().last?.contains("\"@extra\":\"SPIKE_AUTH_CODE:2\"") ?? false)
        h.controller.processIncoming(authUpdate("authorizationStateWaitPassword"))

        h.controller.submitPassword(SecretString("MOCK_2FA"))
        h.drain()
        XCTAssertTrue(h.transport.snapshot().last?.contains("\"@extra\":\"SPIKE_AUTH_PASSWORD:3\"") ?? false)
    }

    func testDoubleClickWhilePendingSendsOnce() {
        let h = Harness()
        h.controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))
        h.controller.submitPhone(SecretString("+10000000000"))
        h.controller.submitPhone(SecretString("+10000000000"))
        h.drain()

        XCTAssertEqual(h.transport.count(containing: "setAuthenticationPhoneNumber"), 1)
        XCTAssertTrue(h.log.contains(.safe(.authDuplicateIgnored(.phone))))
    }

    // MARK: - Ошибки и лимиты

    func testSyntheticPhoneErrorPropagatesCategoryAndCodeOnly() {
        let h = Harness()
        h.controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))
        h.controller.submitPhone(SecretString("+10000000000"))
        h.drain()
        let sentBeforeError = h.transport.snapshot().count

        h.controller.processIncoming(errorUpdate(code: 400, message: "API_ID_INVALID", extra: h.lastExtra))
        h.drain()

        let failed = SafeEvent.authFailed(.phone, .loginAPIIDInvalid, 400)
        XCTAssertTrue(h.log.contains(.safe(failed)))
        XCTAssertTrue(failed.line.contains("код 400"))
        XCTAssertFalse(failed.line.contains("API_ID_INVALID"))
        XCTAssertEqual(h.transport.snapshot().count, sentBeforeError, "ошибка не должна вызывать автоповтор")

        // Явный повтор пользователем снова разрешён после ошибки.
        h.controller.submitPhone(SecretString("+10000000001"))
        h.drain()
        XCTAssertEqual(h.transport.count(containing: "setAuthenticationPhoneNumber"), 2)
    }

    func testConfirmedPhoneErrorsHaveDistinctSafeCategories() {
        let cases: [(Int, String, TelegramErrorCategory)] = [
            (406, "UPDATE_APP_TO_LOGIN", .loginUpdateRequired),
            (400, "Application update is needed to log in", .loginUpdateRequired),
            (400, "API_ID_INVALID", .loginAPIIDInvalid),
            (400, "API_ID_PUBLISHED_FLOOD", .loginAPIIDPublished),
            (406, "SEND_CODE_UNAVAILABLE", .phoneCodeUnavailable),
            (400, "SMS_CODE_CREATE_FAILED", .phoneCodeUnavailable),
            (400, "PHONE_NUMBER_APP_SIGNUP_FORBIDDEN", .phoneSignupForbidden),
            (400, "PHONE_PASSWORD_PROTECTED", .phonePasswordProtected),
            (400, "PHONE_NUMBER_FLOOD", .rateLimited),
            (406, "PHONE_PASSWORD_FLOOD", .rateLimited),
            (406, "PHONE_NUMBER_INVALID", .phoneInvalid),
            (400, "PHONE_NUMBER_BANNED", .phoneBanned),
            (500, "AUTH_RESTART", .authRestartRequired),
            (500, "AUTH_RESTART_42", .authRestartRequired),
            (420, "FLOOD_WAIT_42", .rateLimited),
            (429, "Too Many Requests: retry after 42", .rateLimited),
            (400, "Call to setAuthenticationPhoneNumber unexpected", .phoneState),
            (400, "Another authorization query has started", .phoneState),
            (400, "Phone number can't be empty", .phoneInvalid),
            (400, "Strings must be encoded in UTF-8", .phoneRequest)
        ]
        for (code, message, category) in cases {
            XCTAssertEqual(TelegramErrorClassifier.classify(code: code, message: message, request: .phone), category,
                           message)
        }
    }

    func testPhoneErrorWithEmbeddedMarkerStaysUnknownAndRedacted() {
        let h = Harness()
        h.controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))
        h.controller.submitPhone(SecretString("+10000000000"))
        h.drain()

        let raw = "prefix PHONE_NUMBER_INVALID +10000000000 https://example.invalid/SYNTHETIC"
        h.controller.processIncoming(errorUpdate(code: 400, message: raw, extra: h.lastExtra))
        XCTAssertTrue(h.log.contains(.safe(.authFailed(.phone, .unknown, 400))))
        for secret in ["PHONE_NUMBER_INVALID", "+10000000000", "example.invalid"] {
            XCTAssertFalse(h.log.events.map { String(describing: $0) }.joined().contains(secret))
        }
        for message in ["API_ID_PUBLISHED", "API_ID_PUBLISHED_FLOOD_SYNTHETIC", "update_app_to_login",
                        "UPDATE_APP_TO_LOGIN\n", "FLOOD_WAIT_", "FLOOD_WAIT_60\n", "FLOOD_WAIT_60 extra",
                        "AUTH_RESTART_-1", "AUTH_RESTART_42 extra", "CONNECTION SYNTHETIC",
                        "Too Many Requests: retry after 60 extra"] {
            XCTAssertEqual(TelegramErrorClassifier.classify(code: 400, message: message, request: .phone), .unknown)
        }
    }

    func testPhoneFormatIsCheckedBeforePendingOrTransport() {
        let h = Harness()
        h.controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))
        let invalidInputs = ["", " \n", "+1", "+0123", "10000000000", "+1 0000000000", "+1-0000000000",
                             "+1\n0000000000", "+١٢٣", "+1000000000000000", "+10000000000SYNTHETIC"]
        for invalid in invalidInputs {
            h.controller.submitPhone(SecretString(invalid))
        }
        h.drain()
        XCTAssertTrue(h.transport.snapshot().isEmpty)
        XCTAssertNil(h.timeouts.lastDelay)
        XCTAssertEqual(h.log.events.filter { $0 == .safe(.phoneInputRejected) }.count, invalidInputs.count)
        XCTAssertFalse(h.log.events.map { String(describing: $0) }.joined().contains("SYNTHETIC"))

        h.controller.submitPhone(SecretString("  +10000000000 \n"))
        h.drain()
        XCTAssertEqual(h.transport.count(containing: "setAuthenticationPhoneNumber"), 1)
        let request = h.transport.snapshot().last.flatMap(TDJSON.parse) ?? [:]
        XCTAssertEqual(TDJSON.string(request, "phone_number"), "+10000000000")
        XCTAssertEqual(h.lastExtra, AuthRequestKind.phone.extra(generation: 1))
        for valid in ["+10", "+100000000000000"] {
            XCTAssertNotNil(TDLibRequests.normalizedPhoneNumber(SecretString(valid)))
        }
    }

    func testRateLimitIsClassifiedWithoutRawMessage() {
        let h = Harness()
        h.controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))
        h.controller.submitPhone(SecretString("+10000000000"))
        h.drain()

        h.controller.processIncoming(errorUpdate(
            code: 429,
            message: "Too Many Requests: retry after 60 for +10000000000",
            extra: h.lastExtra
        ))
        h.drain()

        XCTAssertTrue(h.log.contains(.safe(.authFailed(.phone, .rateLimited, 429))))
        XCTAssertFalse(h.log.events.map { String(describing: $0) }.joined().contains("retry after 60"))
    }

    func testUnknownErrorMessageIsFullyRedacted() {
        let h = Harness()
        h.controller.processIncoming(authUpdate("authorizationStateWaitCode"))
        h.controller.submitCode(SecretString("000000"))
        h.drain()

        let raw = "UNEXPECTED_SERVER_TEXT phone=+10000000000 hash=MOCK_SECRET code=000000 url=https://example.invalid/x"
        h.controller.processIncoming(errorUpdate(code: 400, message: raw, extra: h.lastExtra))
        h.drain()

        XCTAssertTrue(h.log.contains(.safe(.authFailed(.code, .unknown, 400))))
        let joined = h.log.events.map { String(describing: $0) }.joined()
        for secret in ["UNEXPECTED_SERVER_TEXT", "+10000000000", "MOCK_SECRET", "000000", "example.invalid"] {
            XCTAssertFalse(joined.contains(secret), "сырой текст ошибки не должен попадать в события")
        }
    }

    func testCodeAndPasswordErrorsMapToTheirOwnSteps() {
        let h = Harness()
        h.controller.processIncoming(authUpdate("authorizationStateWaitCode"))
        h.controller.submitCode(SecretString("000000"))
        h.drain()
        h.controller.processIncoming(errorUpdate(code: 400, message: "PHONE_CODE_INVALID", extra: h.lastExtra))
        XCTAssertTrue(h.log.contains(.safe(.authFailed(.code, .codeInvalid, 400))))

        h.controller.processIncoming(authUpdate("authorizationStateWaitPassword"))
        h.controller.submitPassword(SecretString("MOCK_2FA"))
        h.drain()
        h.controller.processIncoming(errorUpdate(code: 400, message: "PASSWORD_HASH_INVALID", extra: h.lastExtra))
        XCTAssertTrue(h.log.contains(.safe(.authFailed(.password, .passwordInvalid, 400))))
    }

    // MARK: - Тайм-аут и поздние ответы

    func testBoundedTimeoutDoesNotResendAuth() {
        let h = Harness(timeoutSeconds: 15)
        h.controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))
        h.controller.submitPhone(SecretString("+10000000000"))
        h.drain()
        XCTAssertEqual(h.timeouts.lastDelay, 15)
        let sentBeforeTimeout = h.transport.snapshot().count

        h.timeouts.fireAll()
        h.drain()

        XCTAssertTrue(h.log.contains(.safe(.authTimedOut(.phone))))
        XCTAssertEqual(h.transport.snapshot().count, sentBeforeTimeout, "тайм-аут не должен повторять запрос")

        h.controller.submitPhone(SecretString("+10000000001"))
        h.drain()
        XCTAssertEqual(h.transport.count(containing: "setAuthenticationPhoneNumber"), 2)
    }

    func testLateErrorFromTimedOutParametersDoesNotClearNewAttempt() {
        let h = Harness()
        let hash = SecretString("MOCK_HASH")
        let key = Data(repeating: 1, count: 32)
        let path = "/SYNTHETIC/tdlib"
        h.controller.applyParameters(apiID: 123, apiHash: hash, key: key, databaseDirectory: path)
        h.drain()
        let firstAttempt = h.lastExtra
        h.timeouts.fireAll()
        h.drain()

        h.controller.applyParameters(apiID: 123, apiHash: hash, key: key, databaseDirectory: path)
        h.drain()
        let secondAttempt = h.lastExtra
        XCTAssertNotNil(firstAttempt)
        XCTAssertNotNil(secondAttempt)
        XCTAssertNotEqual(firstAttempt, secondAttempt)
        let message = "Can't init database in the directory \"SECRET_PATH\": failed"
        h.controller.processIncoming(errorUpdate(code: 400, message: message, extra: firstAttempt))

        XCTAssertTrue(h.log.contains(.safe(.authLateResultIgnored(.parameters))))
        let rejected = SafeEvent.authFailed(.parameters, .parameterDatabaseDirectory, 400)
        XCTAssertFalse(h.log.contains(.safe(rejected)))
        h.controller.processIncoming(errorUpdate(code: 400, message: message, extra: secondAttempt))
        XCTAssertTrue(h.log.contains(.safe(rejected)))
        XCTAssertFalse(h.log.events.map { String(describing: $0) }.joined().contains("SECRET_PATH"))
        XCTAssertFalse(rejected.line.contains("SECRET_PATH"))
    }

    func testInvalidCredentialFieldsAreRejectedBeforeSending() {
        let h = Harness()
        let key = Data(repeating: 1, count: 32)
        let path = "/SYNTHETIC/tdlib"
        h.controller.applyParameters(apiID: Int(Int32.max) + 1, apiHash: SecretString("MOCK_HASH"),
                                     key: key, databaseDirectory: path)
        h.controller.applyParameters(apiID: 123, apiHash: SecretString(" \n"),
                                     key: key, databaseDirectory: path)
        h.drain()
        XCTAssertTrue(h.transport.snapshot().isEmpty)
        XCTAssertTrue(h.log.contains(.safe(.parameterInputRejected(.parameterApiID))))
        XCTAssertTrue(h.log.contains(.safe(.parameterInputRejected(.parameterApiHash))))
        XCTAssertNil(TDLibRequests.parameterInputError(apiID: Int(Int32.max), apiHash: SecretString("MOCK_HASH")))
    }

    func testWrongDatabaseKeyHasDedicatedSafeCategory() {
        let category = TelegramErrorClassifier.classify(
            code: 401, message: "Wrong database encryption key", request: .parameters
        )
        XCTAssertEqual(category, .parameterDatabaseKey)
        XCTAssertFalse(SafeEvent.authFailed(.parameters, category, 401).line.contains("Wrong database encryption key"))
    }

    func testParametersAreNotResubmittedAtPhoneStep() {
        let h = Harness()
        h.controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))
        h.controller.applyParameters(apiID: 123, apiHash: SecretString("MOCK_HASH"),
                                     key: Data(repeating: 1, count: 32), databaseDirectory: "/SYNTHETIC/tdlib")
        h.drain()
        XCTAssertTrue(h.transport.snapshot().isEmpty)
        XCTAssertTrue(h.log.contains(.safe(.authWrongStepIgnored(.parameters))))
    }

    func testLatePhoneErrorAfterCodeStepCannotOverwriteCurrentStep() {
        let h = Harness()
        h.controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))
        h.controller.submitPhone(SecretString("+10000000000"))
        h.drain()
        h.controller.processIncoming(authUpdate("authorizationStateWaitCode"))
        XCTAssertTrue(h.log.contains(.safe(.authSucceeded(.phone))))
        let sentBeforeLateError = h.transport.snapshot().count

        h.controller.processIncoming(errorUpdate(
            code: 400,
            message: "PHONE_NUMBER_INVALID",
            extra: h.lastExtra
        ))
        h.drain()

        XCTAssertFalse(h.log.contains(.safe(.authFailed(.phone, .phoneInvalid, 400))))
        XCTAssertTrue(h.log.contains(.safe(.authLateResultIgnored(.phone))))
        XCTAssertEqual(h.transport.snapshot().count, sentBeforeLateError)

        // Текущий шаг остался waitCode: явный ввод кода уходит корректным запросом.
        h.controller.submitCode(SecretString("000000"))
        h.drain()
        XCTAssertEqual(h.transport.count(containing: "checkAuthenticationCode"), 1)
    }

    func testUncorrelatedErrorDoesNotClearPendingRequest() {
        let h = Harness()
        h.controller.processIncoming(authUpdate("authorizationStateWaitPhoneNumber"))
        h.controller.submitPhone(SecretString("+10000000000"))
        h.drain()

        h.controller.processIncoming(errorUpdate(code: 500, message: "Internal Server Error SECRET_URL", extra: nil))
        h.drain()
        XCTAssertTrue(h.log.contains(.safe(.unexpectedError(.serverUnavailable, 500))))
        XCTAssertFalse(h.log.events.map { String(describing: $0) }.joined().contains("SECRET_URL"))

        // Pending не сброшен: тайм-аут всё ещё относится к телефону, автоповтора нет.
        h.timeouts.fireAll()
        h.drain()
        XCTAssertTrue(h.log.contains(.safe(.authTimedOut(.phone))))
        XCTAssertEqual(h.transport.count(containing: "setAuthenticationPhoneNumber"), 1)
    }

    // MARK: - Состояние соединения

    func testConnectionStateIsSanitized() {
        let h = Harness()
        h.controller.processIncoming(
            "{\"@type\":\"updateConnectionState\",\"state\":{\"@type\":\"connectionStateWaitingForNetwork\","
                + "\"retry_after\":5,\"detail\":\"SECRET_ADDRESS\"}}"
        )
        h.drain()
        XCTAssertTrue(h.log.contains(.safe(.connectionState(.waitingForNetwork))))
        XCTAssertFalse(h.log.events.map { String(describing: $0) }.joined().contains("SECRET_ADDRESS"))

        h.controller.processIncoming(
            "{\"@type\":\"updateConnectionState\",\"state\":{\"@type\":\"connectionStateReady\"}}"
        )
        h.drain()
        XCTAssertTrue(h.log.contains(.safe(.connectionState(.ready))))
    }
    func testGroupDiscoveryTimesOutAndRetiresOnlyItsOwnReplies() throws {
        let h = Harness()
        h.controller.processIncoming(authUpdate("authorizationStateReady"))
        h.controller.processIncoming(#"{"@type":"updateConnectionState","state":{"@type":"connectionStateReady"}}"#)
        var completions: [[ChatSummary]?] = []
        var outcomes: [TelegramGroupDiagnostics.Outcome?] = []
        h.controller.discoverGroups(id: UUID(), includeDiagnostics: true) { list, diagnostic in
            completions.append(list)
            outcomes.append(diagnostic?.outcome)
        }
        h.drain()
        let retired = try XCTUnwrap(h.lastExtra)
        XCTAssertEqual(h.timeouts.lastDelay, 20)

        h.controller.queue.sync { h.timeouts.fireAll() }
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(completions[0])

        let currentID = UUID()
        h.controller.discoverGroups(id: currentID, includeDiagnostics: true) { list, diagnostic in
            completions.append(list)
            outcomes.append(diagnostic?.outcome)
        }
        h.drain()
        XCTAssertNotEqual(h.lastExtra, retired)
        h.controller.processIncoming(#"{"@type":"ok","@extra":"\#(retired)"}"#)
        XCTAssertEqual(h.transport.count(containing: "loadChats"), 2)
        XCTAssertEqual(completions.count, 1)
        h.controller.cancelGroupDiscovery(id: currentID)
        h.drain()
        XCTAssertEqual(completions.count, 2)
        XCTAssertNil(completions[1])
        XCTAssertEqual(outcomes, [.timeout, .cancelled])
    }

}
