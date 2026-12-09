import Foundation
import Darwin

/// Реальный JSON-интерфейс TDLib: td_json_client_* загружаются через dlopen.
/// Никаких фейковых протоколов, веб-скрейпинга и сетевых клиентов.
protocol TDLibTransport: AnyObject {
    func send(_ json: String)
    func receive(timeout: Double) -> String?
    func execute(_ json: String) -> String?
    func close()
}

final class DlopenTDLibTransport: TDLibTransport {
    private let handle: UnsafeMutableRawPointer
    private let create: @convention(c) () -> UnsafeMutableRawPointer?
    private let destroy: @convention(c) (UnsafeMutableRawPointer?) -> Void
    private let sendFn: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void
    private let receiveFn: @convention(c) (UnsafeMutableRawPointer?, Double) -> UnsafePointer<CChar>?
    private let executeFn: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafePointer<CChar>?
    private let client: UnsafeMutableRawPointer?
    private let lock = NSLock()

    init(libraryPath: String) throws {
        guard let handle = dlopen(libraryPath, RTLD_NOW | RTLD_LOCAL) else {
            throw SpikeError.library(currentLibError() ?? "dlopen вернул nil")
        }
        self.handle = handle
        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let pointer = dlsym(handle, name) else {
                throw SpikeError.library("нет символа \(name)")
            }
            return unsafeBitCast(pointer, to: type)
        }
        typealias Create = @convention(c) () -> UnsafeMutableRawPointer?
        typealias Destroy = @convention(c) (UnsafeMutableRawPointer?) -> Void
        typealias SendFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void
        typealias ReceiveFn = @convention(c) (UnsafeMutableRawPointer?, Double) -> UnsafePointer<CChar>?
        typealias ExecuteFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafePointer<CChar>?

        do {
            create = try symbol("td_json_client_create", as: Create.self)
            destroy = try symbol("td_json_client_destroy", as: Destroy.self)
            sendFn = try symbol("td_json_client_send", as: SendFn.self)
            receiveFn = try symbol("td_json_client_receive", as: ReceiveFn.self)
            executeFn = try symbol("td_json_client_execute", as: ExecuteFn.self)
        } catch {
            dlclose(handle)
            throw error
        }

        // ВАЖНО: до создания клиента и до ЛЮБОГО запроса, который когда-либо
        // содержал бы секрет, глушим нативный лог TDLib (по умолчанию verbosity 5
        // и вывод в stderr — в старом probe.log туда попадали детали запросов).
        // Сначала deprecated-символ, затем служебные execute-запросы.
        // Оба не содержат секретов и не инициируют сетевое подключение.
        if let logFn = dlsym(handle, "td_set_log_verbosity_level") {
            let setter = unsafeBitCast(logFn, to: (@convention(c) (Int32) -> Void).self)
            setter(0)
        }
        let exec = executeFn
        for request in [
            "{\"@type\":\"setLogStream\",\"log_stream\":{\"@type\":\"logStreamEmpty\"}}",
            "{\"@type\":\"setLogVerbosityLevel\",\"new_verbosity_level\":0}"
        ] {
            let raw = request.withCString { exec(nil, $0) }
            guard let raw, String(cString: raw) == "{\"@type\":\"ok\"}" else {
                dlclose(handle)
                throw SpikeError.library("не удалось отключить нативный лог TDLib")
            }
        }

        // Фатальные ошибки TDLib (например, отказ записи binlog, после которого
        // TDLib вызывает abort) фиксируем санитизированно в журнале аккаунта.
        // Колбэк ставится до создания клиента, один раз на инициализацию
        // транспорта; текст сообщения наружу не попадает.
        TDLibFatalErrorReporting.registerOnce(handle: handle)

        client = create()
        guard client != nil else {
            dlclose(handle)
            throw SpikeError.library("td_json_client_create вернул nil")
        }
    }

    func send(_ json: String) {
        lock.lock()
        json.withCString { sendFn(client, $0) }
        lock.unlock()
    }

    /// Вызывать только из одного потока (TDLib запрещает параллельный receive).
    func receive(timeout: Double) -> String? {
        guard let pointer = receiveFn(client, timeout) else { return nil }
        return String(cString: pointer)
    }

    func execute(_ json: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return json.withCString { request -> String? in
            guard let pointer = executeFn(client, request) else { return nil }
            // Указатель действителен до следующего вызова execute/receive — копируем сразу.
            return String(cString: pointer)
        }
    }

    func close() {
        lock.lock()
        destroy(client)
        lock.unlock()
        dlclose(handle)
    }

}

private func currentLibError() -> String? {
    guard let raw = dlerror() else { return nil }
    return String(cString: raw)
}

enum SpikeError: Error {
    case library(String)
    case session(String)
}
