import Foundation

/// Построители запросов по td_api.tl закреплённого TDLib 1.8.71 (MTProto layer 234).
/// Секреты передаются обёрткой SecretString и попадают только в строку запроса,
/// которая сразу отправляется в TDLib (или в офлайн-парсер пробы).
enum TDLibRequests {
    // api_id объявлен int32 в td_api.tl. Действительность пары проверяет Telegram.
    static func parameterInputError(apiID: Int?, apiHash: SecretString) -> TelegramErrorCategory? {
        guard let apiID, apiID > 0, Int32(exactly: apiID) != nil else { return .parameterApiID }
        guard !apiHash.revealed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .parameterApiHash
        }
        return nil
    }

    /// Версию и коммит можно запросить до авторизации. `@extra` отличает
    /// ответ на запрос от стартового обновления `updateOption`.
    static func getOption(name: String, extra: String? = nil) -> String {
        var fields: [(String, JSONValue)] = [
            ("@type", .string("getOption")),
            ("name", .string(name))
        ]
        if let extra { fields.append(("@extra", .string(extra))) }
        return TDJSON.object(fields)
    }

    /// Ключ БД передаётся вместе с параметрами, в поле bytes (base64 в JSON).
    static func setTdlibParameters(
        apiID: Int,
        apiHash: SecretString,
        databaseDirectory: String,
        databaseEncryptionKey: Data,
        languageCode: String = "ru-RU",
        deviceModel: String = "TelegramAccountSpike macOS",
        applicationVersion: String = "0.2",
        extra: String? = nil,
        filesDirectory: String? = nil
    ) -> String {
        var fields: [(String, JSONValue)] = [
            ("@type", .string("setTdlibParameters")),
            ("use_test_dc", .bool(false)),
            ("database_directory", .string(databaseDirectory)),
            ("files_directory", .string(filesDirectory ?? databaseDirectory)),
            ("database_encryption_key", .bytes(databaseEncryptionKey)),
            // История сообщений локально не кэшируется и не запрашивается.
            ("use_file_database", .bool(false)),
            ("use_chat_info_database", .bool(true)),
            ("use_message_database", .bool(false)),
            ("use_secret_chats", .bool(false)),
            ("api_id", .int(apiID)),
            ("api_hash", .secret(apiHash)),
            ("system_language_code", .string(languageCode)),
            ("device_model", .string(deviceModel)),
            ("system_version", .string("")), // TDLib определяет версию системы.
            ("application_version", .string(applicationVersion))
        ]
        if let extra { fields.append(("@extra", .string(extra))) }
        return TDJSON.object(fields)
    }

    /// Локальная проверка формата. Действительность номера проверяет Telegram.
    static func normalizedPhoneNumber(_ value: SecretString) -> SecretString? {
        let trimmed = value.revealed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"\A\+[1-9][0-9]{1,14}\z"#, options: .regularExpression) != nil else {
            return nil
        }
        return SecretString(trimmed)
    }

    /// Вход без SIM, Firebase и токенов предыдущих сессий.
    static func setAuthenticationPhoneNumber(_ value: SecretString, extra: String? = nil) -> String {
        var fields: [(String, JSONValue)] = [
            ("@type", .string("setAuthenticationPhoneNumber")),
            ("phone_number", .secret(value)),
            ("settings", .object([
                ("@type", .string("phoneNumberAuthenticationSettings")),
                ("allow_flash_call", .bool(false)),
                ("allow_missed_call", .bool(false)),
                ("is_current_phone_number", .bool(false)),
                ("has_unknown_phone_number", .bool(false)),
                ("allow_sms_retriever_api", .bool(false)),
                ("firebase_authentication_settings", .null),
                ("authentication_tokens", .array([]))
            ]))
        ]
        if let extra { fields.append(("@extra", .string(extra))) }
        return TDJSON.object(fields)
    }

    static func setAuthenticationEmailAddress(_ value: SecretString, extra: String? = nil) -> String {
        var fields: [(String, JSONValue)] = [
            ("@type", .string("setAuthenticationEmailAddress")),
            ("email_address", .secret(value))
        ]
        if let extra { fields.append(("@extra", .string(extra))) }
        return TDJSON.object(fields)
    }

    static func checkAuthenticationEmailCode(_ value: SecretString, extra: String? = nil) -> String {
        var fields: [(String, JSONValue)] = [
            ("@type", .string("checkAuthenticationEmailCode")),
            ("code", .object([
                ("@type", .string("emailAddressAuthenticationCode")),
                ("code", .secret(value))
            ]))
        ]
        if let extra { fields.append(("@extra", .string(extra))) }
        return TDJSON.object(fields)
    }

    static func checkAuthenticationCode(_ value: SecretString, extra: String? = nil) -> String {
        var fields: [(String, JSONValue)] = [
            ("@type", .string("checkAuthenticationCode")),
            ("code", .secret(value))
        ]
        if let extra { fields.append(("@extra", .string(extra))) }
        return TDJSON.object(fields)
    }

    static func checkAuthenticationPassword(_ value: SecretString, extra: String? = nil) -> String {
        var fields: [(String, JSONValue)] = [
            ("@type", .string("checkAuthenticationPassword")),
            ("password", .secret(value))
        ]
        if let extra { fields.append(("@extra", .string(extra))) }
        return TDJSON.object(fields)
    }

    static func loadChats(archive: Bool, extra: String) -> String {
        TDJSON.object([
            ("@type", .string("loadChats")),
            ("chat_list", .object([("@type", .string(archive ? "chatListArchive" : "chatListMain"))])),
            ("limit", .int(100)),
            ("@extra", .string(extra))
        ])
    }

    /// Снимок основного списка чатов по явному запросу пользователя.
    static func getChats(limit: Int = 100) -> String {
        TDJSON.object([
            ("@type", .string("getChats")),
            ("chat_list", .object([("@type", .string("chatListMain"))])),
            ("limit", .int(limit))
        ])
    }

    /// Имя отправителя сообщения: `getUser user_id:int53 = User` (td_api.tl 1.8.71).
    /// `@extra` связывает ответ с ожидающим текстом; ID и имена не журналируются.
    static func getUser(userID: Int64, extra: String) -> String {
        TDJSON.object([
            ("@type", .string("getUser")),
            ("user_id", .int(Int(userID))),
            ("@extra", .string(extra))
        ])
    }

    /// Имя отправителя-чата: `getChat chat_id:int53 = Chat` (td_api.tl 1.8.71).
    static func getChat(chatID: Int64, extra: String) -> String {
        TDJSON.object([
            ("@type", .string("getChat")),
            ("chat_id", .int(Int(chatID))),
            ("@extra", .string(extra))
        ])
    }

    /// Только ручной вызов из UI после показа цели. Запросы отметки прочитанным намеренно отсутствуют.
    static func sendMessage(chatID: Int, text: String, extra: String? = nil) -> String {
        sendMessage(chatID: chatID, content: .object([
            ("@type", .string("inputMessageText")),
            ("text", .object([
                ("@type", .string("formattedText")),
                ("text", .string(text)),
                ("entities", .array([]))
            ])),
            ("link_preview_options", .object([
                ("@type", .string("linkPreviewOptions")),
                ("is_disabled", .bool(true))
            ])),
            ("clear_draft", .bool(false))
        ]), extra: extra)
    }

    static func sendMessage(chatID: Int, content: JSONValue, extra: String?) -> String {
        var fields: [(String, JSONValue)] = [
            ("@type", .string("sendMessage")),
            ("chat_id", .int(chatID)),
            ("input_message_content", content),
            ("options", .object([
                ("@type", .string("messageSendOptions")),
                ("disable_notification", .bool(true)),
                ("from_background", .bool(true))
            ]))
        ]
        if let extra { fields.append(("@extra", .string(extra))) }
        return TDJSON.object(fields)
    }
}
