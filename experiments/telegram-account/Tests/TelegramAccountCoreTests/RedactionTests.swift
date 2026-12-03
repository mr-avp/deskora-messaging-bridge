import XCTest
@testable import TelegramAccountCore

/// Моковые секреты: ни один не является реальным api_hash/кодом/паролем.
final class RedactionTests: XCTestCase {
    private let mockHash = SecretString("MOCK_API_HASH_DO_NOT_USE")
    private let mockPhone = SecretString("+10000000000")
    private let mockEmail = SecretString("MOCK_EMAIL@example.invalid")
    private let mockCode = SecretString("000000")
    private let mockPassword = SecretString("MOCK_2FA_PASSWORD")

    func testSecretNeverDescribesItselfInPlaintext() {
        XCTAssertFalse(String(describing: mockHash).contains("MOCK_API_HASH_DO_NOT_USE"))
        XCTAssertFalse(String(reflecting: mockCode).contains("000000"))
        XCTAssertEqual(mockHash.description, "‹redacted›")
    }

    func testScrubMasksLabelledMockJSON() {
        let labelled = "{\"api_hash\":\"MOCK_API_HASH_DO_NOT_USE\",\"phone_number\":\"+10000000000\",\"email_address\":\"MOCK_EMAIL@example.invalid\"}"
        let scrubbed = Redaction.scrub(labelled)
        XCTAssertFalse(scrubbed.contains("MOCK_API_HASH_DO_NOT_USE"))
        XCTAssertFalse(scrubbed.contains("+10000000000"))
        XCTAssertFalse(scrubbed.contains(mockEmail.revealed))
        XCTAssertTrue(scrubbed.contains("‹redacted›"))
    }

    func testSafeLogLinesContainNoMockSecrets() {
        let lines = [
            SafeEvent.startupOptionVersion("MOCK_VERSION").line,
            SafeEvent.optionVersionResponse("MOCK_VERSION").line,
            SafeEvent.authSucceeded(.parameters).line,
            SafeEvent.authFailed(.emailAddress, .emailInvalid, 400).line,
            SafeEvent.authStep(.waitCode).line,
            SafeEvent.authPending(.phone, timeoutSeconds: 20).line,
            SafeEvent.authSucceeded(.phone).line,
            SafeEvent.authFailed(.phone, .phoneInvalid, 400).line,
            SafeEvent.authTimedOut(.phone).line,
            SafeEvent.authDuplicateIgnored(.phone).line,
            SafeEvent.authWrongStepIgnored(.phone).line,
            SafeEvent.authLateResultIgnored(.phone).line,
            SafeEvent.unexpectedError(.unknown, 400).line,
            SafeEvent.connectionState(.ready).line,
            SafeEvent.groupsCount(3).line,
            SafeEvent.manualSendClaimed.line,
            SafeEvent.error.line
        ].joined(separator: "\n")
        for secret in [mockHash, mockPhone, mockEmail, mockCode, mockPassword] {
            XCTAssertFalse(lines.contains(secret.revealed))
        }
    }

    func testRequestsCarrySecretsOnlyInsideTransientJSON() {
        let key = Data(repeating: 7, count: 32)
        let setParameters = TDLibRequests.setTdlibParameters(
            apiID: 12345, apiHash: mockHash, databaseDirectory: "/MOCK/tdlib", databaseEncryptionKey: key
        )
        XCTAssertTrue(setParameters.contains("MOCK_API_HASH_DO_NOT_USE"))
        XCTAssertTrue(setParameters.contains(key.base64EncodedString()))
        XCTAssertTrue(setParameters.contains("\"use_message_database\":false"))
        XCTAssertTrue(setParameters.contains("\"use_test_dc\":false"))
        XCTAssertTrue(TDLibRequests.setAuthenticationPhoneNumber(mockPhone).contains("+10000000000"))
        XCTAssertTrue(TDLibRequests.checkAuthenticationCode(mockCode).contains("000000"))
        XCTAssertTrue(TDLibRequests.checkAuthenticationPassword(mockPassword).contains("MOCK_2FA_PASSWORD"))
        XCTAssertTrue(TDLibRequests.setAuthenticationEmailAddress(mockEmail).contains(mockEmail.revealed))
        XCTAssertTrue(TDLibRequests.checkAuthenticationEmailCode(mockCode).contains(mockCode.revealed))
    }

    func testOfflineGetOptionRequestShapeWithExtra() {
        XCTAssertEqual(
            TDLibRequests.getOption(name: "version"),
            "{\"@type\":\"getOption\",\"name\":\"version\"}"
        )
        XCTAssertEqual(
            TDLibRequests.getOption(name: "version", extra: "MOCK_EXTRA"),
            "{\"@type\":\"getOption\",\"name\":\"version\",\"@extra\":\"MOCK_EXTRA\"}"
        )
    }
}
