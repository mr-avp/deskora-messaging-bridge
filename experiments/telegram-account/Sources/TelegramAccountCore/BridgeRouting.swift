import Foundation

/// TDLib message IDs are scoped to their chat. A bare ID from one chat must
/// never suppress an unrelated message with the same number in another chat.
struct BridgeMessageKey: Hashable {
    let chatID: String
    let messageID: Int64
}

struct BridgeMessageEvent: Equatable {
    let run: UUID
    let chatID: String
    let messageID: Int64
    let text: String
    /// Display name taken from the TDLib sender, never from the message text.
    let author: String
    let sequence: UInt64
    let media: BridgeMedia?
    let unsupportedMedia: Bool
    let stickerRejection: BridgeMedia.StickerRejection?
}

/// A text that waits for up to two asynchronous gates before it is emitted:
/// sender-name resolution and correlation with an in-flight bridge send.
/// Each chat keeps its own arrival order on the serial controller.
struct PendingBridgeText {
    let run: UUID
    let chatID: String
    let messageID: Int64
    let text: String
    let media: BridgeMedia?
    let unsupportedMedia: Bool
    let stickerRejection: BridgeMedia.StickerRejection?
    var author: String?
    var nameToken: String?
    /// Requests that could own this outgoing update, all in this chat.
    var waitingForSendExtras: Set<String>

}

struct PendingBridgeSend {
    let extra: String
    let complete: (Bool) -> Void
    var lease: ManagedMediaCache.Lease?
    /// Final ID from the correlated response, awaiting exact snapshot confirmation.
    var snapshotFloor: Int64?
    /// Temporary ID from the correlated response.
    var temporaryID: Int64?
    /// Final ID positively confirmed by an update or by the response.
    var finalID: Int64?
    /// IDs tied to this request by `@extra` or by a matched temporary ID. Every
    /// one of them is marked bridge-owned before the text queue is drained.
    var correlatedIDs: Set<Int64> = []
    /// Send updates seen before the response. Staged only: no ID is owned and
    /// no request is completed until the response matches the temporary ID.
    var earlyResults: [Int64: Bool] = [:]
    var earlyFinals: [Int64: Int64] = [:]

    /// Staging is not correlation. Only an ID echoed by TDLib for our own
    /// `@extra` request (or matched to its temporary ID) opens the gate.
    var hasCorrelatedID: Bool { !correlatedIDs.isEmpty }
    func isCorrelated(_ id: Int64) -> Bool { correlatedIDs.contains(id) }
}

private enum BridgeSender {
    /// Safe label when a sender cannot be resolved. Contains no ID, text or
    /// phone number and is identical to the previous hardcoded author.
    static let fallback = "Telegram"
}

extension SessionController {
    /// `preserveDedupe` is used only by account recovery: a resumed run keeps
    /// the chat-scoped seen/owned ID sets so a late echo of an uncertain send
    /// from the retired run can never be emitted as a fresh human message.
    func selectBridgeRoutes(_ ids: [String], run: UUID, preserveDedupe: Bool = false,
                            completion: @escaping (Bool) -> Void) {
        queue.async {
            guard self.machine.step == .ready, self.bridgeRun == nil,
                  !ids.isEmpty, Set(ids).count == ids.count,
                  ids.allSatisfy(self.isAdvertisedBridgeGroup)
            else { completion(false); return }
            self.bridgeRun = run
            self.bridgeRoutes = Dictionary(uniqueKeysWithValues: ids.map { ($0, self.bridgeLatest[$0] ?? 0) })
            // Buffered texts belong to the retired generation: drop them all.
            self.bridgeTextQueues.removeAll()
            if !preserveDedupe {
                self.bridgeSeen.removeAll()
                self.bridgeRetiredSends = self.bridgeRetiredSends.filter { $0.value.send.lease != nil }
            }
            self.bridgeNameCache.removeAll()
            self.bridgeNameKeysByToken.removeAll()
            self.bridgeNameTokensByKey.removeAll()
            completion(true)
        }
    }

