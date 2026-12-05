import Foundation
import Darwin

/// Публичный транспорт для встраивания аккаунтного моста. Реальная реализация
/// загружает libtdjson через dlopen по пути внутри бандла; тесты подменяют
/// этот протокол синтетическими обновлениями без сети и без TDLib.
public protocol BridgeTransport: AnyObject {
    func send(_ json: String)
    func receive(timeout: Double) -> String?
    func execute(_ json: String) -> String?
    func close()
}

extension DlopenTDLibTransport: BridgeTransport {}

private final class AdaptedTransport: TDLibTransport {
    private let wrapped: BridgeTransport
    init(_ wrapped: BridgeTransport) { self.wrapped = wrapped }
    func send(_ json: String) { wrapped.send(json) }
    func receive(timeout: Double) -> String? { wrapped.receive(timeout: timeout) }
    func execute(_ json: String) -> String? { wrapped.execute(json) }
    func close() { wrapped.close() }
}

public struct BridgeChat: Equatable, Identifiable {
    public let id: String
    public let title: String
    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

public struct BridgeMessage: Equatable {
    public let run: UUID
    public let chatID: String
    public let messageID: Int64
    public let text: String
    /// Resolved Telegram sender name. Never a phone number, ID or message body.
    public let author: String
    public let sequence: UInt64
    public let media: BridgeMedia?
    public let unsupportedMedia: Bool
    public let stickerRejection: BridgeMedia.StickerRejection?
    public func hash(into hasher: inout Hasher) {
        hasher.combine(run)
        hasher.combine(chatID)
        hasher.combine(messageID)
        hasher.combine(text)
        hasher.combine(author)
        hasher.combine(sequence)
        hasher.combine(media?.fileID)
        hasher.combine(unsupportedMedia)
        hasher.combine(stickerRejection)
    }
}

/// A diagnostic from the account bridge with only allowlisted categories
/// and numeric codes. The app supplies the language at the presentation layer.
public enum BridgeStatus {
    case clientCreated
    case authPending(AuthRequestKind, seconds: Int)
    case parameterInputRejected(TelegramErrorCategory)
    case phoneInputRejected
    case authSucceeded(AuthRequestKind)
    case authFailed(AuthRequestKind, TelegramErrorCategory, code: Int)
    case authTimedOut(AuthRequestKind)
    case authDuplicateIgnored(AuthRequestKind)
    case authWrongStepIgnored(AuthRequestKind)
    case authLateResultIgnored(AuthRequestKind)
    case unexpectedError(TelegramErrorCategory, code: Int)

    fileprivate init?(_ event: SafeEvent) {
        switch event {
        case .clientCreated: self = .clientCreated
        case .authPending(let kind, let seconds): self = .authPending(kind, seconds: seconds)
        case .parameterInputRejected(let category): self = .parameterInputRejected(category)
        case .phoneInputRejected: self = .phoneInputRejected
        case .authSucceeded(let kind): self = .authSucceeded(kind)
        case .authFailed(let kind, let category, let code): self = .authFailed(kind, category, code: code)
        case .authTimedOut(let kind): self = .authTimedOut(kind)
        case .authDuplicateIgnored(let kind): self = .authDuplicateIgnored(kind)
        case .authWrongStepIgnored(let kind): self = .authWrongStepIgnored(kind)
        case .authLateResultIgnored(let kind): self = .authLateResultIgnored(kind)
        case .unexpectedError(let category, let code): self = .unexpectedError(category, code: code)
        default: return nil
        }
    }
}

/// Только безопасные для журнала/UI события. Тексты сообщений приходят отдельным
/// `.message` и намеренно не попадают в `.status`, `.authStep` и другие строки.
public enum BridgeEvent {
    case status(BridgeStatus)
    case authStep(String)
    case pending(String?)
    case parametersAccepted
    case parametersRejected
    case message(BridgeMessage)
    case mediaSkipped(UUID, String, BridgeMedia.StickerRejection?)
    case version(String)
    case readerStopped
    case connection(String)
    case error
}

public struct TelegramGroupDiagnostics {
    public enum Outcome: String { case complete, notReady, busy, timeout, cancelled, pageLimit, error }
    public let outcome: Outcome
    public let pages: Int
    public let mainGroups: Int
    public let archiveOnlyGroups: Int
    public let privateChats: Int
    public let channels: Int
    public let otherChats: Int
    public let ineligibleGroups: Int

