import Foundation

enum SessionEvent: Equatable {
    case safe(SafeEvent)
    case auth(AuthStep)
    case chats([ChatSummary])
    /// Индекс в списке групп, показанном пользователю.
    case selected(index: Int, summary: ChatSummary)
    case message(IncomingTextEvent)
    // Account bridge: one TDLib receiver for the selected groups.
    case bridgeMessage(BridgeMessageEvent)
    case bridgeMediaSkipped(UUID, String, BridgeMedia.StickerRejection?)
    case error
}

/// Состояние меняется только в одной serial-очереди. `receive` вызывается только из
/// одного читающего потока: TDLib требует порядок обновлений и запрещает параллельный receive.
final class SessionController {
    var stickerDiagnosticOnly = false
    var stickerDiagnostic: StickerDiagnosticRequest?
    let transport: TDLibTransport
    private let onEvent: (SessionEvent) -> Void
    let queue = DispatchQueue(label: "telegram-account-spike.session")
    private let versionExtra = "SPIKE_VERSION_PROBE"
    var machine = AuthStateMachine()
    private var chats: [String: ChatSummary] = [:]
    private var filter = NewMessageFilter()
    private var gate = SendGate()
    private var running = false
    private struct GroupLoad {
        let id: UUID
        let timeout: UUID
        let includeDiagnostics: Bool
        let completion: ([ChatSummary]?, TelegramGroupDiagnostics?) -> Void
        var archive = false
        var extra = ""
        var pages = 0
    }
    private var groupLoad: GroupLoad?
    private var listedChats: [String: Set<String>] = [:]
    private var connectionState: ConnectionState?
    private let tracksAccountGroups: Bool
    private var groupKeys: [String: String] = [:]
    private var groupMembership: [String: Bool] = [:]
    private var readerStarted = false
    private(set) var advertisedGroups: [ChatSummary] = []
    private let authTimeoutSeconds: Double
    private let timeoutScheduler: AuthTimeoutScheduling
    private struct PendingAuthRequest {
        let kind: AuthRequestKind
        let extra: String
        let generation: UInt64
        let timeoutToken: UUID
    }
    private var pendingAuth: PendingAuthRequest?
    private var authGeneration: UInt64 = 0

    let mediaCache: ManagedMediaCache?
    var bridgeDownloads: [Int32: PendingBridgeDownload] = [:]
    var bridgeSweep: (extra: String, complete: (Bool) -> Void)?
    var storageOptionAccepted = false
    var automaticOptimizerDisabled = false
    var mediaMaintenanceStarted = false

    var bridgeRun: UUID?
    var bridgeRoutes: [String: Int64] = [:]
    var bridgeLatest: [String: Int64] = [:]
    var bridgeSeen: [String: Set<Int64>] = [:]
    var bridgeSequence: UInt64 = 0
    var bridgeSends: [String: PendingBridgeSend] = [:]
    /// Sends whose outcome was uncertain when a run was retired for recovery.
    /// Keyed by `@extra`. Late responses may still mark their IDs as
    /// bridge-owned, but can never complete a retired request or emit a text.
    var bridgeRetiredSends: [String: (chatID: String, send: PendingBridgeSend)] = [:]
    // Sender names and own-send correlation for the account bridge.
    var bridgeTextQueues: [String: [PendingBridgeText]] = [:]
    var bridgeOwnIDs: Set<BridgeMessageKey> = []
    var bridgeNameCache: [String: String] = [:]
    var bridgeNameKeysByToken: [String: String] = [:]
    var bridgeNameTokensByKey: [String: String] = [:]

    init(
        transport: TDLibTransport,
        onEvent: @escaping (SessionEvent) -> Void,
        mediaCache: ManagedMediaCache? = nil,
        authTimeoutSeconds: Double = 20,
        timeoutScheduler: AuthTimeoutScheduling? = nil,
        tracksAccountGroups: Bool = false
    ) {
        self.tracksAccountGroups = tracksAccountGroups
        self.transport = transport
        self.mediaCache = mediaCache
        self.onEvent = onEvent
        self.authTimeoutSeconds = authTimeoutSeconds
        self.timeoutScheduler = timeoutScheduler ?? DispatchAuthTimeoutScheduler(queue: queue)
    }