    func stopBridge(run: UUID? = nil, preserveDedupe: Bool = false) {
        queue.async {
            guard run == nil || self.bridgeRun == run else { return }
            if preserveDedupe { self.retireBridgeForRecovery() } else { self.disarmBridge() }
        }
    }

    /// Full teardown: no future run may inherit this run's correlation state.
    func disarmBridge() {
        cancelBridgeDownloads()
        bridgeRun = nil
        bridgeRoutes.removeAll()
        bridgeSeen.removeAll()
        bridgeTextQueues.removeAll()
        bridgeOwnIDs = Set((Array(bridgeSends.map { ($0.key, $0.value) }) +
            bridgeRetiredSends.values.map { ($0.chatID, $0.send) }).flatMap { chat, send in
            send.lease == nil ? [] : send.correlatedIDs.map { BridgeMessageKey(chatID: chat, messageID: $0) }
        })
        bridgeRetiredSends = bridgeRetiredSends.filter { $0.value.send.lease != nil }
        bridgeNameCache.removeAll()
        bridgeNameKeysByToken.removeAll()
        bridgeNameTokensByKey.removeAll()
        let pending = bridgeSends
        bridgeSends.removeAll()
        for (chatID, send) in pending {
            if send.lease != nil { bridgeRetiredSends[send.extra] = (chatID, send) }
            send.complete(false)
        }
    }

    /// Recovery teardown: retire the gate and every in-flight request, but keep
    /// chat-scoped seen/owned IDs. A late `@extra` response can still mark IDs
    /// as bridge-owned, but cannot complete a retired request or emit text.
    private func retireBridgeForRecovery() {
        cancelBridgeDownloads()
        bridgeRun = nil
        bridgeRoutes.removeAll()
        bridgeTextQueues.removeAll()
        bridgeNameCache.removeAll()
        bridgeNameKeysByToken.removeAll()
        bridgeNameTokensByKey.removeAll()
        for (chatID, send) in bridgeSends {
            bridgeRetiredSends[send.extra] = (chatID, send)
            // The retired request is resolved as unknown: it is never retried
            // and never completes again when a late response arrives.
            send.complete(false)
        }
        bridgeSends.removeAll()
        // Expire each retired slot on its original request deadline.
    }

    // One in-flight request per chat. A pending message response supplies a
    // temporary ID. Only the final send update or a correlated fresh chat snapshot
    // completes the request successfully.
    func sendBridge(chatID: String, text: String, run: UUID, media: BridgeUploadKind? = nil,
                    lease: ManagedMediaCache.Lease? = nil, duration: Int = 0, completion: @escaping (Bool) -> Void) {
        queue.async { [self] in
            guard self.machine.step == .ready, self.bridgeRun == run,
                  self.bridgeRoutes[chatID] != nil, self.bridgeSends[chatID] == nil,
                  let numericID = Int(chatID)
            else { completion(false); return }
            let extra = "bridge-send-\(UUID().uuidString)"
            let request: String
            if let media {
                guard self.storageOptionAccepted, let lease, let path = self.mediaCache?.uploadPath(lease) else {
                    completion(false)
                    return
                }
                request = TDLibRequests.sendMedia(chatID: numericID, kind: media, path: path, caption: text,
                                                   extra: extra, duration: duration)
            } else {
                request = TDLibRequests.sendMessage(chatID: numericID, text: text, extra: extra)
            }
            self.bridgeSends[chatID] = PendingBridgeSend(extra: extra, complete: completion, lease: lease)
            self.transport.send(request)
            self.queue.asyncAfter(deadline: .now() + (media == nil ? 30 : 120)) { [weak self] in
                guard let self else { return }
                if let send = self.bridgeSends[chatID], send.extra == extra {
                    // TDLib can still be uploading. Keep its file and correlation
                    // until a terminal update or native shutdown.
                    if send.lease != nil { self.bridgeRetiredSends[extra] = (chatID, send) }
                    self.finishBridgeSend(chatID, succeeded: false)
                } else if self.bridgeRetiredSends[extra]?.send.lease == nil,
                          self.bridgeRetiredSends.removeValue(forKey: extra) != nil {
                    self.resolveBridgeSends(chatID: chatID)
                }
            }
        }
    }