    static func ended(_ outcome: Outcome, pages: Int = 0) -> Self {
        .init(outcome: outcome, pages: pages, mainGroups: 0, archiveOnlyGroups: 0,
              privateChats: 0, channels: 0, otherChats: 0, ineligibleGroups: 0)
    }
}

/// Оболочка над единственным `SessionController` (один читающий поток TDLib).
/// Standalone-приложение остаётся неизменным: его одноразовый `SendGate` здесь
/// не используется — у моста свой непрерывный явный шлюз.
public final class BridgeSession {
    private let controller: SessionController
    private let onEvent: (BridgeEvent) -> Void

    private final class EventBox {
        var handler: ((SessionEvent) -> Void)?
    }

    public init(transport: BridgeTransport, mediaCache: ManagedMediaCache? = nil, onEvent: @escaping (BridgeEvent) -> Void) {
        let box = EventBox()
        self.controller = SessionController(transport: AdaptedTransport(transport), onEvent: { event in
            box.handler?(event)
        }, mediaCache: mediaCache, tracksAccountGroups: true)
        self.onEvent = onEvent
        box.handler = { [weak self] event in self?.handle(event) }
    }

    public convenience init(libraryPath: String, mediaCache: ManagedMediaCache? = nil, onEvent: @escaping (BridgeEvent) -> Void) throws {
        try self.init(transport: DlopenTDLibTransport(libraryPath: libraryPath), mediaCache: mediaCache, onEvent: onEvent)
    }

    public convenience init(bundle: Bundle, mediaCache: ManagedMediaCache? = nil, onEvent: @escaping (BridgeEvent) -> Void) throws {
        try self.init(libraryPath: Self.libraryURL(in: bundle).path, mediaCache: mediaCache, onEvent: onEvent)
    }

    static func libraryURL(in bundle: Bundle) -> URL {
        bundle.bundleURL.appendingPathComponent("Contents/Frameworks/libtdjson.dylib")
    }

    /// Must be set before start; isolated launcher has no route/send UI.
    public func prepareStickerDiagnostic() { controller.queue.sync { controller.stickerDiagnosticOnly = true } }
    public func readAllowlistedSticker() async -> Data? {
        await withCheckedContinuation { continuation in
            controller.readAllowlistedSticker { continuation.resume(returning: $0) }
        }
    }
    public func start() { controller.start() }
    public func stop() { controller.stop() }

    // MARK: Явные действия пользователя (авторизация)

    public func applyParameters(apiID: Int, apiHash: String, key: Data) throws {
        try controller.applyParameters(apiID: apiID, apiHash: SecretString(apiHash), key: key)
    }

    public func submitPhone(_ value: String) { controller.submitPhone(SecretString(value)) }
    public func submitCode(_ value: String) { controller.submitCode(SecretString(value)) }
    public func submitPassword(_ value: String) { controller.submitPassword(SecretString(value)) }
    public func submitEmailAddress(_ value: String) { controller.submitEmailAddress(SecretString(value)) }
    public func submitEmailCode(_ value: String) { controller.submitEmailCode(SecretString(value)) }
    public func discoverGroups(id: UUID) async -> [BridgeChat]? {
        await discoverGroups(id: id, includeDiagnostics: false).groups
    }