    func start() {
        let shouldStart = queue.sync {
            guard !readerStarted else { return false }
            readerStarted = true
            running = true
            emit(.safe(.clientCreated))
            return true
        }
        guard shouldStart else { return }
        let reader = Thread { [weak self] in
            guard let self else { return }
            while self.isRunning {
                guard let text = self.transport.receive(timeout: 0.2) else { continue }
                self.queue.sync { if self.running { self.applyUpdate(text) } }
            }
            self.queue.sync {
                self.running = false
                self.transport.close()
                self.bridgeDownloads.removeAll()
                self.bridgeRetiredSends.removeAll()
                self.bridgeSweep?.complete(false)
                self.bridgeSweep = nil
                self.mediaCache?.setTDLibOpen(false)
                self.emit(.safe(.readerStopped))
            }
        }
        reader.name = "telegram-account-spike.reader"
        reader.start()
    }

    /// Ответ getOption сопоставляется по @extra, отдельно от стартового updateOption.
    func probeVersion() {
        queue.async {
            self.transport.send(TDLibRequests.getOption(name: "version", extra: self.versionExtra))
        }
    }

    func stop() {
        queue.async {
            self.clearPendingSilently()
            self.disarmBridge()
            self.finishGroupLoad(nil)
            self.mediaMaintenanceStarted = false
            self.running = false
        }
    }

    private var isRunning: Bool {
        queue.sync { running }
    }

    // MARK: - Действия только по явному пользовательскому вводу

    /// Кнопка «Применить» после ввода api_id/api_hash в UI.
    func applyParameters(apiID: Int, apiHash: SecretString, key: Data) throws {
        let path = try SessionDirectory.prepare()
        applyParameters(apiID: apiID, apiHash: apiHash, key: key, databaseDirectory: path)
    }

    /// Внутренняя точка для офлайн-тестов: не трогает файловую систему.
    func applyParameters(apiID: Int, apiHash: SecretString, key: Data, databaseDirectory: String) {
        queue.async {
            guard self.machine.step == .waitTdlibParameters else {
                self.emit(.safe(.authWrongStepIgnored(.parameters)))
                return
            }
            guard self.pendingAuth == nil else {
                self.emit(.safe(.authDuplicateIgnored(.parameters)))
                return
            }
            if let error = TDLibRequests.parameterInputError(apiID: apiID, apiHash: apiHash) {
                self.emit(.safe(.parameterInputRejected(error)))
                return
            }
            let extra = self.beginPending(.parameters)
            if let cache = self.mediaCache {
                cache.setTDLibOpen(true)
                self.transport.send(TDLibRequests.mediaBoolOption("store_all_files_in_files_directory",
                                                                 value: true, extra: "bridge-media-storage-option"))
                self.transport.send(TDLibRequests.mediaBoolOption("use_storage_optimizer",
                                                                 value: false, extra: "bridge-media-disable-optimizer"))
            }
            self.transport.send(TDLibRequests.setTdlibParameters(
                apiID: apiID, apiHash: apiHash, databaseDirectory: databaseDirectory,
                databaseEncryptionKey: key, extra: extra, filesDirectory: self.mediaCache?.tdlibURL.path
            ))
        }
    }

    func submitPhone(_ value: SecretString) {
        submit(.phone, value: value)
    }

    func submitEmailAddress(_ value: SecretString) {
        submit(.emailAddress, value: value)
    }

    func submitEmailCode(_ value: SecretString) {
        submit(.emailCode, value: value)
    }

    func submitCode(_ value: SecretString) {
        submit(.code, value: value)
    }

    func submitPassword(_ value: SecretString) {
        submit(.password, value: value)
    }

