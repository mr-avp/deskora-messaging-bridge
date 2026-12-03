import Foundation

// ОФЛАЙН-ПРОБА РЕАЛЬНОГО libtdjson. Без логина, без сети, без чтения учётных данных.
// Все значения ниже синтетические и никогда не выводятся в stdout/stderr.
// Формы запросов проверяются через execute. Через send идут только запросы версии и коммита.
let libraryPath = ProcessInfo.processInfo.environment["TDLIB_JSON_LIB"]
    ?? "@executable_path/../Frameworks/libtdjson.dylib"

let syntheticHash = "SYNTHETIC_PROBE_HASH_7C1"
let syntheticPhone = "+10000000000"
let syntheticCode = "000000"
let syntheticPassword = "SYNTHETIC_PROBE_PASSWORD"
let syntheticKey = Data(repeating: 0xAB, count: 32)
let versionExtra = "SYNTHETIC_VERSION_EXTRA"
let commitExtra = "SYNTHETIC_COMMIT_EXTRA"
let syntheticEmail = "synthetic@example.invalid"
let syntheticEmailCode = "SYNTHETIC_EMAIL_CODE"
let environment = ProcessInfo.processInfo.environment

enum ProbeShape {
    case asyncRecognized
    case unknownMethod
    case parseError
    case other

    init(response: String?) {
        guard let response, let object = TDJSON.parse(response),
              TDJSON.string(object, "@type") == "error",
              let message = TDJSON.string(object, "message")
        else { self = .other; return }
        if message.contains("Unknown class") { self = .unknownMethod }
        else if message.contains("Failed to parse") { self = .parseError }
        else if message == "The method can't be executed synchronously" { self = .asyncRecognized }
        else { self = .other }
    }
}

func fail(_ text: String) -> Never {
    fputs("PROBE_FAIL: \(text)\n", stderr)
    exit(2)
}

