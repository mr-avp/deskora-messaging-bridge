import Darwin
import Foundation

// Проверка асинхронной инициализации закреплённого TDLib на отдельной синтетической БД.
// Сеть запрещена процессу целиком. Доходит только до приглашения ввести номер.
func fail(_ reason: String) -> Never {
    fputs("NATIVE_INIT_FAIL: \(reason)\n", stderr)
    exit(1)
}

func verifyNetworkDenied() {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    if fd == -1 {
        guard errno == EPERM || errno == EACCES else { fail("не удалось проверить сетевой запрет") }
        return
    }
    defer { Darwin.close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(1).bigEndian
    address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard result == -1, errno == EPERM || errno == EACCES else {
        fail("сетевой запрет не подтверждён")
    }
}

func receive(_ transport: TDLibTransport, until done: ([String: Any], String) -> Bool) {
    let deadline = DispatchTime.now() + .seconds(8)
    while DispatchTime.now() < deadline {
        if let raw = transport.receive(timeout: 0.1), let object = TDJSON.parse(raw), done(object, raw) {
            return
        }
    }
    fail("истёк срок ожидания ответа")
}

guard CommandLine.arguments.count == 3 else { fail("нужны путь библиотеки и новый каталог БД") }
verifyNetworkDenied()
print("NATIVE_NETWORK_DENIED_OK")

let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let blocked = root.appendingPathComponent("SYNTHETIC_BLOCKED_DB")
let fresh = root.appendingPathComponent("SYNTHETIC DB", isDirectory: true)
let blockedBinlog = root.appendingPathComponent("SYNTHETIC_BLOCKED_BINLOG", isDirectory: true)
guard FileManager.default.createFile(atPath: blocked.path, contents: Data()) else {
    fail("не создан синтетический файл вместо каталога")
}

do {
    try FileManager.default.createDirectory(
        at: blockedBinlog.appendingPathComponent("td.binlog", isDirectory: true),
        withIntermediateDirectories: true
    )
    let transport = try DlopenTDLibTransport(libraryPath: CommandLine.arguments[1])
    defer { transport.close() }
    var lastFailure: (category: TelegramErrorCategory, code: Int)?
    var parametersAccepted = false
    var sawPhoneStep = false
    let controller = SessionController(transport: transport) { event in
        switch event {
        case .safe(.authSucceeded(.parameters)): parametersAccepted = true
        case .safe(.authFailed(.parameters, let category, let code)):
            lastFailure = (category, code)
        case .auth(.waitPhoneNumber): sawPhoneStep = true
        default: break
        }
    }

    transport.send("""
        {"@type":"setNetworkType","type":{"@type":"networkTypeNone"},"@extra":"SYNTHETIC_OFFLINE"}
        """)
    let hash = SecretString("SYNTHETIC_NATIVE_HASH")
    let key = Data(repeating: 0xB7, count: 32)

    // Число за пределами int32 проходит через JSON-парсер TDLib и даёт коррелированный 400.
    let overflowExtra = "SYNTHETIC_OVERFLOW"
    transport.send(TDLibRequests.setTdlibParameters(
        apiID: Int(Int32.max) + 1, apiHash: hash, databaseDirectory: fresh.path,
        databaseEncryptionKey: key, extra: overflowExtra
    ))
    receive(transport) { object, raw in
        guard TDJSON.string(object, "@extra") == overflowExtra else {
            controller.processIncoming(raw)
            return false
        }
        guard TDJSON.string(object, "@type") == "error",
              (object["code"] as? NSNumber)?.intValue == 400,
              let message = TDJSON.string(object, "message"),
              TelegramErrorClassifier.classify(code: 400, message: message, request: .parameters) == .parameterRequest
        else { fail("переполнение api_id не дало ожидаемый 400 от парсера") }
        return true
    }
    print("NATIVE_INT32_OVERFLOW_REJECTED_400")

    // Поля старого вложенного объекта игнорируются. Локальная инициализация требует
    // плоский api_id, поэтому отклоняет старую форму до открытия каталога.
    let legacyExtra = "SYNTHETIC_LEGACY"
    transport.send(TDJSON.object([
        ("@type", .string("setTdlibParameters")),
        ("parameters", .object([
            ("@type", .string("tdlibParameters")),
            ("api_id", .int(424242)),
            ("api_hash", .secret(hash)),
            ("database_directory", .string(fresh.path))
        ])),
        ("@extra", .string(legacyExtra))
    ]))
    receive(transport) { object, raw in
        guard TDJSON.string(object, "@extra") == legacyExtra else {
            controller.processIncoming(raw)
            return false
        }
        guard TDJSON.string(object, "@type") == "error",
              (object["code"] as? NSNumber)?.intValue == 400,
              let message = TDJSON.string(object, "message"),
              TelegramErrorClassifier.classify(code: 400, message: message, request: .parameters) == .parameterApiID
        else { fail("устаревшая вложенная форма не отклонена") }
        return true
    }
    print("NATIVE_NESTED_REJECTED_400")

    func expectStorageRejection(path: String, category: TelegramErrorCategory) {
        controller.applyParameters(apiID: 424242, apiHash: hash, key: key, databaseDirectory: path)
        receive(transport) { _, raw in
            controller.processIncoming(raw)
            return lastFailure != nil
        }
        guard let failure = lastFailure, failure.code == 400, failure.category == category else {
            fail("ожидалась категория \(category.rawValue), получена \(lastFailure?.category.rawValue ?? "нет")")
        }
        print("NATIVE_REJECTED_400: \(failure.category.rawValue)")
        lastFailure = nil
    }

    // Каталог на пути td.binlog ломает открытие файла; дочерний путь обычного
    // файла ломает подготовку каталога.
    expectStorageRejection(path: blockedBinlog.path, category: .parameterDatabaseFile)
    expectStorageRejection(path: blocked.appendingPathComponent("child").path, category: .parameterDatabaseDirectory)

    // Тот же путь через контроллер и нативную библиотеку, на пригодном каталоге.
    controller.applyParameters(apiID: 424242, apiHash: hash, key: key, databaseDirectory: fresh.path)
    var sawNetworkAcknowledgement = false
    var sawParametersReply = false
    receive(transport) { object, raw in
        controller.processIncoming(raw)
        if TDJSON.string(object, "@extra") == "SYNTHETIC_OFFLINE" {
            sawNetworkAcknowledgement = TDJSON.string(object, "@type") == "ok"
        }
        if TDJSON.string(object, "@extra") == AuthRequestKind.parameters.extra(generation: 3) {
            sawParametersReply = TDJSON.string(object, "@type") == "ok"
        }
        return lastFailure != nil || (sawPhoneStep && sawNetworkAcknowledgement && sawParametersReply)
    }
    guard lastFailure == nil, parametersAccepted, sawPhoneStep,
          sawParametersReply, sawNetworkAcknowledgement else {
        fail("TDLib не дошёл до шага ввода номера на чистой БД")
    }
    print("NATIVE_INIT_ACCEPTED: плоские параметры с ключом БД, коррелированный ok, waitPhoneNumber")
    print("NATIVE_INIT_OK")
} catch {
    fail("не удалось подготовить фикстуру или загрузить TDLib")
}