    /// Единственная точка отправки шагов авторизации. Пока предыдущий запрос
    /// ожидает ответа, повторное нажатие игнорируется (защита от двойного клика).
    private func submit(_ kind: AuthRequestKind, value: SecretString) {
        queue.async {
            guard self.machine.step.inputKind == kind.inputKind else {
                self.emit(.safe(.authWrongStepIgnored(kind)))
                return
            }
            guard self.pendingAuth == nil else {
                self.emit(.safe(.authDuplicateIgnored(kind)))
                return
            }
            let request: (SecretString, String?) -> String
            let input: SecretString
            switch kind {
            case .parameters:
                return
            case .phone:
                guard let normalized = TDLibRequests.normalizedPhoneNumber(value) else {
                    self.emit(.safe(.phoneInputRejected))
                    return
                }
                input = normalized
                request = TDLibRequests.setAuthenticationPhoneNumber
            case .emailAddress:
                input = value
                request = TDLibRequests.setAuthenticationEmailAddress
            case .emailCode:
                input = value
                request = TDLibRequests.checkAuthenticationEmailCode
            case .code:
                input = value
                request = TDLibRequests.checkAuthenticationCode
            case .password:
                input = value
                request = TDLibRequests.checkAuthenticationPassword
            }
            let extra = self.beginPending(kind)
            self.transport.send(request(input, extra))
        }
    }

    // MARK: - Ожидание ответа, тайм-аут и корреляция

    private func beginPending(_ kind: AuthRequestKind) -> String {
        authGeneration &+= 1
        let generation = authGeneration
        let token = timeoutScheduler.schedule(after: authTimeoutSeconds) { [weak self] in
            self?.queue.async { self?.handleAuthTimeout(generation: generation) }
        }
        let extra = kind.extra(generation: generation)
        pendingAuth = PendingAuthRequest(
            kind: kind, extra: extra, generation: generation, timeoutToken: token
        )
        emit(.safe(.authPending(kind, timeoutSeconds: Int(authTimeoutSeconds.rounded()))))
        return extra
    }

    /// Тайм-аут только показывает состояние. Запрос повторно НЕ отправляется.
    private func handleAuthTimeout(generation: UInt64) {
        guard let pending = pendingAuth, pending.generation == generation else { return }
        pendingAuth = nil
        emit(.safe(.authTimedOut(pending.kind)))
    }

    /// Смена состояния авторизации — единственный признак успеха запроса TDLib.
    private func completePending() {
        guard let pending = pendingAuth else { return }
        timeoutScheduler.cancel(pending.timeoutToken)
        pendingAuth = nil
        emit(.safe(.authSucceeded(pending.kind)))
    }

    private func clearPendingSilently() {
        guard let pending = pendingAuth else { return }
        timeoutScheduler.cancel(pending.timeoutToken)
        pendingAuth = nil
    }

    /// Ошибка TDLib. Сопоставляем только по `@extra`; сырой `message` не выводим.
    /// Поздняя ошибка предыдущей попытки не сбрасывает текущий запрос.
    private func handleError(_ update: [String: Any]) {
        let code = (update["code"] as? NSNumber)?.intValue ?? 0
        let message = TDJSON.string(update, "message") ?? ""
        let extra = TDJSON.string(update, "@extra")

        if let pending = pendingAuth, extra == pending.extra {
            timeoutScheduler.cancel(pending.timeoutToken)
            pendingAuth = nil
            let category = TelegramErrorClassifier.classify(code: code, message: message, request: pending.kind)
            emit(.safe(.authFailed(pending.kind, category, code)))
            return
        }
        if let extra, let kind = AuthRequestKind(extra: extra) {
            emit(.safe(.authLateResultIgnored(kind)))
            return
        }
        let category = TelegramErrorClassifier.classify(code: code, message: message)
        emit(.safe(.unexpectedError(category, code)))
    }

    /// Legacy standalone snapshot of the main list.
    func requestGroups() {
        queue.async {
            guard self.machine.step == .ready else { return }
            self.transport.send(TDLibRequests.getChats())
        }
    }

