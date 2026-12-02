import XCTest
@testable import TelegramAccountCore

/// Формы запросов сверены с td_api.tl TDLib 1.8.71.
/// Значения синтетические; реальный разбор этих форм дополнительно проверяет офлайн-проба
/// через td_json_client_execute (см. Sources/tdlib-probe/main.swift).
final class TDLibRequestShapeTests: XCTestCase {
    private func object(_ json: String) -> [String: Any] {
        guard let object = TDJSON.parse(json) else {
            XCTFail("не удалось разобрать сгенерированный JSON")
            return [:]
        }
        return object
    }

    private func assertKeys(_ actual: [String: Any], _ expected: Set<String>, _ label: String) {
        XCTAssertEqual(Set(actual.keys), expected, "неверный набор полей: \(label)")
    }

    func testSetTdlibParametersUsesFlatFieldsAndBase64Key() {
        let key = Data(repeating: 7, count: 32)
        let request = object(TDLibRequests.setTdlibParameters(
            apiID: 12345, apiHash: SecretString("MOCK_HASH"), databaseDirectory: "/MOCK/tdlib",
            databaseEncryptionKey: key
        ))
        assertKeys(request, [
            "@type", "use_test_dc", "database_directory", "files_directory", "database_encryption_key",
            "use_file_database", "use_chat_info_database", "use_message_database",
            "use_secret_chats", "api_id", "api_hash", "system_language_code",
            "device_model", "system_version", "application_version"
        ], "setTdlibParameters")
        XCTAssertEqual(TDJSON.string(request, "@type"), "setTdlibParameters")
        XCTAssertEqual(TDJSON.string(request, "api_hash"), "MOCK_HASH")
        XCTAssertEqual(TDJSON.string(request, "database_encryption_key"), key.base64EncodedString())
        XCTAssertEqual((request["api_id"] as? NSNumber)?.intValue, 12345)
        XCTAssertEqual(TDJSON.bool(request, "use_message_database"), false)
    }

    func testAuthenticationRequestsMatchPinnedFunctionNames() {
        let phone = object(TDLibRequests.setAuthenticationPhoneNumber(SecretString("+10000000000")))
        assertKeys(phone, ["@type", "phone_number", "settings"], "setAuthenticationPhoneNumber")
        XCTAssertEqual(TDJSON.string(phone, "phone_number"), "+10000000000")
        guard let settings = TDJSON.child(phone, "settings") else {
            return XCTFail("нет phoneNumberAuthenticationSettings")
        }
        let flags = ["allow_flash_call", "allow_missed_call", "is_current_phone_number",
                     "has_unknown_phone_number", "allow_sms_retriever_api"]
        assertKeys(settings, Set(flags + ["@type", "authentication_tokens", "firebase_authentication_settings"]), "phoneNumberAuthenticationSettings")
        XCTAssertEqual(TDJSON.string(settings, "@type"), "phoneNumberAuthenticationSettings")
        for flag in flags {
            XCTAssertEqual(TDJSON.bool(settings, flag), false)
        }
        XCTAssertEqual(settings["authentication_tokens"] as? [String], [])
        XCTAssertTrue(settings["firebase_authentication_settings"] is NSNull)

        let email = object(TDLibRequests.setAuthenticationEmailAddress(SecretString("mock@example.invalid")))
        assertKeys(email, ["@type", "email_address"], "setAuthenticationEmailAddress")
        let emailCode = object(TDLibRequests.checkAuthenticationEmailCode(SecretString("MOCK_EMAIL_CODE")))
        assertKeys(emailCode, ["@type", "code"], "checkAuthenticationEmailCode")
        let emailVerification = TDJSON.child(emailCode, "code") ?? [:]
        assertKeys(emailVerification, ["@type", "code"], "emailAddressAuthenticationCode")
        XCTAssertEqual(TDJSON.string(emailVerification, "@type"), "emailAddressAuthenticationCode")
        XCTAssertEqual(TDJSON.string(emailVerification, "code"), "MOCK_EMAIL_CODE")

        let code = object(TDLibRequests.checkAuthenticationCode(SecretString("000000")))
        assertKeys(code, ["@type", "code"], "checkAuthenticationCode")

        let password = object(TDLibRequests.checkAuthenticationPassword(SecretString("MOCK_2FA")))
        assertKeys(password, ["@type", "password"], "checkAuthenticationPassword")
    }

    func testAuthRequestsCarryCorrelationExtras() {
        let parameters = object(TDLibRequests.setTdlibParameters(
            apiID: 1, apiHash: SecretString("MOCK"), databaseDirectory: "/MOCK",
            databaseEncryptionKey: Data(repeating: 7, count: 32), extra: AuthRequestKind.parameters.extra(generation: 7)
        ))
        XCTAssertEqual(TDJSON.string(parameters, "@extra"), "SPIKE_AUTH_PARAMETERS:7")

        let phone = object(TDLibRequests.setAuthenticationPhoneNumber(
            SecretString("+10000000000"), extra: AuthRequestKind.phone.extra(generation: 7)
        ))
        XCTAssertEqual(TDJSON.string(phone, "@extra"), "SPIKE_AUTH_PHONE:7")

        let code = object(TDLibRequests.checkAuthenticationCode(
            SecretString("000000"), extra: AuthRequestKind.code.extra(generation: 7)
        ))
        XCTAssertEqual(TDJSON.string(code, "@extra"), "SPIKE_AUTH_CODE:7")

        let password = object(TDLibRequests.checkAuthenticationPassword(
            SecretString("MOCK_2FA"), extra: AuthRequestKind.password.extra(generation: 7)
        ))
        XCTAssertEqual(TDJSON.string(password, "@extra"), "SPIKE_AUTH_PASSWORD:7")
    }

    func testGetChatsUsesPinnedFields() {
        let request = object(TDLibRequests.getChats(limit: 7))
        assertKeys(request, ["@type", "chat_list", "limit"], "getChats")
        XCTAssertEqual((request["limit"] as? NSNumber)?.intValue, 7)
        XCTAssertEqual(TDJSON.string(TDJSON.child(request, "chat_list") ?? [:], "@type"), "chatListMain")
    }

    func testSendMessageUsesMessageSendOptions() {
        let request = object(TDLibRequests.sendMessage(chatID: 42, text: "MOCK_TEXT"))
        assertKeys(request, ["@type", "chat_id", "input_message_content", "options"], "sendMessage")
        XCTAssertEqual((request["chat_id"] as? NSNumber)?.intValue, 42)
        let content = TDJSON.child(request, "input_message_content") ?? [:]
        assertKeys(content, ["@type", "text", "link_preview_options", "clear_draft"], "inputMessageText")
        let preview = TDJSON.child(content, "link_preview_options") ?? [:]
        assertKeys(preview, ["@type", "is_disabled"], "linkPreviewOptions")
        XCTAssertEqual(TDJSON.string(preview, "@type"), "linkPreviewOptions")
        XCTAssertEqual(TDJSON.bool(preview, "is_disabled"), true)
        guard let options = TDJSON.child(request, "options") else {
            return XCTFail("нет messageSendOptions")
        }
        assertKeys(options, ["@type", "disable_notification", "from_background"], "messageSendOptions")
        XCTAssertEqual(TDJSON.string(options, "@type"), "messageSendOptions")
        XCTAssertEqual(TDJSON.bool(options, "disable_notification"), true)
    }
}