    private func finishBridgeSend(_ chatID: String, succeeded: Bool) {
        bridgeSends.removeValue(forKey: chatID)?.complete(succeeded)
        resolveBridgeSends(chatID: chatID)
    }

    /// Mark every known ID of one request as bridge-owned in a single step and
    /// only then release the queued texts. A drain between the temporary and the
    /// final ID, or a drain caused by another chat, would let an echo escape.
    private func rememberBridgeSendIDs(chatID: String, ids: [Int64]) {
        for id in ids {
            bridgeOwnIDs.insert(BridgeMessageKey(chatID: chatID, messageID: id))
        }
        resolveBridgeSends(chatID: chatID)
    }

    /// Resolve send gates in this chat only. Other chats drain independently.
    private func resolveBridgeSends(chatID: String) {
        guard var texts = bridgeTextQueues[chatID] else { return }
        let pending = bridgeSends[chatID]
        texts.removeAll { text in
            bridgeOwnIDs.contains(BridgeMessageKey(chatID: chatID, messageID: text.messageID))
        }
        for index in texts.indices {
            texts[index].waitingForSendExtras = texts[index].waitingForSendExtras.filter { extra in
                if let pending, pending.extra == extra { return !pending.hasCorrelatedID }
                return bridgeRetiredSends[extra].map { !$0.send.hasCorrelatedID } ?? false
            }
        }
        bridgeTextQueues[chatID] = texts
        drainBridgeText(chatID: chatID)
    }

    private func drainBridgeText(chatID: String) {
        guard let texts = bridgeTextQueues[chatID] else { return }
        let blocked = texts.firstIndex { !$0.waitingForSendExtras.isEmpty || $0.author == nil }
            ?? texts.endIndex
        bridgeTextQueues[chatID] = blocked == texts.endIndex ? nil : Array(texts[blocked...])
        for text in texts[..<blocked] {
            guard bridgeRun == text.run, let author = text.author else { continue }
            if text.unsupportedMedia && text.text.isEmpty {
                emit(.bridgeMediaSkipped(text.run, chatID, text.stickerRejection))
                continue
            }
            bridgeSequence &+= 1
            emit(.bridgeMessage(BridgeMessageEvent(
                run: text.run, chatID: chatID, messageID: text.messageID,
                text: text.text, author: author, sequence: bridgeSequence,
                media: text.media, unsupportedMedia: text.unsupportedMedia,
                stickerRejection: text.stickerRejection)))
        }
    }

    // MARK: - Sender-name resolution