    func discoverGroups(id: UUID, includeDiagnostics: Bool = false,
                        completion: @escaping ([ChatSummary]?, TelegramGroupDiagnostics?) -> Void) {
        queue.async { [self] in
            guard self.machine.step == .ready, self.connectionState == .ready else {
                completion(nil, includeDiagnostics ? .ended(.notReady) : nil)
                return
            }
            guard self.groupLoad == nil else {
                completion(nil, includeDiagnostics ? .ended(.busy) : nil)
                return
            }
            let timeout = self.timeoutScheduler.schedule(after: 20) { [weak self] in
                guard let self, self.groupLoad?.id == id else { return }
                self.finishGroupLoad(nil, outcome: .timeout)
            }
            self.advertisedGroups = []
            self.groupLoad = GroupLoad(id: id, timeout: timeout, includeDiagnostics: includeDiagnostics,
                                       completion: completion)
            self.loadNextChatPage()
        }
    }

    func cancelGroupDiscovery(id: UUID) {
        queue.async {
            guard self.groupLoad?.id == id else { return }
            self.finishGroupLoad(nil, outcome: .cancelled)
        }
    }

    private func loadNextChatPage() {
        guard var load = groupLoad else { return }
        guard load.pages < 256 else { finishGroupLoad(nil, outcome: .pageLimit); return }
        load.pages += 1
        load.extra = "bridge-group-load-\(UUID().uuidString)"
        groupLoad = load
        transport.send(TDLibRequests.loadChats(archive: load.archive, extra: load.extra))
    }

    private func finishGroupLoad(_ list: [ChatSummary]?, outcome: TelegramGroupDiagnostics.Outcome = .notReady) {
        guard let load = groupLoad else { return }
        groupLoad = nil
        timeoutScheduler.cancel(load.timeout)
        advertisedGroups = list ?? []
        let diagnostics = load.includeDiagnostics ? groupDiagnostics(list, pages: load.pages, outcome: outcome) : nil
        load.completion(list, diagnostics)
    }

    private func groupDiagnostics(_ list: [ChatSummary]?, pages: Int,
                                  outcome: TelegramGroupDiagnostics.Outcome) -> TelegramGroupDiagnostics {
        guard let list else { return .ended(outcome, pages: pages) }
        let main = list.filter { listedChats[$0.id]?.contains("chatListMain") == true }.count
        var privateChats = 0
        var channels = 0
        var otherChats = 0
        var ineligibleGroups = 0
        for chat in chats.values where listedChats[chat.id]?.isEmpty == false {
            if chat.isGroup {
                if !isCurrentGroupMember(chat.id) { ineligibleGroups += 1 }
            } else if chat.typeName == "chatTypePrivate" {
                privateChats += 1
            } else if chat.typeName == "chatTypeSupergroup" && chat.isChannel {
                channels += 1
            } else {
                otherChats += 1
            }
        }
        return .init(outcome: .complete, pages: pages, mainGroups: main, archiveOnlyGroups: list.count - main,
                     privateChats: privateChats, channels: channels, otherChats: otherChats,
                     ineligibleGroups: ineligibleGroups)
    }

    private func consumeGroupPage(_ update: [String: Any], type: String, extra: String) {
        guard let load = groupLoad, load.extra == extra else { return }
        if type == "ok" {
            // TDLib can return fewer than its requested limit before the end.
            loadNextChatPage()
        } else if type == "error", TDJSON.int64(update["code"]) == 404 {
            if load.archive {
                let groups = chats.values.filter { $0.isGroup && isCurrentGroupMember($0.id) }
                    .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
                finishGroupLoad(groups, outcome: .complete)
            } else {
                groupLoad?.archive = true
                loadNextChatPage()
            }
        } else {
            finishGroupLoad(nil, outcome: .error)
        }
    }

    private func chatListName(_ list: [String: Any]) -> String? {
        let name = TDJSON.string(list, "@type")
        return name == "chatListMain" || name == "chatListArchive" ? name : nil
    }