    public func discoverGroups(id: UUID, includeDiagnostics: Bool) async
        -> (groups: [BridgeChat]?, diagnostics: TelegramGroupDiagnostics?) {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: (nil, includeDiagnostics ? .ended(.cancelled) : nil))
                    return
                }
                controller.discoverGroups(id: id, includeDiagnostics: includeDiagnostics) { list, diagnostics in
                    continuation.resume(returning: (list?.map { BridgeChat(id: $0.id, title: $0.title) }, diagnostics))
                }
            }
        } onCancel: {
            self.controller.cancelGroupDiscovery(id: id)
        }
    }

    public func selectRoutes(ids: [String], run: UUID, preserveDedupe: Bool = false) async -> Bool {
        await withCheckedContinuation { continuation in
            controller.selectBridgeRoutes(ids, run: run, preserveDedupe: preserveDedupe) {
                continuation.resume(returning: $0)
            }
        }
    }

    /// `preserveDedupe` keeps chat-scoped seen/owned IDs across an account
    /// recovery gap so a late echo of an uncertain send is never re-emitted.
    public func stopBridge(run: UUID? = nil, preserveDedupe: Bool = false) {
        controller.stopBridge(run: run, preserveDedupe: preserveDedupe)
    }

    public func sendBridge(chatID: String, text: String, run: UUID) async -> Bool {
        await withCheckedContinuation { continuation in
            controller.sendBridge(chatID: chatID, text: text, run: run) { continuation.resume(returning: $0) }
        }
    }

    public func downloadBridge(_ media: BridgeMedia, chatID: String, run: UUID) async throws -> BridgeDownloadedFile {
        try await withCheckedThrowingContinuation { continuation in
            controller.downloadBridge(media, chatID: chatID, run: run) { continuation.resume(with: $0) }
        }
    }

    public func sendBridge(chatID: String, media: BridgeUploadKind, lease: ManagedMediaCache.Lease,
                           caption: String, duration: Int = 0, run: UUID) async -> Bool {
        await withCheckedContinuation { continuation in
            controller.sendBridge(chatID: chatID, text: caption, run: run, media: media, lease: lease,
                                  duration: duration) { continuation.resume(returning: $0) }
        }
    }

    public func maintainMediaCache(clear: Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            controller.maintainMediaCache(clear: clear) { continuation.resume(returning: $0) }
        }
    }

    /// Синтетическая подача обновления — только для офлайн-тестов.
    public func processIncoming(_ json: String) { controller.processIncoming(json) }

    /// Runs before SwiftUI startup and uses the same bundled loader and reader
    /// as the experiment. The only database path is a fresh scratch directory.
    public static func checkOfflineBundle(_ bundle: Bundle, scratch: URL) throws {
        try requireNetworkDenied()
        let database = scratch.appendingPathComponent("synthetic-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let startup = DispatchSemaphore(value: 0)
        let phoneStep = DispatchSemaphore(value: 0)
        let readerStopped = DispatchSemaphore(value: 0)
        let cache = try ManagedMediaCache(root: scratch.appendingPathComponent("synthetic-media-\(UUID().uuidString)"))
        let session = try BridgeSession(bundle: bundle, mediaCache: cache) { event in
            switch event {
            case .version("1.8.71"): startup.signal()
            case .authStep("waitPhoneNumber"): phoneStep.signal()
            case .readerStopped: readerStopped.signal()
            default: break
            }
        }
        session.start()
        guard startup.wait(timeout: .now() + 8) == .success else {
            session.stop()
            throw SpikeError.library("Нет стартового обновления TDLib 1.8.71")
        }
        session.controller.applyParameters(
            apiID: 424242, apiHash: SecretString("SYNTHETIC_OFFLINE_BUNDLE_HASH"),
            key: Data(repeating: 0xB7, count: 32), databaseDirectory: database.path)
        let initialized = phoneStep.wait(timeout: .now() + 8) == .success
        let storageAccepted = session.controller.queue.sync {
            session.controller.storageOptionAccepted && session.controller.automaticOptimizerDisabled
        }
        session.stop()
        guard readerStopped.wait(timeout: .now() + 8) == .success, initialized, storageAccepted else {
            throw SpikeError.session("Нативная инициализация не завершилась")
        }
        print("BUNDLE_NETWORK_DENIED_OK")
        print("BUNDLE_TDLIB_1.8.71_OK")
        print("BUNDLE_TDLIB_MEDIA_OPTIONS_OK")
    }

    private static func requireNetworkDenied() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd == -1 {
            guard errno == EPERM || errno == EACCES else {
                throw SpikeError.session("Сетевой запрет не подтверждён")
            }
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
            throw SpikeError.session("Сетевой запрет не подтверждён")
        }
    }

    // MARK: Маршаллинг событий

    private func handle(_ event: SessionEvent) {
        switch event {
        case .auth(let step):
            onEvent(.authStep(step.rawValue))
        case .bridgeMessage(let message):
            onEvent(.message(BridgeMessage(run: message.run, chatID: message.chatID, messageID: message.messageID,
                                           text: message.text, author: message.author, sequence: message.sequence,
                                           media: message.media, unsupportedMedia: message.unsupportedMedia,
                                           stickerRejection: message.stickerRejection)))
        case .bridgeMediaSkipped(let run, let chatID, let sticker):
            onEvent(.mediaSkipped(run, chatID, sticker))
        case .chats, .selected, .message:
            break // standalone-путь в этом режиме не используется
        case .error:
            onEvent(.error)
        case .safe(let safe):
            switch safe {
            case .startupOptionVersion(let version):
                onEvent(.version(version))
            case .readerStopped:
                onEvent(.readerStopped)
            case .groupsCount:
                break // Only used by the standalone snapshot.
            case .connectionState(let state):
                onEvent(.connection(state.title))
            case .authPending(let kind, _):
                onEvent(.pending(kind.title))
            case .authSucceeded(.parameters):
                onEvent(.parametersAccepted)
                onEvent(.pending(nil))
            case .authFailed(.parameters, _, _), .authTimedOut(.parameters), .parameterInputRejected:
                onEvent(.parametersRejected)
                onEvent(.pending(nil))
            case .authSucceeded, .authFailed, .authTimedOut, .authWrongStepIgnored, .phoneInputRejected:
                onEvent(.pending(nil))
            default: break
            }
            if let status = BridgeStatus(safe) { onEvent(.status(status)) }
        }
    }
}