    private func bridgeUserName(_ user: [String: Any]) -> String? {
        let first = TDJSON.string(user, "first_name") ?? ""
        let last = TDJSON.string(user, "last_name") ?? ""
        let composed = [first, last]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: " ")
        return composed.isEmpty ? nil : composed
    }

    /// Returns a resolved author, or nil when a correlated `getUser`/`getChat`
    /// reply is still pending. One request per sender key; all waiting texts
    /// share its token so order is never changed by a faster neighbour.
    private func bridgeAuthor(for message: [String: Any]) -> (String?, String?) {
        if let signature = TDJSON.string(message, "author_signature"), !signature.isEmpty {
            return (signature, nil)
        }
        guard let sender = TDJSON.child(message, "sender_id"),
              let type = TDJSON.string(sender, "@type") else {
            return (BridgeSender.fallback, nil)
        }
        let id: Int64
        let key: String
        switch type {
        case "messageSenderUser":
            guard let userID = TDJSON.int64(sender["user_id"]) else { return (BridgeSender.fallback, nil) }
            id = userID
            key = "u:\(userID)"
        case "messageSenderChat":
            guard let chatID = TDJSON.int64(sender["chat_id"]) else { return (BridgeSender.fallback, nil) }
            id = chatID
            key = "c:\(chatID)"
        default:
            return (BridgeSender.fallback, nil)
        }
        if let cached = bridgeNameCache[key] { return (cached, nil) }
        if let existing = bridgeNameTokensByKey[key] { return (nil, existing) }

        let token = "bridge-sender-\(UUID().uuidString)"
        bridgeNameTokensByKey[key] = token
        bridgeNameKeysByToken[token] = key
        let request: String
        if type == "messageSenderUser" {
            request = TDLibRequests.getUser(userID: id, extra: token)
        } else {
            request = TDLibRequests.getChat(chatID: id, extra: token)
        }
        transport.send(request)
        // A missing reply must not strand a text forever; fall back safely.
        queue.asyncAfter(deadline: .now() + 5) { [self] in
            finishBridgeName(token: token, name: nil)
        }
        return (nil, token)
    }

    func consumeBridgeNameResponse(_ update: [String: Any], extra: String) {
        let type = TDJSON.string(update, "@type") ?? ""
        var name: String?
        if type == "user" {
            name = bridgeUserName(update)
        } else if type == "chat", let title = TDJSON.string(update, "title"), !title.isEmpty {
            name = title
        }
        finishBridgeName(token: extra, name: name)
    }

    private func finishBridgeName(token: String, name: String?) {
        guard let key = bridgeNameKeysByToken.removeValue(forKey: token) else { return }
        bridgeNameTokensByKey.removeValue(forKey: key)
        let resolved = name ?? BridgeSender.fallback
        bridgeNameCache[key] = resolved
        for chatID in Array(bridgeTextQueues.keys) {
            guard var texts = bridgeTextQueues[chatID],
                  texts.contains(where: { $0.nameToken == token }) else { continue }
            for index in texts.indices where texts[index].nameToken == token {
                texts[index].author = resolved
                texts[index].nameToken = nil
            }
            bridgeTextQueues[chatID] = texts
            drainBridgeText(chatID: chatID)
        }
    }

    // MARK: - Send correlation and incoming texts

    func consumeBridgeSendUpdate(_ update: [String: Any], type: String) -> Bool {
        if let extra = TDJSON.string(update, "@extra"), extra.hasPrefix("snapshot-bridge-send-") {
            let requestExtra = String(extra.dropFirst("snapshot-".count))
            guard bridgeRetiredSends[requestExtra] == nil,
                  let (chatID, send) = bridgeSends.first(where: { "snapshot-" + $0.value.extra == extra }),
                  let final = send.snapshotFloor else { return true }
            if type == "error" {
                finishBridgeSend(chatID, succeeded: false)
            } else if type == "chat", TDJSON.int64(update["id"]).map(String.init) == chatID,
                      let last = TDJSON.child(update, "last_message"),
                      TDJSON.child(last, "sending_state") == nil,
                      // A newer last message belongs to somebody else. Only the
                      // exact ID learned from our own @extra response confirms.
                      TDJSON.int64(last["id"]) == final {
                finishBridgeSend(chatID, succeeded: true)
            }
            return true
        }
        if let extra = TDJSON.string(update, "@extra"), extra.hasPrefix("bridge-send-") {
            let retired = bridgeRetiredSends[extra]
            let isRetired = retired != nil
            guard let chatID = bridgeSends.first(where: { $0.value.extra == extra })?.key
                      ?? retired?.chatID
            else { return true }
            guard type == "message", TDJSON.int64(update["chat_id"]).map(String.init) == chatID,
                  let id = TDJSON.int64(update["id"])
            else {
                if isRetired {
                    bridgeRetiredSends.removeValue(forKey: extra)
                    resolveBridgeSends(chatID: chatID)
                } else {
                    finishBridgeSend(chatID, succeeded: false)
                }
                return true
            }
            let state = TDJSON.child(update, "sending_state").flatMap { TDJSON.string($0, "@type") }
            if state == "messageSendingStatePending" {
                var staged: Bool?
                var stagedFinal: Int64?
                if let retired = bridgeRetiredSends[extra] {
                    stagedFinal = retired.send.earlyFinals[id]
                    var updated = retired.send
                    updated.temporaryID = id
                    updated.correlatedIDs.insert(id)
                    if let stagedFinal { updated.correlatedIDs.insert(stagedFinal) }
                    updated.earlyResults.removeAll()
                    updated.earlyFinals.removeAll()
                    if retired.send.earlyResults[id] != nil {
                        bridgeRetiredSends.removeValue(forKey: extra)
                    } else {
                        bridgeRetiredSends[extra] = (retired.chatID, updated)
                    }
                } else {
                    guard var send = bridgeSends[chatID] else { return true }
                    staged = send.earlyResults[id]
                    stagedFinal = send.earlyFinals[id]
                    // Correlate the temporary ID and any matched final ID
                    // together, mark them ours, then let the queue drain.
                    send.temporaryID = id
                    send.correlatedIDs.insert(id)
                    if let stagedFinal {
                        send.finalID = stagedFinal
                        send.correlatedIDs.insert(stagedFinal)
                    }
                    send.earlyResults.removeAll()
                    send.earlyFinals.removeAll()
                    bridgeSends[chatID] = send
                }
                var ownedIDs = [id]
                if let stagedFinal { ownedIDs.append(stagedFinal) }
                rememberBridgeSendIDs(chatID: chatID, ids: ownedIDs)
                if let staged { finishBridgeSend(chatID, succeeded: staged) }
            } else if state == nil, id > 0, let chat = Int(chatID) {
                if isRetired {
                    // The retired request has its final ID. Release its gate.
                    bridgeRetiredSends.removeValue(forKey: extra)
                    rememberBridgeSendIDs(chatID: chatID, ids: [id])
                    bridgeLatest[chatID] = max(bridgeLatest[chatID] ?? 0, id)
                } else {
                    guard var send = bridgeSends[chatID] else { return true }
                    send.snapshotFloor = id
                    send.lease = nil // Native response is final; TDLib no longer reads its local file.
                    send.finalID = id
                    send.correlatedIDs.insert(id)
                    send.earlyResults.removeAll()
                    send.earlyFinals.removeAll()
                    bridgeSends[chatID] = send
                    rememberBridgeSendIDs(chatID: chatID, ids: [id])
                    transport.send(TDJSON.object([("@type", .string("getChat")), ("chat_id", .int(chat)),
                                                  ("@extra", .string("snapshot-" + extra))]))
                }
            } else if isRetired {
                bridgeRetiredSends.removeValue(forKey: extra)
                resolveBridgeSends(chatID: chatID)
            } else {
                finishBridgeSend(chatID, succeeded: false)
            }
            return true
        }
        guard type == "updateMessageSendSucceeded" || type == "updateMessageSendFailed",
              let message = TDJSON.child(update, "message"),
              let chat = TDJSON.int64(message["chat_id"]),
              let oldID = TDJSON.int64(update["old_message_id"])
        else { return false }
        let chatID = String(chat)
        let success = type == "updateMessageSendSucceeded"
        // A retired send can finish even after a new send starts in its
        // chat. Match both chat and temporary ID before claiming the echo.
        let retiredInChat = bridgeRetiredSends.filter { $0.value.chatID == chatID }
        if let match = retiredInChat.first(where: { $0.value.send.isCorrelated(oldID) }) {
            bridgeRetiredSends.removeValue(forKey: match.key)
            if success, let final = TDJSON.int64(message["id"]) {
                rememberBridgeSendIDs(chatID: chatID, ids: [oldID, final])
                bridgeLatest[chatID] = max(bridgeLatest[chatID] ?? 0, final)
            } else {
                resolveBridgeSends(chatID: chatID)
            }
            return true
        }

        // If a terminal update beats @extra, stage it only in unresolved
        // requests in this chat. A later exact temporary ID proves ownership.
        if bridgeSends[chatID]?.isCorrelated(oldID) != true {
            for (extra, retired) in retiredInChat where !retired.send.hasCorrelatedID {
                var possible = retired.send
                possible.earlyResults[oldID] = success
                if success { possible.earlyFinals[oldID] = TDJSON.int64(message["id"]) }
                bridgeRetiredSends[extra] = (chatID, possible)
            }
        }
        guard var send = bridgeSends[chatID] else { return true }
        if send.isCorrelated(oldID) {
            if success, let final = TDJSON.int64(message["id"]) {
                send.finalID = final
                send.correlatedIDs.insert(final)
                bridgeSends[chatID] = send
                rememberBridgeSendIDs(chatID: chatID, ids: [final])
            }
            finishBridgeSend(chatID, succeeded: success)
            if success { observeBridgeMessage(chatID: chatID, message: message) }
        } else if !send.hasCorrelatedID {
            // Before the response there is no proof this update is ours. Stage
            // it without claiming its old or final ID. The response decides.
            send.earlyResults[oldID] = success
            if success, let final = TDJSON.int64(message["id"]) { send.earlyFinals[oldID] = final }
            bridgeSends[chatID] = send
        }
        // Otherwise our send already correlates to a different ID: ignore.
        return true
    }

    func observeBridgeMessage(chatID: String, message: [String: Any]) {
        guard TDJSON.child(message, "sending_state") == nil,
              let id = TDJSON.int64(message["id"])
        else { return }
        bridgeLatest[chatID] = max(bridgeLatest[chatID] ?? 0, id)
        // Only the exact final ID of our own request confirms it. Any newer
        // message is somebody else's: it neither completes our send nor becomes
        // a bridge-owned ID.
        guard let send = bridgeSends[chatID], send.snapshotFloor == id else { return }
        finishBridgeSend(chatID, succeeded: true)
    }

    func consumeBridgeMessage(_ message: [String: Any]) {
        guard let chat = TDJSON.int64(message["chat_id"]),
              let id = TDJSON.int64(message["id"]) else { return }
        let chatID = String(chat)
        observeBridgeMessage(chatID: chatID, message: message)
        guard let run = bridgeRun, let floor = bridgeRoutes[chatID], id > floor,
              bridgeSeen[chatID, default: []].insert(id).inserted else { return }
        // Echo of a bridge send: correlated by request/response IDs, never by
        // text equality and never by a blanket is_outgoing rule.
        if bridgeOwnIDs.contains(BridgeMessageKey(chatID: chatID, messageID: id)) { return }

        guard TDJSON.child(message, "sending_state") == nil else { return }
        let outgoing = TDJSON.bool(message, "is_outgoing") == true
        var waitingForSendExtras: Set<String> = []
        if outgoing {
            if let send = bridgeSends[chatID], !send.hasCorrelatedID {
                waitingForSendExtras.insert(send.extra)
            }
            for (extra, retired) in bridgeRetiredSends
            where retired.chatID == chatID && !retired.send.hasCorrelatedID {
                waitingForSendExtras.insert(extra)
            }
        }

        guard let content = TDJSON.child(message, "content") else { return }
        let type = TDJSON.string(content, "@type")
        let isText = type == "messageText" || type == "messageAnimatedEmoji"
        let malformedPhoto = type == "messagePhoto" && TDJSON.child(content, "photo") == nil
        let ephemeral = TDJSON.child(message, "self_destruct_type") != nil || TDJSON.bool(content, "is_secret") == true
        let restricted = !isText && TDJSON.bool(message, "can_be_saved") == false
        let markedText = TDJSON.child(content, isText ? "text" : "caption").flatMap { TDJSON.string($0, "text") }
        let plainText = type == "messageAnimatedEmoji" ? TDJSON.string(content, "emoji") : markedText
        let body = ephemeral || malformedPhoto || restricted ? "" : plainText ?? ""
        let media = !isText && !ephemeral && !restricted ? BridgeMedia.parse(content) : nil
        let stickerRejection: BridgeMedia.StickerRejection? = type == "messageSticker" && media == nil
            ? .init(format: BridgeMedia.stickerFormat(in: content), restricted: ephemeral || restricted)
            : nil
        guard !isText || !body.isEmpty else { return }
        let (author, nameToken) = body.isEmpty && media == nil ? (BridgeSender.fallback, nil) : bridgeAuthor(for: message)
        bridgeTextQueues[chatID, default: []].append(PendingBridgeText(
            run: run, chatID: chatID, messageID: id, text: body, media: media,
            unsupportedMedia: !isText && media == nil, stickerRejection: stickerRejection,
            author: author, nameToken: nameToken, waitingForSendExtras: waitingForSendExtras))
        drainBridgeText(chatID: chatID)
    }
}