    private func trackChatList(_ update: [String: Any], type: String) {
        guard type == "updateChatAddedToList" || type == "updateChatRemovedFromList",
              let id = TDJSON.int64(update["chat_id"]),
              let list = TDJSON.child(update, "chat_list").flatMap(chatListName) else { return }
        let chat = String(id)
        if type == "updateChatAddedToList" {
            listedChats[chat, default: []].insert(list)
        } else {
            listedChats[chat]?.remove(list)
        }
    }

    private func trackGroupMembership(_ update: [String: Any], type: String) {
        let field: String
        switch type {
        case "updateBasicGroup": field = "basic_group"
        case "updateSupergroup": field = "supergroup"
        default: return
        }
        guard let group = TDJSON.child(update, field), let id = TDJSON.int64(group["id"]),
              let status = TDJSON.child(group, "status") else { return }
        let member: Bool
        switch TDJSON.string(status, "@type") {
        case "chatMemberStatusMember", "chatMemberStatusAdministrator": member = true
        case "chatMemberStatusCreator", "chatMemberStatusRestricted":
            member = TDJSON.bool(status, "is_member") == true
        default: member = false
        }
        groupMembership["\(field):\(id)"] = member && (field != "basic_group" || TDJSON.bool(group, "is_active") == true)
    }

    private func isCurrentGroupMember(_ id: String) -> Bool {
        guard let key = groupKeys[id], groupMembership[key] == true else { return false }
        return !(listedChats[id] ?? []).isEmpty
    }

    func isAdvertisedBridgeGroup(_ id: String) -> Bool {
        advertisedGroups.contains { $0.id == id } &&
            (!tracksAccountGroups || (connectionState == .ready && isCurrentGroupMember(id)))
    }

    /// Явный выбор группы пользователем из показанного списка.
    func selectGroup(id: String) {
        queue.async {
            guard let index = self.advertisedGroups.firstIndex(where: { $0.id == id }) else { return }
            let summary = self.advertisedGroups[index]
            self.filter.select(summary)
            self.gate = SendGate(targetShown: true)
            self.emit(.selected(index: index, summary: summary))
            self.emit(.safe(.chatSelected(index)))
        }
    }

    /// Единственная отправка в спайке: цель уже показана, пользователь нажал кнопку.
    func manualSend(text: String, userConfirmed: Bool) {
        queue.async {
            guard self.machine.step == .ready, self.filter.hasSelection,
                  let selection = self.filter.selection, let chatID = Int(selection.chatID),
                  self.gate.claim(userConfirmed: userConfirmed)
            else {
                self.emit(.safe(.manualSendRejected))
                return
            }
            self.transport.send(TDLibRequests.sendMessage(chatID: chatID, text: text))
            self.emit(.safe(.manualSendClaimed))
        }
    }

    // MARK: - Разбор обновлений (только из serial-очереди)

    /// Единственный вход для входящих JSON от TDLib. Тесты вызывают напрямую.
    func processIncoming(_ text: String) {
        queue.sync { applyUpdate(text) }
    }