do {
    let transport = try DlopenTDLibTransport(libraryPath: libraryPath)
    print(SafeEvent.libraryLoaded(libraryPath).line)

    // 1. Подтверждаем, что нативный лог выключен ДО любых секретов (см. TDLibTransport).
    guard let stream = transport.execute("{\"@type\":\"getLogStream\"}"),
          TDJSON.parse(stream)?["@type"] as? String == "logStreamEmpty"
    else { fail("лог TDLib не пустой") }
    guard let level = transport.execute("{\"@type\":\"getLogVerbosityLevel\"}"),
          let parsed = TDJSON.parse(level),
          (parsed["verbosity_level"] as? NSNumber)?.intValue == 0
    else { fail("verbosity лога TDLib не 0") }
    print("LOG_SUPPRESSION_OK: logStreamEmpty + verbosity 0 до запросов с секретами")

    // 2. Формы запросов прогоняем через настоящий парсер TDLib (только execute).
    //    Ожидаемый ответ для async-метода: "The method can't be executed synchronously" —
    //    значит метод найден и типы полей распознаны, но сеть не трогается.
    let phoneExtra = AuthRequestKind.phone.extra(generation: 1)
    let phoneRequest = TDLibRequests.setAuthenticationPhoneNumber(SecretString(syntheticPhone), extra: phoneExtra)
    let shapeChecks: [(String, String)] = [
        ("setTdlibParameters", TDLibRequests.setTdlibParameters(
            apiID: 424242, apiHash: SecretString(syntheticHash),
            databaseDirectory: "/SYNTHETIC/tdlib", databaseEncryptionKey: syntheticKey,
            extra: AuthRequestKind.parameters.extra(generation: 1))),
        ("setAuthenticationPhoneNumber", phoneRequest),
        ("setAuthenticationEmailAddress", TDLibRequests.setAuthenticationEmailAddress(
            SecretString(syntheticEmail), extra: AuthRequestKind.emailAddress.extra(generation: 1))),
        ("checkAuthenticationEmailCode", TDLibRequests.checkAuthenticationEmailCode(
            SecretString(syntheticEmailCode), extra: AuthRequestKind.emailCode.extra(generation: 1))),
        ("checkAuthenticationCode", TDLibRequests.checkAuthenticationCode(
            SecretString(syntheticCode), extra: AuthRequestKind.code.extra(generation: 1))),
        ("checkAuthenticationPassword", TDLibRequests.checkAuthenticationPassword(
            SecretString(syntheticPassword), extra: AuthRequestKind.password.extra(generation: 1))),
        ("getChats", TDLibRequests.getChats()),
        ("sendMessage", TDLibRequests.sendMessage(chatID: 42, text: "SYNTHETIC_TEXT"))
    ]
    for (label, request) in shapeChecks {
        guard ProbeShape(response: transport.execute(request)) == .asyncRecognized else {
            fail("TDLib не принял форму запроса \(label)")
        }
    }
    print("SHAPE_CHECK_OK: \(shapeChecks.count) форм приняты парсером TDLib")
    print("CORRELATION_SHAPE_OK: 6 форм авторизации с номером попытки в @extra приняты парсером; "
        + "сопоставление ответов проверяется unit-тестами")

    // Парсер игнорирует неизвестные ключи. Неверный тип каждого поля показывает,
    // что libtdjson действительно разбирает его и возвращает ошибку с тем же @extra.
    guard let phoneObject = TDJSON.parse(phoneRequest), let settings = TDJSON.child(phoneObject, "settings") else {
        fail("нет объекта phoneNumberAuthenticationSettings")
    }
    var malformedPhones = settings.keys.sorted().filter { $0 != "@type" }.map { field -> [String: Any] in
        var wrongSettings = settings
        wrongSettings[field] = ["wrong": true]
        var wrongPhone = phoneObject
        wrongPhone["settings"] = wrongSettings
        return wrongPhone
    }
    var wrongPhone = phoneObject
    wrongPhone["settings"] = "not an object"
    malformedPhones.append(wrongPhone)
    for request in malformedPhones {
        let data = try JSONSerialization.data(withJSONObject: request, options: .sortedKeys)
        guard let response = transport.execute(String(decoding: data, as: UTF8.self)),
              let parsed = TDJSON.parse(response),
              TDJSON.string(parsed, "@type") == "error",
              TDJSON.string(parsed, "@extra") == phoneExtra,
              (parsed["code"] as? NSNumber)?.intValue == 400,
              let message = TDJSON.string(parsed, "message"),
              TelegramErrorClassifier.classify(code: 400, message: message, request: .phone) == .phoneRequest
        else { fail("парсер не вернул ожидаемый 400 на неправильный тип в settings") }
    }
    print("PHONE_SETTINGS_PARSE_OK: форма принята, \(malformedPhones.count) неверных типов отклонены с @extra и кодом 400")

    // Устаревшие методы removed; лишние поля известных методов парсер игнорирует.
    for method in ["checkDatabaseEncryptionKey", "checkAuthenticationPhoneNumber"] {
        let legacy = TDJSON.object([("@type", .string(method))])
        guard ProbeShape(response: transport.execute(legacy)) == .unknownMethod else {
            fail("устаревший метод распознан парсером")
        }
    }
    let malformedKey = TDJSON.object([
        ("@type", .string("setTdlibParameters")),
        ("database_encryption_key", .object([("wrong", .bool(true))]))
    ])
    guard ProbeShape(response: transport.execute(malformedKey)) == .parseError else {
        fail("парсер не проверил тип поля database_encryption_key")
    }
    let malformedPreview = TDJSON.object([
        ("@type", .string("sendMessage")),
        ("input_message_content", .object([
            ("@type", .string("inputMessageText")),
            ("link_preview_options", .string("wrong"))
        ]))
    ])
    guard ProbeShape(response: transport.execute(malformedPreview)) == .parseError else {
        fail("парсер не проверил тип поля link_preview_options")
    }
    print("LEGACY_REJECTED_OK: устаревшие методы отклонены")
    print("TYPED_FIELDS_OK: неверные типы ключа БД и настройки предпросмотра отклонены")

    guard let expectedVersion = environment["PINNED_TDLIB_VERSION"],
          let expectedCommit = environment["PINNED_TDLIB_COMMIT"] else {
        fail("нужны ожидаемые версия и коммит из manifest.json")
    }
    for (name, expected, extra) in [
        ("version", expectedVersion, versionExtra),
        ("commit_hash", expectedCommit, commitExtra)
    ] {
        guard let raw = transport.execute(TDLibRequests.getOption(name: name, extra: extra)),
              let response = TDJSON.parse(raw),
              TDJSON.string(response, "@type") == "optionValueString",
              TDJSON.string(response, "value") == expected,
              TDJSON.string(response, "@extra") == extra else {
            fail("синхронный getOption не подтвердил закреплённую версию или коммит")
        }
    }
    transport.send(TDLibRequests.getOption(name: "version", extra: versionExtra))
    transport.send(TDLibRequests.getOption(name: "commit_hash", extra: commitExtra))
    var startupOptions: [String: String] = [:]
    var matchedOptions: [String: String] = [:]
    for _ in 0..<24 {
        guard let raw = transport.receive(timeout: 0.25), let object = TDJSON.parse(raw) else { continue }
        if TDJSON.string(object, "@type") == "updateOption",
           let name = TDJSON.string(object, "name"),
           (name == "version" || name == "commit_hash"),
           let value = TDJSON.child(object, "value"),
           TDJSON.string(value, "@type") == "optionValueString" {
            startupOptions[name] = TDJSON.string(value, "value")
        }
        if let extra = TDJSON.string(object, "@extra"), (extra == versionExtra || extra == commitExtra),
           TDJSON.string(object, "@type") == "optionValueString" {
            matchedOptions[extra] = TDJSON.string(object, "value")
        }
        if startupOptions.count == 2 && matchedOptions.count == 2 { break }
    }
    guard startupOptions["version"] == expectedVersion, startupOptions["commit_hash"] == expectedCommit else {
        fail("загруженная библиотека не подтвердила закреплённые версию и коммит")
    }
    print("STARTUP_UPDATE_OK: \(expectedVersion) \(expectedCommit)")
    guard matchedOptions[versionExtra] == expectedVersion, matchedOptions[commitExtra] == expectedCommit else {
        fail("нет коррелированного ответа getOption на версию или коммит")
    }
    print("GET_OPTION_RESPONSE_OK: версия и коммит подтверждены с совпавшим @extra")

    transport.close()
    print("PROBE_OK: реальный TDLib разбирает формы запросов офлайн, без логина и сети")
} catch {
    fail("не удалось загрузить TDLib или сформировать синтетическую фикстуру")
}