    private func applyUpdate(_ text: String) {
        guard let update = TDJSON.parse(text) else {
            emit(.error)
            return
        }
        // Ошибки TDLib обрабатываются ДО машины состояний: `@type:error` не меняет
        // шаг авторизации, но должен быть сопоставлен с ожидающим запросом.
        let type = TDJSON.string(update, "@type") ?? ""
        if let extra = TDJSON.string(update, "@extra"), extra.hasPrefix("bridge-group-load-") {
            consumeGroupPage(update, type: type, extra: extra)
            return
        }
        if consumeStickerDiagnostic(update) { return }
        if consumeBridgeFileUpdate(update, type: type) { return }
        if consumeBridgeSendUpdate(update, type: type) { return }
        // Correlated sender-name replies use the same @extra mechanism as the
        // rest of the bridge and are consumed before the auth state machine.
        if let extra = TDJSON.string(update, "@extra"), bridgeNameKeysByToken[extra] != nil {
            consumeBridgeNameResponse(update, extra: extra)
            return
        }
        if type == "error" {
            handleError(update)
            return
        }
        if let step = machine.consume(update: update) {
            switch step {
            case .waitTdlibParameters, .loggingOut, .closing, .closed, .unknown:
                clearPendingSilently()
            default:
                completePending()
            }
            disarmBridge()
            finishGroupLoad(nil)
            advertisedGroups.removeAll()
            if step != .ready {
                chats.removeAll()
                listedChats.removeAll()
                groupKeys.removeAll()
                groupMembership.removeAll()
            }
            bridgeLatest.removeAll()
            emit(.auth(step))
            if step == .ready {
                filter.clear()
                gate = SendGate()
                if !stickerDiagnosticOnly { scheduleMediaMaintenance() }
            }
        }
        if stickerDiagnosticOnly { return }
        // Состояние соединения очищается до фиксированного перечисления: вложенные
        // поля (адреса, задержки) не читаются и не показываются.
        if TDJSON.string(update, "@type") == "updateConnectionState",
           let state = TDJSON.child(update, "state") {
            let connection = ConnectionState.from(state)
            connectionState = connection
            if tracksAccountGroups, connection != .ready {
                finishGroupLoad(nil)
                advertisedGroups.removeAll()
            }
            emit(.safe(.connectionState(connection)))
        }
        if tracksAccountGroups {
            trackChatList(update, type: type)
            trackGroupMembership(update, type: type)
        }
        if type == "updateNewChat",
           let chat = TDJSON.child(update, "chat"),
           let summary = ChatSummary.parse(chat) {
            chats[summary.id] = summary
            if tracksAccountGroups {
                if let lists = chat["chat_lists"] as? [[String: Any]] {
                    listedChats[summary.id] = Set(lists.compactMap(chatListName))
                }
                if let groupType = TDJSON.child(chat, "type") {
                    for field in ["basic_group", "supergroup"] {
                        if let id = TDJSON.int64(groupType[field + "_id"]) {
                            groupKeys[summary.id] = "\(field):\(id)"
                        }
                    }
                }
            }
            if let message = TDJSON.child(chat, "last_message") {
                observeBridgeMessage(chatID: summary.id, message: message)
            }
        }
        if type == "updateChatLastMessage", let chat = TDJSON.int64(update["chat_id"]),
           let message = TDJSON.child(update, "last_message") {
            observeBridgeMessage(chatID: String(chat), message: message)
        }
        if !tracksAccountGroups, machine.step == .ready, type == "chats",
           let ids = update["chat_ids"] as? [Any] {
            let wanted = Set(ids.compactMap { TDJSON.int64($0) }.map(String.init))
            let groups = wanted.compactMap { self.chats[$0] }
                .filter(\.isGroup)
                .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            advertisedGroups = groups
            emit(.chats(groups))
            emit(.safe(.groupsCount(groups.count)))
        }
        // Стартовое обновление TDLib: не является ответом на наш getOption.
        if TDJSON.string(update, "@type") == "updateOption",
           TDJSON.string(update, "name") == "version",
           let value = TDJSON.child(update, "value"),
           TDJSON.string(value, "@type") == "optionValueString",
           let version = TDJSON.string(value, "value") {
            emit(.safe(.startupOptionVersion(version)))
        }
        // Настоящий ответ на getOption: TDLib эхом возвращает наш @extra.
        if TDJSON.string(update, "@extra") == versionExtra,
           TDJSON.string(update, "@type") == "optionValueString",
           let version = TDJSON.string(update, "value") {
            emit(.safe(.optionVersionResponse(version)))
        }
        if type == "updateNewMessage", let message = TDJSON.child(update, "message") {
            consumeBridgeMessage(message)
        }
        if let event = filter.accept(update) {
            emit(.message(event))
        }
    }

    func emit(_ event: SessionEvent) {
        onEvent(event)
    }
}
