import TelegramAccountCore
import SwiftUI
import WebKit

enum MaxMediaKind: String, Sendable { case photo, video, videoNote, voice, file }

enum MaxNavigationFailure: String {
    case dns, offline, timeout, connection, tls, cancelled, notStarted, processTerminated, other

    init(_ error: Error) {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else { self = .other; return }
        switch error.code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: self = .dns
        case NSURLErrorNotConnectedToInternet: self = .offline
        case NSURLErrorTimedOut: self = .timeout
        case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost: self = .connection
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired: self = .tls
        case NSURLErrorCancelled: self = .cancelled
        default: self = .other
        }
    }

    var title: String {
        switch self {
        case .dns: return L10n.text("dns_error")
        case .offline: return L10n.text("no_internet_connection")
        case .timeout: return L10n.text("timed_out")
        case .connection: return L10n.text("network_connection_error")
        case .tls: return L10n.text("secure_connection_error")
        case .cancelled: return L10n.text("page_load_interrupted")
        case .notStarted: return L10n.text("webkit_did_not_start_loading")
        case .processTerminated: return L10n.text("webkit_content_process_exited")
        case .other: return L10n.text("navigation_error")
        }
    }
}

@MainActor class MaxWeb: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let endpoint = URL(string: "https://web.max.ru")!
    var onMessage: (([String: Any]) -> Void)?
    var onContentProcessTerminated: (() -> Void)?
    var accountGroupDiscovery = false {
        didSet {
            guard oldValue != accountGroupDiscovery else { return }
            cancelAccountGroupDiscovery()
            documentGeneration = UUID().uuidString
            if let controller = relayController { installRelayScript(in: controller) }
            // A document-start script can only change on a new document.
            // Keep the existing WKWebView and its authenticated data store.
            if didAutoLoad { load() }
        }
    }
    private var documentGeneration = UUID().uuidString
    private weak var relayController: WKUserContentController?
    weak var stickerDiagnostic: StickerSessionDiagnostic?
    weak var audioObservation: MaxAudioObservation?
    weak var groupObservation: MaxGroupObservation?
    var websiteDataStore: WKWebsiteDataStore { .default() }
    lazy var view: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = websiteDataStore
        config.userContentController.add(self, name: "relay")
        relayController = config.userContentController
        installRelayScript(in: config.userContentController)
        let observing = audioObservation != nil || groupObservation != nil || stickerDiagnostic != nil
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        if #available(macOS 13.3, *), !observing { web.isInspectable = true }
        return web
    }()
    private func installRelayScript(in controller: WKUserContentController) {
        let source: String
        if stickerDiagnostic != nil {
            source = "{ const bridgeStickerDiagnostic = true; \(Self.script) }"
        } else if audioObservation != nil {
            source = "{ const bridgeObserveMaxAudio = true; \(Self.script) }"
        } else if groupObservation != nil {
            source = Self.groupObservationScript
        } else {
            let discovery = accountGroupDiscovery ? "const bridgeAccountGroupDiscovery = true; " : ""
            source = "{ \(discovery)const bridgeDocumentGeneration = '\(documentGeneration)'; \(Self.script) }"
        }
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    private var didAutoLoad = false
    private var currentNavigation: WKNavigation?
    private weak var terminatedNavigation: WKNavigation?
    private var contentProcessTerminated = false
    /// Validated target chat for the next load. Only a decimal MAX chat ID
    /// (optionally signed) is accepted; anything else keeps the root URL.
    /// This is set by the Model from the selected *saved* connection only.
    private(set) var desiredChatID: String?
    nonisolated static func validatedChatID(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.count <= 32 else { return nil }
        let digits = raw.hasPrefix("-") ? raw.dropFirst() : raw[...]
        guard !digits.isEmpty, digits.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
        return raw
    }
    /// One funnel for every MAX navigation: root by default, `https://web.max.ru/<id>`
    /// when a valid saved chat ID was armed. No string interpolation of raw input.
    static func url(forChatID raw: String?) -> URL {
        guard let id = validatedChatID(raw) else { return endpoint }
        return endpoint.appendingPathComponent(id, isDirectory: false)
    }
    func setDesiredChatID(_ raw: String?) {
        desiredChatID = Self.validatedChatID(raw)
    }
    /// Pure path check, kept separate so it can be tested without WebKit.
    static func isChatPath(_ path: String, matching id: String?) -> Bool {
        if let id { return path == "/\(id)" }
        return path.isEmpty || path == "/"
    }
    /// True when the web view already sits at the desired path. Only a manual
    /// transition may treat this as a no-op: wake/disconnect/recovery must
    /// always force a real reload because the URL says nothing about the socket.
    func isAtDesiredChat() -> Bool {
        Self.isChatPath(view.url?.path ?? "", matching: desiredChatID)
    }
    func load() {
        // An explicit load (startup, manual button, wake, recovery) is the
        // single navigation. Mark autoLoad done so mounting the panel cannot
        // immediately issue a second, identical navigation.
        didAutoLoad = true
        reportNavigation("requested")
        currentNavigation = view.load(URLRequest(url: Self.url(forChatID: desiredChatID)))
        if currentNavigation == nil { reportNavigation("fail-provisional", failure: .notStarted) }
    }
    func autoLoad() {
        guard !didAutoLoad else { return }
        didAutoLoad = true
        load()
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !accountGroupDiscovery || !contentProcessTerminated else { return }
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.host == "web.max.ru", let body = message.body as? [String: Any] else { return }
        if let stickerDiagnostic {
            if message.frameInfo.securityOrigin.protocol == "https" { stickerDiagnostic.receive(body) }
            return
        }
        if let audioObservation {
            if message.frameInfo.securityOrigin.protocol == "https" { audioObservation.receive(body) }
            return
        }
        if let groupObservation {
            if message.frameInfo.securityOrigin.protocol == "https" { groupObservation.receive(body) }
            return
        }
        guard body["documentGeneration"] as? String == documentGeneration else { return }
        onMessage?(body)
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, url.scheme == "https" || url.scheme == "about" else { decisionHandler(.cancel); return }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if let navigation, navigation === terminatedNavigation { return }
        contentProcessTerminated = false
        currentNavigation = navigation
        if let audioObservation {
            audioObservation.navigationStarted()
            return
        }
        if let groupObservation {
            groupObservation.navigationStarted()
            return
        }
        reportNavigation("start")
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard navigation === currentNavigation else { return }
        reportNavigation("commit")
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === currentNavigation else { return }
        reportNavigation("finish")
        guard !accountGroupDiscovery, audioObservation == nil, groupObservation == nil else { return }
        Task { @MainActor in
            let js = "JSON.stringify({title: document.title || '', textLen: (document.body && document.body.innerText ? document.body.innerText.length : 0), host: location.hostname || '', visibility: document.visibilityState || '', ws: (window.familyRelay && window.familyRelay.wsCount) || 0, ready: (window.familyRelay && window.familyRelay.loggedIn) || false})"
            let generation = documentGeneration
            if let raw = try? await webView.evaluateJavaScript(js) as? String,
               generation == documentGeneration, !accountGroupDiscovery,
               let data = raw.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                onMessage?(["kind": "debug", "stage": "finish", "title": obj["title"] ?? "", "textLen": obj["textLen"] ?? 0, "host": obj["host"] ?? "", "visibility": obj["visibility"] ?? "", "ws": obj["ws"] ?? 0, "ready": obj["ready"] ?? false])
            }
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard navigation === currentNavigation else { return }
        reportNavigation("fail", failure: MaxNavigationFailure(error))
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard navigation === currentNavigation else { return }
        reportNavigation("fail-provisional", failure: MaxNavigationFailure(error))
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if accountGroupDiscovery {
            // A late mount must join the model's backoff instead of loading.
            didAutoLoad = true
            contentProcessTerminated = true
            if let currentNavigation { terminatedNavigation = currentNavigation }
        }
        currentNavigation = nil
        if accountGroupDiscovery, let onContentProcessTerminated {
            onContentProcessTerminated()
        } else {
            reportNavigation("fail", failure: .processTerminated)
        }
    }
    private func reportNavigation(_ stage: String, failure: MaxNavigationFailure? = nil) {
        guard audioObservation == nil, groupObservation == nil else { return }
        var event: [String: Any] = ["kind": "nav", "stage": stage]
        if let failure { event["category"] = failure.rawValue }
        onMessage?(event)
    }
    private func configureRelay(_ command: String, arguments: [String: Any], account: Bool) async throws {
        guard accountGroupDiscovery == account else { throw CancellationError() }
        guard relayController != nil else { throw RelayError.configuration }
        var arguments = arguments
        arguments["generation"] = documentGeneration
        let accepted = try await view.callAsyncJavaScript(
            """
            const relay = window.familyRelay;
            if (relay?.documentGeneration !== generation) return false;
            return \(command);
            """,
            arguments: arguments, in: nil, contentWorld: .page
        )
        guard accepted as? Bool == true else { throw RelayError.configuration }
    }

    func configure(chat: String, enabled: Bool) async throws {
        try await configureRelay("relay.configure(chat, enabled)", arguments: ["chat": chat, "enabled": enabled],
                                 account: false)
    }

    /// Arms both validated chats on the existing MAX session.
    func configure(chats: [String], enabled: Bool) async throws {
        try await configureRelay("relay.configureChats(chats, enabled)", arguments: ["chats": chats, "enabled": enabled],
                                 account: false)
    }

    nonisolated static func validatedAccountChatID(_ raw: String) -> Bool {
        guard validatedChatID(raw) != nil, let value = Int64(raw) else { return false }
        return value != 0 && (-9_007_199_254_740_991...9_007_199_254_740_991).contains(value)
            && String(value) == raw
    }

    func configureAccount(chats: [String], run: UUID?) async throws {
        try await configureRelay("relay.configureAccount(chats, run)",
                                 arguments: ["chats": chats, "run": run?.uuidString as Any? ?? NSNull()],
                                 account: true)
    }

    /// Positive proof that each route can actually send right now: the page
    /// has committed, the relay is authenticated on the run's socket and every
    /// selected chat is known to it. Any thrown WebKit/JavaScript error is a
    /// negative result, never an assumed success.
    func accountRoutesReady(chats: [String], run: UUID) async -> Bool {
        guard let ready = try? await view.callAsyncJavaScript(
            """
            const relay = window.familyRelay;
            if (!relay || relay.documentGeneration !== generation) return false;
            return relay.accountRoutesReady(chats, run) === true;
            """,
            arguments: ["generation": documentGeneration, "chats": chats, "run": run.uuidString],
            in: nil, contentWorld: .page
        ) as? Bool else { return false }
        return ready
    }

    func sendAccount(chat: String, text: String, run: UUID) async throws {
        let accepted = try await view.callAsyncJavaScript(
            """
            try { return await window.familyRelay.sendAccount(chat, text, run); }
            catch (error) {
              if (error?.accountSendRejected === true) return "rejected";
              throw error;
            }
            """,
            arguments: ["chat": chat, "text": text, "run": run.uuidString],
            in: nil, contentWorld: .page
        )
        if accepted as? String == "rejected" { throw AccountSendError.rejected }
        guard accepted as? Bool == true else { throw RelayError.configuration }
    }

    func resolveAccountMedia(chat: String, message: String, reference: [String: String], run: UUID) async throws -> AccountMAXAttachment {
        let resolved = try await view.callAsyncJavaScript(
            "return await window.familyRelay.resolveAccountMedia(chat, message, reference, run);",
            arguments: ["chat": chat, "message": message, "reference": reference, "run": run.uuidString],
            in: nil, contentWorld: .page
        )
        guard let item = resolved as? [String: Any],
              let kind = (item["kind"] as? String).flatMap(RelayMediaKind.init(rawValue:)),
              let url = item["url"] as? String else { throw BridgeMediaError.downloadFailed }
        let source = RelayMedia(kind: kind, url: url, name: item["name"] as? String, mime: item["mime"] as? String)
        let duration = min(max((item["duration"] as? Int) ?? 0, 0), 86_400)
        return AccountMAXAttachment(source: source, videoNote: item["videoNote"] as? Bool == true, duration: duration)
    }

    enum AccountSendError: Error { case rejected }

    func sendAccountMedia(chat: String, kind: MaxMediaKind, data: Data, text: String,
                          fileName: String, mime: String, duration: Int, run: UUID) async throws {
        let accepted = try await view.callAsyncJavaScript(
            """
            try { return await window.familyRelay.sendAccountMedia(chat, kind, base64, text, fileName, mime, duration, run); }
            catch (error) {
              if (error?.accountSendRejected === true) return "rejected";
              throw error;
            }
            """,
            arguments: ["chat": chat, "kind": kind.rawValue, "base64": data.base64EncodedString(), "text": text,
                        "fileName": fileName, "mime": mime, "duration": duration, "run": run.uuidString],
            in: nil, contentWorld: .page
        )
        if accepted as? String == "rejected" { throw AccountSendError.rejected }
        guard accepted as? Bool == true else { throw RelayError.configuration }
    }

    func armVoiceIDRange() async throws {
        let armed = try await view.callAsyncJavaScript(
            "return window.familyRelay.armVoiceIDRange();",
            arguments: [:], in: nil, contentWorld: .page
        )
        guard armed as? Bool == true else { throw RelayError.configuration }
    }
    func armAudioObservation(chat: String) async throws {
        _ = try await view.callAsyncJavaScript(
            "window.armBridgeAudioObservation(chat);",
            arguments: ["chat": chat], in: nil, contentWorld: .page
        )
    }
    func armGroupObservation() async throws {
        _ = try await view.callAsyncJavaScript(
            "window.armBridgeGroupObservation();",
            arguments: [:], in: nil, contentWorld: .page
        )
    }
    func send(chat: String, text: String) async throws {
        _ = try await view.callAsyncJavaScript("return await window.familyRelay.send(chat, text);", arguments: ["chat": chat, "text": text], in: nil, contentWorld: .page)
    }
    func sendMedia(chat: String, kind: MaxMediaKind, data: Data, text: String, fileName: String, mime: String = "", duration: Int? = nil) async throws {
        let base64 = data.base64EncodedString()
        _ = try await view.callAsyncJavaScript(
            "return await window.familyRelay.sendMedia(chat, kind, base64, text, fileName, mime, duration);",
            arguments: ["chat": chat, "kind": kind.rawValue, "base64": base64, "text": text, "fileName": fileName, "mime": mime, "duration": duration ?? 0],
            in: nil, contentWorld: .page
        )
    }
    private var groupRequest: (id: UUID, result: CheckedContinuation<Any?, Error>, timeout: Task<Void, Never>)?
    var groupDiagnosticsEnabled = false
    private(set) var groupDiagnostic: String?

    func refreshGroups() async throws -> [Group] {
        let result: Any?
        if accountGroupDiscovery {
            try Task.checkCancellation()
            guard groupRequest == nil else { throw RelayError.configuration }
            if groupDiagnosticsEnabled { groupDiagnostic = "MAX opcode=53 outcome=bridgeError" }
            result = try await withCheckedThrowingContinuation { continuation in
                let id = UUID()
                let timeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    guard let self, self.groupRequest?.id == id else { return }
                    if self.groupDiagnosticsEnabled { self.groupDiagnostic = "MAX opcode=53 outcome=timeout" }
                    self.cancelAccountGroupDiscovery(id: id)
                }
                groupRequest = (id, continuation, timeout)
                let script = groupDiagnosticsEnabled ? """
                    let diagnostic;
                    try {
                        const groups = await window.familyRelay.discoverAccountGroups(id, summary => diagnostic = summary);
                        return {groups, diagnostic};
                    } catch (_) {
                        return {diagnostic: diagnostic ?? null};
                    }
                    """ : "return await window.familyRelay.discoverAccountGroups(id);"
                view.callAsyncJavaScript(
                    script,
                    arguments: ["id": id.uuidString], in: nil, in: .page
                ) { [weak self] result in
                    self?.finishAccountGroupDiscovery(id: id, result: result)
                }
            }
        } else {
            result = try await view.callAsyncJavaScript("return await window.familyRelay.refreshGroups();",
                                                       arguments: [:], in: nil, contentWorld: .page)
        }
        let rows: [[String: Any]]?
        if accountGroupDiscovery, groupDiagnosticsEnabled {
            let envelope = result as? [String: Any]
            if let diagnostic = envelope?["diagnostic"] as? [String: Any] {
                groupDiagnostic = Self.safeGroupDiagnostic(diagnostic)
            }
            rows = envelope?["groups"] as? [[String: Any]]
        } else {
            rows = result as? [[String: Any]]
        }
        if accountGroupDiscovery, rows == nil { throw RelayError.configuration }
        return (rows ?? []).compactMap { d in
            guard let id = d["id"] as? String, let title = d["title"] as? String else { return nil }
            return Group(id: id, title: title)
        }
    }

    static func safeGroupDiagnostic(_ raw: [String: Any]) -> String {
        let outcomes = ["complete", "offline", "timeout", "rejected", "invalidPage",
                        "invalidChat", "unknownMembership", "pageLimit"]
        let outcome = outcomes.first(where: { $0 == raw["outcome"] as? String }) ?? "bridgeError"
        let fields = ["pages", "replies", "dialog", "chat", "channel", "other", "duplicates", "groups"]
        let counts = fields.map { key in
            let value = raw[key] as? Int ?? 0
            return "\(key)=\((0...Int(Int32.max)).contains(value) ? value : 0)"
        }
        return "MAX opcode=53 outcome=\(outcome) " + counts.joined(separator: " ")
    }

    private func finishAccountGroupDiscovery(id: UUID, result: Result<Any, Error>) {
        guard let request = groupRequest, request.id == id else { return }
        groupRequest = nil
        request.timeout.cancel()
        switch result {
        case .success(let value): request.result.resume(returning: value)
        case .failure(let error): request.result.resume(throwing: error)
        }
    }

    func cancelAccountGroupDiscovery() {
        if let id = groupRequest?.id { cancelAccountGroupDiscovery(id: id) }
    }

    private func cancelAccountGroupDiscovery(id: UUID) {
        guard groupRequest?.id == id else { return }
        finishAccountGroupDiscovery(id: id, result: .failure(CancellationError()))
        view.callAsyncJavaScript("window.familyRelay?.cancelAccountGroupDiscovery(id);",
                                 arguments: ["id": id.uuidString], in: nil, in: .page,
                                 completionHandler: nil)
    }

    static let script = #"""
(() => {
      if (location.hostname !== 'web.max.ru') return;
      const documentGeneration = typeof bridgeDocumentGeneration === 'undefined' ? null : bridgeDocumentGeneration;
      const emitToHost = x => {
        if (window.chrome && window.chrome.webview && window.chrome.webview.postMessage) {
          window.chrome.webview.postMessage(x);
        } else if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.relay) {
          window.webkit.messageHandlers.relay.postMessage(documentGeneration === null ? x : {...x, documentGeneration});
        }
      };
      const post = x => { try { emitToHost(x); } catch (_) {} };
      // Fixed codes only. Never send URLs, upload tokens, response bodies or
      // filenames here: the host persists these codes in its event journal.
      const mediaStage = code => post({kind:'debug', stage:'media', code:code});
      const Native = window.WebSocket;
      const allowed = h => h === 'oneme.ru' || h === 'max.ru' || h.endsWith('.oneme.ru') || h.endsWith('.max.ru');
      const td = new TextDecoder('utf-8');
      const te = new TextEncoder();

      function decodeMsgpack(bytes) {
        let pos = 0;
        const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
        const need = n => { if (pos + n > bytes.length) throw new Error('msgpack eof'); };
        const readStr = n => { need(n); const s = td.decode(bytes.subarray(pos, pos + n)); pos += n; return s; };
        const readMap = n => {
          const o = {};
          for (let i = 0; i < n; i++) {
            const k = decode();
            o[typeof k === 'string' ? k : String(k)] = decode();
          }
          return o;
        };
        const readArr = n => {
          const a = [];
          for (let i = 0; i < n; i++) a.push(decode());
          return a;
        };
        const readExt = (n, type) => {
          need(n);
          const data = bytes.subarray(pos, pos + n);
          pos += n;
          if (type !== 1) return null;
          const v = decodeMsgpack(data);
          if (typeof v === 'bigint' && v <= 9007199254740991n && v >= -9007199254740991n) return Number(v);
          return v;
        };
        const readUint = n => {
          let v = 0;
          for (let i = 0; i < n; i++) v = v * 256 + bytes[pos++];
          return v;
        };
        function decode() {
          need(1);
          const b = bytes[pos++];
          if (b <= 0x7f) return b;
          if (b >= 0xe0) return b - 0x100;
          if (b >= 0x80 && b <= 0x8f) return readMap(b & 0x0f);
          if (b >= 0x90 && b <= 0x9f) return readArr(b & 0x0f);
          if (b >= 0xa0 && b <= 0xbf) return readStr(b & 0x1f);
          switch (b) {
            case 0xc0: return null;
            case 0xc2: return false;
            case 0xc3: return true;
            case 0xc4: need(1); return readBin(bytes[pos++]);
            case 0xc5: need(2); return readBin((bytes[pos] << 8) | bytes[pos + 1], 2);
            case 0xc6: need(4); return readBin((bytes[pos] * 16777216) + ((bytes[pos + 1] << 16) | (bytes[pos + 2] << 8) | bytes[pos + 3]), 4);
            case 0xc7: need(1); { const n = bytes[pos++]; need(1); return readExt(n, bytes[pos++]); }
            case 0xc8: need(2); { const n = (bytes[pos] << 8) | bytes[pos + 1]; pos += 2; need(1); return readExt(n, bytes[pos++]); }
            case 0xc9: need(4); { const n = (bytes[pos] * 16777216) + ((bytes[pos + 1] << 16) | (bytes[pos + 2] << 8) | bytes[pos + 3]); pos += 4; need(1); return readExt(n, bytes[pos++]); }
            case 0xca: need(4); { const v = view.getFloat32(pos); pos += 4; return v; }
            case 0xcb: need(8); { const v = view.getFloat64(pos); pos += 8; return v; }
            case 0xcc: need(1); return bytes[pos++];
            case 0xcd: need(2); { const v = view.getUint16(pos); pos += 2; return v; }
            case 0xce: need(4); { const v = view.getUint32(pos); pos += 4; return v; }
            case 0xcf: need(8); { const v = view.getBigUint64(pos); pos += 8; return v <= 9007199254740991n ? Number(v) : v; }
            case 0xd0: need(1); { const v = view.getInt8(pos); pos += 1; return v; }
            case 0xd1: need(2); { const v = view.getInt16(pos); pos += 2; return v; }
            case 0xd2: need(4); { const v = view.getInt32(pos); pos += 4; return v; }
            case 0xd3: need(8); { const v = view.getBigInt64(pos); pos += 8; return v <= 9007199254740991n && v >= -9007199254740991n ? Number(v) : v; }
            case 0xd4: need(1); return readExt(1, bytes[pos++]);
            case 0xd5: need(1); return readExt(2, bytes[pos++]);
            case 0xd6: need(1); return readExt(4, bytes[pos++]);
            case 0xd7: need(1); return readExt(8, bytes[pos++]);
            case 0xd8: need(1); return readExt(16, bytes[pos++]);
            case 0xd9: need(1); return readStr(bytes[pos++]);
            case 0xda: need(2); { const n = view.getUint16(pos); pos += 2; return readStr(n); }
            case 0xdb: need(4); { const n = view.getUint32(pos); pos += 4; return readStr(n); }
            case 0xdc: need(2); { const n = view.getUint16(pos); pos += 2; return readArr(n); }
            case 0xdd: need(4); { const n = view.getUint32(pos); pos += 4; return readArr(n); }
            case 0xde: need(2); { const n = view.getUint16(pos); pos += 2; return readMap(n); }
            case 0xdf: need(4); { const n = view.getUint32(pos); pos += 4; return readMap(n); }
            default: throw new Error('msgpack byte 0x' + b.toString(16));
          }
        }
        function readBin(n, width) {
          if (width) pos += width;
          need(n);
          const out = bytes.subarray(pos, pos + n);
          pos += n;
          return out;
        }
        return decode();
      }

      function encodeMsgpack(value) {
        const out = [];
        const byte = n => { out.push(n & 255); };
        const bytes = arr => { for (let i = 0; i < arr.length; i++) out.push(arr[i]); };
        const big = n => {
          const b = new Uint8Array(8);
          const v = new DataView(b.buffer);
          if (n >= 0n) { byte(0xcf); v.setBigUint64(0, n); }
          else { byte(0xd3); v.setBigInt64(0, n); }
          bytes(b);
        };
        const number = n => {
          if (!Number.isFinite(n)) { const b = new Uint8Array(8); new DataView(b.buffer).setFloat64(0, n); byte(0xcb); bytes(b); return; }
          if (!Number.isInteger(n) || !Number.isSafeInteger(n)) { const b = new Uint8Array(8); new DataView(b.buffer).setFloat64(0, n); byte(0xcb); bytes(b); return; }
          if (n >= 0) {
            if (n <= 0x7f) byte(n);
            else if (n <= 0xff) { byte(0xcc); byte(n); }
            else if (n <= 0xffff) { byte(0xcd); byte(n >> 8); byte(n); }
            else if (n <= 0xffffffff) { byte(0xce); byte(n >>> 24); byte(n >>> 16); byte(n >>> 8); byte(n); }
            else big(BigInt(n));
          } else {
            if (n >= -32) byte(n);
            else if (n >= -128) { byte(0xd0); byte(n); }
            else if (n >= -32768) { byte(0xd1); byte(n >> 8); byte(n); }
            else if (n >= -2147483648) { byte(0xd2); byte(n >> 24); byte(n >> 16); byte(n >> 8); byte(n); }
            else big(BigInt(n));
          }
        };
        const string = s => {
          const b = te.encode(s);
          if (b.length <= 31) byte(0xa0 | b.length);
          else if (b.length <= 0xff) { byte(0xd9); byte(b.length); }
          else if (b.length <= 0xffff) { byte(0xda); byte(b.length >> 8); byte(b.length); }
          else { byte(0xdb); byte(b.length >>> 24); byte(b.length >>> 16); byte(b.length >>> 8); byte(b.length); }
          bytes(b);
        };
        const array = a => {
          if (a.length <= 15) byte(0x90 | a.length);
          else if (a.length <= 0xffff) { byte(0xdc); byte(a.length >> 8); byte(a.length); }
          else { byte(0xdd); byte(a.length >>> 24); byte(a.length >>> 16); byte(a.length >>> 8); byte(a.length); }
          for (const v of a) encode(v);
        };
        const map = o => {
          const keys = Object.keys(o).filter(k => o[k] !== undefined);
          if (keys.length <= 15) byte(0x80 | keys.length);
          else if (keys.length <= 0xffff) { byte(0xde); byte(keys.length >> 8); byte(keys.length); }
          else { byte(0xdf); byte(keys.length >>> 24); byte(keys.length >>> 16); byte(keys.length >>> 8); byte(keys.length); }
          for (const k of keys) { string(k); encode(o[k]); }
        };
        const encode = v => {
          if (v === null || v === undefined) { byte(0xc0); return; }
          if (v === true) { byte(0xc3); return; }
          if (v === false) { byte(0xc2); return; }
          if (typeof v === 'bigint') { big(v); return; }
          if (typeof v === 'number') { number(v); return; }
          if (typeof v === 'string') { string(v); return; }
          if (v instanceof Uint8Array) {
            if (v.length <= 0xff) { byte(0xc4); byte(v.length); }
            else if (v.length <= 0xffff) { byte(0xc5); byte(v.length >> 8); byte(v.length); }
            else { byte(0xc6); byte(v.length >>> 24); byte(v.length >>> 16); byte(v.length >>> 8); byte(v.length); }
            bytes(v);
            return;
          }
          if (Array.isArray(v)) { array(v); return; }
          if (typeof v === 'object') { map(v); return; }
          throw new Error('cannot encode ' + typeof v);
        };
        encode(value);
        return Uint8Array.from(out);
      }

      function lz4Decompress(src, maxOut) {
        const dst = new Uint8Array(maxOut);
        let sp = 0, dp = 0;
        while (sp < src.length) {
          const token = src[sp++];
          let lit = token >>> 4;
          if (lit === 15) { let s; do { if (sp >= src.length) throw new Error('lz4'); s = src[sp++]; lit += s; } while (s === 255); }
          if (sp + lit > src.length || dp + lit > dst.length) throw new Error('lz4 lit');
          dst.set(src.subarray(sp, sp + lit), dp);
          sp += lit; dp += lit;
          if (sp >= src.length) break;
          if (sp + 2 > src.length) throw new Error('lz4 offset');
          const off = src[sp++] | (src[sp++] << 8);
          if (off === 0 || off > dp) throw new Error('lz4 offset');
          let len = (token & 15) + 4;
          if ((token & 15) === 15) { let s; do { if (sp >= src.length) throw new Error('lz4'); s = src[sp++]; len += s; } while (s === 255); }
          if (dp + len > dst.length) throw new Error('lz4 match');
          let from = dp - off;
          for (let i = 0; i < len; i++) dst[dp++] = dst[from++];
        }
        return dst.subarray(0, dp);
      }

      const toU8 = data => {
        if (data instanceof Uint8Array) return data;
        if (data instanceof ArrayBuffer) return new Uint8Array(data);
        if (ArrayBuffer.isView(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
        return null;
      };

      function parseFrame(data) {
        const raw = toU8(data);
        if (!raw || raw.length < 10) return null;
        const h = new DataView(raw.buffer, raw.byteOffset, raw.byteLength);
        const f = { ver: raw[0], cmd: raw[1], seq: h.getInt16(2), opcode: h.getInt16(4), comp: raw[6], len: (raw[7] << 16) | (raw[8] << 8) | raw[9], payload: null };
        if (f.len > 0 && 10 + f.len <= raw.length) {
          let body = raw.subarray(10, 10 + f.len);
          try {
            if (f.comp > 0) body = lz4Decompress(body, f.len * f.comp);
            f.payload = decodeMsgpack(body);
          } catch (e) {
            f.error = String(e && e.message ? e.message : e);
          }
        }
        return f;
      }

      function makeFrame(cmd, seq, opcode, payload) {
        const body = payload === undefined ? new Uint8Array(0) : encodeMsgpack(payload);
        const out = new Uint8Array(10 + body.length);
        const h = new DataView(out.buffer);
        out[0] = 10; out[1] = cmd; h.setInt16(2, seq); h.setInt16(4, opcode); out[6] = 0;
        out[7] = (body.length >>> 16) & 255; out[8] = (body.length >>> 8) & 255; out[9] = body.length & 255;
        out.set(body, 10);
        return out;
      }

      if (typeof bridgeStickerDiagnostic !== 'undefined' && bridgeStickerDiagnostic) {
        const deadline = performance.now() + 85000;
        const link = '/c/-81679480342664/AaJC7IwnP0w';
        let attempted = false, done = false, pending = null, resolverSent = false;
        // Host grants once per process, including document reloads. No user-configurable target.
        window.resolveAllowlistedSticker = () => {
          if (resolverSent || done || !pending || performance.now() >= deadline || pending.socket.readyState !== 1) return;
          resolverSent = true;
          Native.prototype.send.call(pending.socket, makeFrame(0, pending.seq, 89, {link}));
          status('RESOLVER_SENT');
        };
        const status = code => post({kind:'sticker-diagnostic-status', code});
        const finish = code => { done = true; pending = null; status(code); };
        const timer = setTimeout(() => { if (!done) finish('EXPIRED'); }, 85000);
        const fields = ['url','mp4Url','videoUrl','firstUrl','previewUrl','lottieUrl',
          'stickerToken','stickerId','width','height','stickerType'];
        const protectedObject = value => value && (
          ['isProtected','protected','noForward','forwardRestricted'].some(k =>
            value[k] !== undefined && value[k] !== false) || value.canBeForwarded === false ||
          value.canBeSaved === false || (value.options?.DISABLE_FORWARD !== undefined &&
            value.options.DISABLE_FORWARD !== false));
        const inspect = async (socket, raw) => {
          if (done || performance.now() >= deadline) return;
          const bytes = toU8(raw);
          if (!bytes || bytes.length < 10 || bytes.length > 1048576 ||
              bytes.length * Math.max(1, bytes[6]) > 8388608) return;
          const frame = parseFrame(bytes);
          if (!frame || frame.error || frame.ver !== 10 || bytes.length !== 10 + frame.len) return;
          if (!attempted && socket.readyState === 1 && frame.cmd === 1 &&
              [19,23].includes(frame.opcode) && socket.handshakes.get(frame.seq) === frame.opcode) {
            attempted = true; // No retry on close, rejection, timeout or another socket.
            let seq = -32760;
            while (socket.handshakes.has(seq)) seq++;
            pending = {socket, seq};
            post({kind:'sticker-diagnostic-ready'});
            return;
          }
          if (!resolverSent || !pending || pending.socket !== socket || frame.seq !== pending.seq || frame.opcode !== 89) return;
          if (frame.cmd !== 1) { if (frame.cmd === 3) finish('RESOLVER_REJECTED'); return; }
          pending = null;
          const payload = frame.payload, chat = payload?.chat, message = payload?.message;
          if (!chat || String(chat.id) !== '-81679480342664' || !message ||
              (message.chatId !== undefined && String(message.chatId) !== '-81679480342664')) {
            finish('TARGET_REJECTED'); return;
          }
          // Opaque link is resolved by 89, never compared with the returned wire ID.
          if (protectedObject(payload) || protectedObject(chat) || protectedObject(message) ||
              protectedObject(payload.post) || message.link?.type === 'FORWARD' || payload.post ||
              (chat.type === 'DIALOG' && chat.contact?.flags !== undefined &&
                (!Number.isSafeInteger(chat.contact.flags) || (chat.contact.flags & 32)))) {
            finish('PROTECTED'); return;
          }
          const attaches = message.attaches || message.attachments;
          const attach = Array.isArray(attaches) && attaches.find(a => a?._type === 'STICKER');
          if (!attach) { finish('NO_STICKER'); return; }
          const shape = {};
          for (const key of fields) {
            if (!Object.hasOwn(attach, key)) continue;
            const value = attach[key];
            shape[key] = {type: value === null ? 'null' : Array.isArray(value) ? 'array' :
              typeof value === 'object' ? 'map' : typeof value};
            if (key === 'stickerType' && ['STATIC','LIVE','LOTTIE'].includes(value)) shape[key].enum = value;
          }
          post({kind:'sticker-diagnostic-shape', fields:shape});
          // Only original animation assets, then url. Never use previews or resolve IDs.
          const asset = ['lottieUrl','mp4Url','videoUrl','url'].map(k => attach[k])
            .find(v => typeof v === 'string' && v.length);
          let url;
          try { url = new URL(asset); } catch (_) { finish('NO_ALLOWED_ASSET'); return; }
          if (url.protocol !== 'https:' || url.username || url.password || url.port || !allowed(url.hostname)) {
            finish('NO_ALLOWED_ASSET'); return;
          }
          const controller = new AbortController();
          const downloadTimer = setTimeout(() => controller.abort(), Math.min(15000, deadline - performance.now()));
          try {
            const response = await fetch(url.href, {method:'GET', credentials:'omit', redirect:'error', signal:controller.signal});
            if (!response.ok || !response.body) { finish('DOWNLOAD_FAILED'); return; }
            const reader = response.body.getReader(), chunks = [];
            let count = 0;
            for (;;) {
              const {done: ended, value} = await reader.read();
              if (done || performance.now() >= deadline) { await reader.cancel(); return; }
              if (ended) break;
              count += value.length;
              if (count > 8388608) { await reader.cancel(); finish('SIZE_LIMIT'); return; }
              chunks.push(value);
            }
            if (!count) { finish('DOWNLOAD_FAILED'); return; }
            let binary = '';
            for (const chunk of chunks) for (const byte of chunk) binary += String.fromCharCode(byte);
            post({kind:'sticker-diagnostic', sample:btoa(binary)});
            finish('CAPTURED');
          } catch (_) { if (!done) finish('DOWNLOAD_FAILED'); }
          finally { clearTimeout(downloadTimer); clearTimeout(timer); }
        };
        window.WebSocket = class extends Native {
          constructor(...args) {
            super(...args);
            let url;
            try { url = new URL(String(args[0])); } catch (_) { return; }
            if (url.protocol !== 'wss:' || !allowed(url.hostname)) return;
            this.diagnosticAllowed = true;
            this.handshakes = new Map();
            this.addEventListener('message', event => {
              if (typeof Blob !== 'undefined' && event.data instanceof Blob) {
                if (event.data.size <= 1048576) event.data.arrayBuffer().then(raw => inspect(this, raw)).catch(() => {});
              } else { inspect(this, event.data).catch(() => { if (!done) finish('RESOLVER_REJECTED'); }); }
            });
            this.addEventListener('close', () => {
              if (pending?.socket === this) finish('DISCONNECTED');
            });
          }
          send(data) {
            const bytes = toU8(data);
            if (done || performance.now() >= deadline || !this.diagnosticAllowed || !bytes ||
                bytes.length < 10 || bytes.length > 1048576 || bytes[6] !== 0) return;
            const frame = parseFrame(bytes);
            if (!frame || frame.error || frame.ver !== 10 || bytes.length !== frame.len + 10 ||
                frame.cmd !== 0 || ![6,19,23].includes(frame.opcode)) return;
            this.handshakes.set(frame.seq, frame.opcode);
            super.send(data);
          }
        };
        return;
      }

      if (typeof bridgeObserveMaxAudio !== 'undefined' && bridgeObserveMaxAudio) {
        const observe = (event, details = {}) => post({kind:'audio-observation', event, ...details});
        const own = (value, key) => value && Object.hasOwn(value, key) ? value[key] : undefined;
        const fieldNames = ['_type', 'audioId', 'duration', 'wave', 'token', 'url'];
        let authenticatedSocket = null, armed = false, done = false, timer;
        let chat = null, deadline = 0;

        const finish = (event, details) => {
          done = true;
          chat = null;
          authenticatedSocket = null;
          clearTimeout(timer);
          observe(event, details);
        };
        window.armBridgeAudioObservation = target => {
          if (done || armed || authenticatedSocket?.readyState !== 1 ||
              typeof target !== 'string' || !/^-?[0-9]{1,32}$/.test(target)) {
            if (!done && !armed) finish('ARM_FAILED');
            return;
          }
          armed = true;
          chat = target;
          deadline = performance.now() + 120000;
          timer = setTimeout(() => finish('EXPIRED'), 120000);
          observe('READY');
        };

        window.WebSocket = class extends Native {
          constructor(...args) {
            super(...args);
            let host;
            try { host = new URL(String(args[0])).hostname; } catch (_) { return; }
            if (!allowed(host)) return;
            this.addEventListener('message', ({data}) => {
              if (done || (authenticatedSocket && authenticatedSocket !== this)) return;
              const eligible = armed && authenticatedSocket === this;
              const inspect = raw => {
                if (done) return;
                const f = parseFrame(raw);
                if (!f || f.error || !f.payload) return;
                if (!authenticatedSocket && this.readyState === 1 &&
                    f.cmd === 1 && (f.opcode === 19 || f.opcode === 23)) {
                  authenticatedSocket = this;
                  observe('SOCKET_READY');
                  return;
                }
                if (!eligible || f.cmd !== 0 || f.opcode !== 128) return;
                if (performance.now() >= deadline) { finish('EXPIRED'); return; }
                const chatID = own(f.payload, 'chatId');
                if (!['string', 'number', 'bigint'].includes(typeof chatID) || String(chatID) !== chat) return;
                const message = own(f.payload, 'message');
                for (const attachmentField of ['attaches', 'attachments']) {
                  const items = own(message, attachmentField);
                  if (!Array.isArray(items)) continue;
                  const audio = items.find(item => own(item, '_type') === 'AUDIO');
                  if (!audio) continue;
                  const fields = {};
                  for (const field of fieldNames) {
                    if (!Object.hasOwn(audio, field)) continue;
                    const value = audio[field];
                    if (value instanceof Uint8Array) fields[field] = {type:'bin', length:value.byteLength};
                    else if (value === null) fields[field] = {type:'null'};
                    else if (Array.isArray(value)) fields[field] = {type:'array'};
                    else fields[field] = {type:typeof value === 'object' ? 'map' : typeof value};
                    if (field === 'duration' && Number.isSafeInteger(value) && value >= 0 && value <= 86400000) {
                      fields[field].duration = value;
                    }
                  }
                  finish('CAPTURED', {attachmentField, fields});
                  return;
                }
              };
              if (typeof Blob !== 'undefined' && data instanceof Blob) {
                data.arrayBuffer().then(inspect).catch(() => {});
              } else {
                inspect(data);
              }
            });
            this.addEventListener('close', () => {
              if (authenticatedSocket === this) finish('DISCONNECTED');
            });
          }
        };
        return;
      }

      const marker = String.fromCharCode(0x2063, 0x200B, 0x2063, 0x200B, 0x2063);
      const state = { chat: '', chats: [], enabled: false, socket: null, sockets: new Set(), seq: -30000, pending: new Map(), wsCount: 0, wsHost: '', loggedIn: false, counts: {}, since: Date.now() - 3000, refresh: null, seen: new Set(), sentIds: new Set(), groupMap: new Map(), contactNames: new Map() };
      const fileUploads = new Map();
      let fileRun = 0;
      const allowedChats = () => Array.isArray(state.chats) && state.chats.length ? state.chats : (state.chat ? [String(state.chat)] : []);
      state.configure = (chat, enabled) => {
        if (chat !== state.chat || enabled !== state.enabled) {
          fileRun += 1;
          for (const upload of fileUploads.values()) upload.cancel();
        }
        state.chat = chat;
        state.chats = [];
        state.enabled = enabled;
        state.since = Date.now() - 3000;
        return true;
      };
      // Opt-in two-route prototype: one MAX session listens to both validated
      // chats; no navigation is forced. An empty list is used only to disable.
      state.configureChats = (chats, enabled) => {
        if (!Array.isArray(chats) || chats.length > 2) return false;
        return configureChatList(chats, enabled);
      };
      const configureChatList = (chats, enabled) => {
        const ids = chats.filter(id => /^-?\d+$/.test(String(id))).map(String);
        if (ids.length !== chats.length) return false;
        const changed = ids.join(',') !== allowedChats().join(',') || enabled !== state.enabled;
        if (changed) {
          fileRun += 1;
          for (const upload of fileUploads.values()) upload.cancel();
        }
        state.chats = ids;
        state.chat = ids[0] || '';
        state.enabled = enabled;
        state.since = Date.now() - 3000;
        return true;
      };
      // The account bridge attaches a run ID to every event and accepts
      // frames only from the authenticated socket for that run.
      let accountRun = null;
      let accountSocket = null;
      const accountGroupDiscovery = typeof bridgeAccountGroupDiscovery !== 'undefined';
      let availableAccountGroups = new Set();
      const accountUploads = new Set();
      const cancelAccountUploads = () => {
        for (const upload of accountUploads) upload.abort();
      };
      const accountActive = (chat, run) => accountRun && accountRun === run && accountSocket === state.socket
        && accountSocket?.readyState === 1 && state.enabled && state.loggedIn && allowedChats().includes(chat);
      // Positive readiness for every configured route. The host withholds
      // startSucceeded until this returns true. It checks the committed page,
      // the run's authenticated socket and every selected group; it sends and
      // reads nothing.
      state.accountRoutesReady = (chats, run) => {
        if (!Array.isArray(chats) || !chats.length || new Set(chats).size !== chats.length) return false;
        if (typeof document !== 'undefined' && document.readyState === 'loading') return false;
        if (accountGroupDiscovery && !chats.every(id => availableAccountGroups.has(id))) return false;
        return chats.every(id => accountActive(id, run));
      };
      const validAccountChatID = id => typeof id === 'string' && id !== '0'
        && String(Number(id)) === id && Number.isSafeInteger(Number(id));
      state.configureAccount = (chats, run) => {
        if (run === null) {
          cancelAccountUploads();
          accountRun = accountSocket = null;
          return state.configureChats([], false);
        }
        if (!Array.isArray(chats) || !chats.length || new Set(chats).size !== chats.length
            || chats.some(id => !validAccountChatID(id))
            || typeof run !== 'string' || !run || !state.loggedIn || state.socket?.readyState !== 1) return false;
        if (accountGroupDiscovery && !chats.every(id => availableAccountGroups.has(id))) return false;
        if (run !== accountRun) cancelAccountUploads();
        if (!configureChatList(chats, true)) return false;
        state.since = Date.now();
        accountRun = run;
        accountSocket = state.socket;
        return true;
      };
      let voiceIDRangeDeadline;
      let voiceIDRangeClaimed = false;
      const voiceIDRangeActive = () => voiceIDRangeDeadline !== undefined && performance.now() < voiceIDRangeDeadline;
      state.armVoiceIDRange = () => {
        if (voiceIDRangeDeadline !== undefined || !state.enabled || !state.loggedIn) return false;
        voiceIDRangeDeadline = performance.now() + 120000;
        mediaStage('voiceIDRangeArmed');
        return true;
      };
      state.documentGeneration = documentGeneration;
      window.familyRelay = state;
      post({kind:'debug', stage:'start', host: location.hostname});

      const nextSeq = () => {
        for (let i = 0; i < 30000; i++) {
          state.seq += 1;
          if (state.seq >= 0) state.seq = -30000;
          if (!state.pending.has(state.seq)) return state.seq;
        }
        return -1;
      };

      const groupsOf = chats => {
        const list = Array.isArray(chats) ? chats : Object.values(chats || {});
        const seen = new Set();
        const out = [];
        for (const c of list) {
          if (!c || c.type !== 'CHAT' || c.status === 'REMOVED') continue;
          const id = String(c.id);
          if (seen.has(id)) continue;
          seen.add(id);
          out.push({id, title: String(c.title || c.name || id)});
        }
        return out;
      };

      const asString = value => {
        if (value === null || value === undefined) return '';
        if (typeof value === 'string') return value;
        if (typeof value === 'bigint' || typeof value === 'number' || typeof value === 'boolean') return String(value);
        return '';
      };
      const bigintOrNull = value => {
        if (typeof value === 'bigint') return value;
        if (typeof value === 'number' && Number.isFinite(value)) return BigInt(Math.trunc(value));
        const text = asString(value);
        return /^-?\d+$/.test(text) ? BigInt(text) : null;
      };
      const nameFromNames = names => {
        if (!Array.isArray(names)) return '';
        const textOf = n => {
          const direct = asString(n && (n.name || n.displayName));
          if (direct) return direct;
          if (!n) return '';
          return [asString(n.firstName), asString(n.lastName)].filter(Boolean).join(' ').trim();
        };
        for (const type of ['CUSTOM', 'ONEME']) {
          const found = names.find(n => n && asString(n.type) === type && textOf(n));
          if (found) return textOf(found);
        }
        for (const n of names) { const text = textOf(n); if (text) return text; }
        return '';
      };
      const rememberContacts = payload => {
        if (!payload || typeof payload !== 'object') return;
        const add = contact => {
          if (!contact || typeof contact !== 'object') return;
          const id = asString(contact.id ?? contact.userId ?? contact.contactId);
          const name = nameFromNames(contact.names) || asString(contact.name || contact.displayName)
            || [asString(contact.firstName), asString(contact.lastName)].filter(Boolean).join(' ').trim();
          if (id && name && !state.contactNames.has(id)) state.contactNames.set(id, name);
        };
        if (Array.isArray(payload.contacts)) payload.contacts.forEach(add);
        if (payload.profile && payload.profile.contact) add(payload.profile.contact);
        if (Array.isArray(payload.users)) payload.users.forEach(add);
        if (Array.isArray(payload.profiles)) payload.profiles.forEach(add);
        for (const chat of (Array.isArray(payload.chats) ? payload.chats : [])) {
          for (const list of [chat.participants, chat.members, chat.users]) {
            if (!Array.isArray(list)) continue;
            for (const item of list) add(item && typeof item === 'object' ? (item.contact || item.user || item) : null);
          }
        }
      };
      const contactIdsFromChats = chats => {
        const ids = new Set();
        for (const chat of (Array.isArray(chats) ? chats : [])) {
          if (chat && chat.participants && typeof chat.participants === 'object' && !Array.isArray(chat.participants)) {
            for (const key of Object.keys(chat.participants)) if (/^-?\d+$/.test(key)) ids.add(key);
          }
          if (Array.isArray(chat.participants)) for (const item of chat.participants) {
            const id = asString(item && (item.id ?? item.userId ?? item.contactId));
            if (id) ids.add(id);
          }
        }
        return ids;
      };
      const fetchContacts = async ids => {
        const unknown = Array.from(ids || []).filter(id => !state.contactNames.has(String(id)));
        if (!unknown.length) return;
        try {
          const payload = await request(32, {contactIds: unknown.map(bigintOrNull), contactType: 'USER', chatId: bigintOrNull(state.chat)}, 'contacts', 2000);
          rememberContacts(payload);
        } catch (_) {}
      };
      const senderName = message => {
        if (!message) return 'Участник MAX';
        const sender = message.sender;
        if (sender && typeof sender === 'object') {
          const direct = asString(sender.name || sender.displayName || sender.title || sender.firstName)
            || [asString(sender.firstName), asString(sender.lastName)].filter(Boolean).join(' ').trim();
          if (direct) return direct;
          const id = asString(sender.id ?? sender.userId ?? sender.contactId);
          return (id && state.contactNames.get(id)) || 'Участник MAX';
        }
        const direct = asString(message.senderName || message.userName || message.authorName);
        const id = asString(sender);
        return direct || (id && state.contactNames.get(id)) || 'Участник MAX';
      };
      const urlOf = value => {
        if (typeof value === 'string') return /^https?:\/\//i.test(value) ? value : '';
        if (value && typeof value === 'object') {
          for (const key of ['original', 'url', 'href', 'baseUrl']) {
            const found = urlOf(value[key]);
            if (found) return found;
          }
        }
        return '';
      };
      const mimeOf = value => {
        const text = asString(value);
        const path = text.split('?')[0].split('#')[0];
        const dot = path.lastIndexOf('.');
        const ext = dot >= 0 ? path.slice(dot + 1).toLowerCase() : '';
        return {
          gif: 'image/gif', jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png',
          webp: 'image/webp', heic: 'image/heic', heif: 'image/heif',
          mp4: 'video/mp4', m4v: 'video/x-m4v', mov: 'video/quicktime',
          webm: 'video/webm', mkv: 'video/x-matroska',
          pdf: 'application/pdf', zip: 'application/zip', txt: 'text/plain',
          json: 'application/json'
        }[ext] || '';
      };
      const mediaFromAttach = (attach, message, chat) => {
        if (!attach || typeof attach !== 'object') return null;
        const type = asString(attach._type);
        const gifHint = attach.isGif === true || attach.isGIF === true || attach.gif === true || attach.animated === true;
        // Public MAX protocol documents describe AUDIO attaches, but this relay
        // has no verified web-client URL resolution or native voice semantics.
        // Report the unsupported attach in diagnostics instead of dropping it
        // silently; do not guess an opcode, type or mapping.
        if (type === 'AUDIO') {
          post({kind:'debug', stage:'media', error:'AUDIO attach not relayed (unsupported)'});
          return null;
        }
        if (type === 'PHOTO') {
          const url = urlOf(attach.baseUrl || attach.url || attach.previewUrl);
          return url ? {kind: 'photo', url: url} : null;
        }
        if (type === 'VIDEO') {
          const token = asString(attach.token);
          const videoId = bigintOrNull(attach.videoId ?? attach.id);
          if (!token || videoId === null) return null;
          const name = asString(attach.name || attach.fileName || attach.filename);
          let mime = asString(attach.mimeType || attach.mime_type || attach.mime);
          if (!mime && gifHint) mime = 'image/gif';
          const item = {kind: 'video', videoId: videoId.toString(), token: token,
            chatId: asString(chat), messageId: asString(message && message.id)};
          if (name) item.name = name;
          if (mime) item.mime = mime;
          if (attach.videoType === 1) item.videoNote = '1';
          if (typeof attach.duration === 'number' && Number.isFinite(attach.duration)) {
            item.duration = String(Math.max(0, Math.round(attach.duration / 1000)));
          }
          return item;
        }
        if (type === 'FILE') {
          const url = urlOf(attach.url || attach.baseUrl || attach.previewUrl);
          const name = asString(attach.name || attach.fileName || attach.filename);
          let mime = asString(attach.mimeType || attach.mime_type || attach.mime);
          if (!mime && gifHint) mime = 'image/gif';
          if (url) {
            const item = {kind: 'file', url: url, name: name};
            if (mime) item.mime = mime;
            return item;
          }
          const fileId = bigintOrNull(attach.fileId ?? attach.id);
          if (fileId !== null) {
            const item = {kind: 'file', fileId: fileId.toString(), chatId: asString(chat), messageId: asString(message && message.id), name: name};
            if (mime) item.mime = mime;
            return item;
          }
          return null;
        }
        return null;
      };
      const resolveMedia = async (items, chat, messageId, socket = null) => {
        const out = [];
        for (const item of items) {
          if (item.kind === 'photo') { out.push({kind: 'photo', url: item.url}); continue; }
          if (item.kind === 'file' && item.url) {
            const media = {kind: 'file', url: item.url, name: item.name};
            if (item.mime) media.mime = item.mime;
            out.push(media);
            continue;
          }
          try {
            if (item.kind === 'video') {
              const payload = await request(83, {
                videoId: bigintOrNull(item.videoId),
                token: item.token,
                chatId: bigintOrNull(item.chatId || chat),
                postId: 0n,
                messageId: bigintOrNull(item.messageId || messageId)
              }, undefined, undefined, socket);
              const url = urlOf(payload && (payload.MP4_720 || payload.MP4_480 || payload.MP4_360 || payload.MP4_240 || payload.MP4_144 || (!socket && (payload.DASH || payload.HLS || payload.EXTERNAL))));
              if (url) {
                const media = {kind: 'video', url: url};
                if (item.name) media.name = item.name;
                if (item.mime) media.mime = item.mime;
                if (socket) {
                  media.videoNote = item.videoNote === '1';
                  media.duration = Number(item.duration) || 0;
                }
                out.push(media);
              }
              else post({kind:'debug', stage:'media', error:'video url missing'});
            } else if (item.kind === 'file') {
              const payload = await request(88, {
                fileId: bigintOrNull(item.fileId),
                chatId: bigintOrNull(item.chatId || chat),
                messageId: bigintOrNull(item.messageId || messageId),
                itemType: 'REGULAR'
              }, undefined, undefined, socket);
              const url = urlOf(payload && payload.url);
              if (url) {
                const media = {kind: 'file', url: url, name: item.name};
                if (item.mime) media.mime = item.mime;
                out.push(media);
              }
              else post({kind:'debug', stage:'media', error:'file url missing'});
            }
          } catch (_) {
            post({kind:'debug', stage:'media', error:'media url failed'});
          }
        }
        return out;
      };

      state.resolveAccountMedia = async (chat, messageId, item, run) => {
        if (!accountActive(chat, run)) throw new Error('offline');
        const result = await resolveMedia([item], chat, messageId, accountSocket);
        if (!accountActive(chat, run) || result.length !== 1) throw new Error('media unavailable');
        return result[0];
      };

      const wire = (f, type) => {
        const key = f.opcode + ':' + f.cmd;
        state.counts[key] = (state.counts[key] || 0) + 1;
        state.lastFrame = key;
        if (f.opcode === 128) return;
        post({kind:'debug', stage:'frame', opcode:f.opcode, cmd:f.cmd, seq:f.seq, len:f.len, comp:f.comp, type:type || '', error:f.error || '', groups: groupsOf(f.payload && f.payload.chats).length});
      };

      // Exact identifiers from the MAX client's protocol error handlers.
      // Never export an unrecognized value, even if it looks like an identifier.
      const voiceSendErrors = new Set([
        'error.user.restricted.send',
        'chat.send.msg.no.permission.because.forwardNotAllowed',
        'comments.channel.send.msg.no.permission.because.blocked',
        'service.unavailable'
      ]);
      const settle = (f, ws) => {
        const pending = state.pending.get(f.seq);
        if (!pending || pending.opcode !== f.opcode || (f.cmd !== 1 && f.cmd !== 3)) return false;
        if (pending.boundSocket && pending.boundSocket !== ws) return false;
        clearTimeout(pending.timer);
        state.pending.delete(f.seq);
        if (f.cmd === 3 || (f.payload && f.payload.error)
            || (f.opcode === 64 && f.payload && (f.payload.error_code !== undefined || f.payload.errorCode !== undefined))) {
          // Keep the rejection reason out of the journal. Only a coarse,
          // fixed category may cross postMessage; never the raw value.
          const err = new Error('rejected');
          // Only a correlated opcode-64 error confirms this send was rejected.
          err.accountSendRejected = f.opcode === 64;
          const p = f.payload || {};
          err.safeCategory = (p.error_code !== undefined || p.errorCode !== undefined)
            ? 'WithCode' : (typeof p.error === 'string' ? 'WithError' : 'NoDetail');
          if (pending.kind === 'send-voice') {
            err.voiceStage = f.cmd !== 3 ? 'voiceSendAckWithError'
              : voiceSendErrors.has(p.error) ? 'voiceSend.' + p.error : 'voiceSendUnknownError';
          }
          if (pending.kind === 'send-media') {
            err.mediaStage = f.cmd !== 3 ? 'mediaSendAckWithError'
              : voiceSendErrors.has(p.error) ? 'mediaSend.' + p.error : 'mediaSendUnknownError';
          }
          pending.reject(err);
        } else pending.resolve(f.payload || {});
        return true;
      };

      const request = (opcode, payload, kind, timeoutMs, boundSocket = null) => new Promise((resolve, reject) => {
        const socket = boundSocket || state.socket;
        if (!socket || socket !== state.socket || socket.readyState !== 1) return reject(new Error('offline'));
        const seq = nextSeq();
        const timer = setTimeout(() => { state.pending.delete(seq); reject(new Error('timeout')); }, timeoutMs || 15000);
        state.pending.set(seq, {resolve, reject, timer, kind, opcode, boundSocket});
        try { socket.send(makeFrame(0, seq, opcode, payload)); }
        catch (_) { clearTimeout(timer); state.pending.delete(seq); reject(new Error('offline')); }
      });

      let groupSession = 0;
      let lastAccountLogin;
      let groupDiscovery = null;
      state.cancelAccountGroupDiscovery = id => {
        if (!groupDiscovery || (id && groupDiscovery.id !== id)) return;
        groupDiscovery = null;
        for (const [seq, pending] of state.pending) {
          if (pending.kind !== 'account-groups') continue;
          state.pending.delete(seq);
          clearTimeout(pending.timer);
          pending.reject(new Error('offline'));
        }
      };
      state.discoverAccountGroups = (id, report) => {
        if (!state.loggedIn || state.socket?.readyState !== 1) {
          report?.({outcome:'offline'});
          throw new Error('offline');
        }
        if (groupDiscovery?.id === id) return groupDiscovery.promise;
        state.cancelAccountGroupDiscovery();
        availableAccountGroups.clear();
        const socket = state.socket;
        const flight = {id};
        groupDiscovery = flight;
        const diagnostic = report ? {
          outcome:'bridgeError', pages:0, replies:0, dialog:0, chat:0, channel:0, other:0, duplicates:0, groups:0
        } : null;
        // The web client's GET_CHATS loader follows the response marker to
        // zero. The login snapshot and GET_CHATS_BULK are not list completion.
        flight.promise = (async () => {
          const groups = new Map();
          let marker = Date.now();
          const deadline = marker + 15000;
          for (let page = 0; page < 32; page++) {
            const remaining = deadline - Date.now();
            if (remaining <= 0) throw new Error('timeout');
            if (diagnostic) diagnostic.pages++;
            const p = await request(53, {marker, count:100}, 'account-groups', remaining, socket);
            if (diagnostic) {
              diagnostic.replies++;
              if (Array.isArray(p.chats)) {
                for (const chat of p.chats) {
                  switch (chat?.type) {
                    case 'DIALOG': diagnostic.dialog++; break;
                    case 'CHAT': diagnostic.chat++; break;
                    case 'CHANNEL': diagnostic.channel++; break;
                    default: diagnostic.other++;
                  }
                }
              }
            }
            if (groupDiscovery !== flight || socket !== state.socket ||
                socket.readyState !== 1 || !state.loggedIn) throw new Error('offline');
            if (!Array.isArray(p.chats) || !Number.isSafeInteger(p.marker) ||
                p.marker < 0 || p.marker >= marker) throw new Error('invalid groups');

            for (const chat of p.chats) {
              if (!chat || !['DIALOG', 'CHAT', 'CHANNEL'].includes(chat.type)) throw new Error('invalid chat');
              if (chat.type !== 'CHAT') continue;
              const id = asString(chat.id);
              if (!validAccountChatID(id)) throw new Error('invalid chat');
              const member = chat.status === 'ACTIVE' || chat.status === 'ARCHIVED';
              if (!member && !['LEFT', 'REMOVED', 'CLOSED', 'HIDDEN', 'BLOCKED'].includes(chat.status)) {
                throw new Error('unknown membership');
              }
              if (!groups.has(id)) groups.set(id, member ? {id, title:String(chat.title || chat.name || id)} : null);
              else if (diagnostic) diagnostic.duplicates++;
            }

            marker = p.marker;
            if (marker === 0) {
              const list = Array.from(groups.values()).filter(Boolean);
              availableAccountGroups = new Set(list.map(g => g.id));
              if (diagnostic) {
                diagnostic.outcome = 'complete';
                diagnostic.groups = list.length;
              }
              return list;
            }
          }
          throw new Error('incomplete groups');
        })();
        if (diagnostic) {
          flight.promise = flight.promise.catch(error => {
            const outcomes = new Map([
              ['offline', 'offline'], ['timeout', 'timeout'], ['rejected', 'rejected'],
              ['invalid groups', 'invalidPage'], ['invalid chat', 'invalidChat'],
              ['unknown membership', 'unknownMembership'], ['incomplete groups', 'pageLimit']
            ]);
            diagnostic.outcome = outcomes.get(error?.message) || 'bridgeError';
            throw error;
          });
        }
        flight.promise = flight.promise.finally(() => {
          if (groupDiscovery === flight) groupDiscovery = null;
          if (diagnostic) report(diagnostic);
        });
        return flight.promise;
      };

      const applyGroups = (chats, kind) => {
        for (const g of groupsOf(chats)) state.groupMap.set(g.id, g.title);
        const all = Array.from(state.groupMap, ([id, title]) => ({id, title}));
        if (all.length) post({kind: kind, groups: all});
        return all;
      };

      state.refreshGroups = () => {
        if (state.refresh) return state.refresh;
        state.refresh = request(53, {marker: Date.now(), count: 100}, 'groups')
          .then(p => applyGroups(p.chats, 'groups'))
          .finally(() => { state.refresh = null; });
        return state.refresh;
      };

      const recordSent = (chat, payload) => {
        const id = payload && payload.message && payload.message.id;
        if (id !== undefined && id !== null) {
          state.sentIds.add(String(chat) + ':' + String(id));
          if (state.sentIds.size > 5000) state.sentIds.clear();
        }
        return true;
      };
      const bytesFromBase64 = value => {
        const binary = atob(value);
        const out = new Uint8Array(binary.length);
        for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
        return out;
      };
      const uploadResult = async response => {
        const text = await response.text();
        if (response.status !== 200 && response.status !== 201) throw new Error('upload ' + response.status);
        try { return JSON.parse(text || '{}') || {}; } catch (_) { return {}; }
      };

      const lastUploadedByte = headers => {
        const parseByte = value => {
          if (!value || !value.trim()) return undefined;
          const byte = Number(value);
          return Number.isSafeInteger(byte) && byte >= 0 ? byte : undefined;
        };
        const last = parseByte(headers.get('X-Last-Known-Byte'));
        if (last !== undefined) return last;
        for (const range of (headers.get('Range') || '').split(',')) {
          const [first, end] = range.split('/')[0].split('-');
          const last = parseByte(end);
          if (parseByte(first) === 0 && last !== undefined) return last;
        }
      };

      const fileIDOf = value => typeof value === 'number' && !Number.isSafeInteger(value)
        ? null : bigintOrNull(value);

      const uploadFile = async (socket, fileId, url, headers, bytes, runSignal = null, mediaKind = 'file') => {
        if (runSignal?.aborted || socket !== state.socket || socket?.readyState !== 1) throw new Error('offline');
        const stage = suffix => mediaKind + suffix;
        fileId = mediaKind + ':' + fileId;
        if (fileUploads.has(fileId)) throw new Error('file upload already pending');
        const controller = new AbortController();
        let timer, cancel;
        const deadline = new Promise((_, reject) => {
          cancel = () => reject(new Error('offline'));
          timer = setTimeout(() => reject(new Error(stage('ProcessingTimeout'))), 60000);
        });
        runSignal?.addEventListener('abort', cancel, {once: true});
        // A completion push may arrive while fetch is still reading the POST.
        const processing = new Promise((resolve, reject) => {
          fileUploads.set(fileId, {socket, cancel, finish: reason => reason ? reject(new Error(reason)) : resolve()});
        });
        const postFile = async () => {
          const response = await fetch(url, {method: 'POST', headers, body: bytes, signal: controller.signal});
          if (controller.signal.aborted) return;
          const {status} = response;
          const last = lastUploadedByte(response.headers);
          if ((status === 416 && last !== undefined) ||
              ((status === 200 || status === 201) && (last === undefined ? status === 201 : last < bytes.length - 1))) {
            throw new Error(stage('PostIncomplete'));
          }
          const result = await uploadResult(response);
          if (controller.signal.aborted) return;
          if (Object.hasOwn(result, 'error_code')) throw new Error(stage('PostRejected'));
          mediaStage('uploaded');
        };
        try {
          await Promise.race([Promise.all([postFile(), processing]), deadline]);
          mediaStage(stage('ProcessingConfirmed'));
        } catch (error) {
          mediaStage('uploadFailed');
          if (error?.message === stage('PostIncomplete')) mediaStage(stage('PostIncomplete'));
          if (error?.message === stage('PostRejected')) mediaStage(stage('PostRejected'));
          if (error?.message === stage('ProcessingRejected')) mediaStage(stage('ProcessingRejected'));
          if (error?.message === stage('ProcessingTimeout')) mediaStage(stage('ProcessingTimeout'));
          throw new Error(mediaKind + ' upload failed');
        } finally {
          clearTimeout(timer);
          fileUploads.delete(fileId);
          runSignal?.removeEventListener('abort', cancel);
          controller.abort();
        }
      };

      const confirmVoiceUpload = async (response, size) => {
        const {status} = response;
        if (status === 200 || status === 201 || status === 416) {
          const last = lastUploadedByte(response.headers);
          const incomplete = status === 416 ? last !== undefined
            : last === undefined ? status === 201 : last < size - 1;
          if (incomplete) {
            mediaStage('uploadFailed');
            mediaStage('voiceUploadIncomplete');
            throw new Error('voice upload incomplete');
          }
        }
        if (status !== 200 && status !== 201) mediaStage('uploadFailed');
        const result = await uploadResult(response);
        if (Object.hasOwn(result, 'error_code')) {
          mediaStage('uploadFailed');
          mediaStage('voiceUploadRejected');
          throw new Error('voice upload rejected');
        }
      };

      state.send = (chat, text) => {
        if (!state.enabled || !state.loggedIn || !allowedChats().includes(String(chat))) return Promise.reject(new Error('offline'));
        const id = Number(chat);
        if (!Number.isSafeInteger(id)) return Promise.reject(new Error('chat'));
        return request(64, {
          chatId: id,
          message: {text: text, cid: Date.now() * 1000 + Math.floor(Math.random() * 1000), elements: [], attaches: []},
          notify: true
        }, 'send').then(payload => recordSent(chat, payload));
      };

      state.sendAccount = async (chat, text, run) => {
        if (!accountActive(chat, run)) throw new Error('offline');
        const payload = await request(64, {
          chatId: Number(chat),
          message: {text: text + marker, cid: Date.now() * 1000 + Math.floor(Math.random() * 1000), elements: [], attaches: []},
          notify: true
        }, 'send', 15000, accountSocket);
        return recordSent(chat, payload);
      };

      state.sendMedia = async (chat, kind, base64, text, fileName, mime, durationSeconds, run = null, signal = null) => {
        if (!state.enabled || !state.loggedIn || !allowedChats().includes(String(chat))) throw new Error('offline');
        const socket = run ? accountSocket : null;
        const validateRun = () => {
          if (run && (!accountActive(chat, run) || signal.aborted)) throw new Error('offline');
        };
        validateRun();
        const mediaRequest = (opcode, payload, label, timeout, boundSocket) => {
          validateRun();
          return request(opcode, payload, label, timeout, socket || boundSocket);
        };
        const upload = (url, options) => {
          validateRun();
          return fetch(url, run ? {...options, signal} : options);
        };
        const id = Number(chat);
        if (!Number.isSafeInteger(id)) throw new Error('chat');
        const diagnoseVoice = kind === 'voice' && !voiceIDRangeClaimed && voiceIDRangeActive();
        if (diagnoseVoice) voiceIDRangeClaimed = true;
        const fileSocket = ['file', 'video'].includes(kind) ? (socket || state.socket) : null;
        const currentFileRun = fileRun;
        const bytes = bytesFromBase64(base64);
        const type = asString(mime) || mimeOf(fileName);
        // Telegram reports seconds; MAX's VIDEO attach duration is milliseconds.
        const durationMs = Math.max(0, Math.round((Number(durationSeconds) || 0) * 1000));
        let attach;
        if (kind === 'photo') {
          const ack = await mediaRequest(80, {count: 1}, 'upload-url');
          if (!ack || !ack.url) throw new Error('upload url');
          mediaStage('uploadRegistered');
          const form = new FormData();
          form.append('file', new Blob([bytes], {type: type || 'image/jpeg'}), fileName || 'photo.jpg');
          const response = await upload(ack.url, {method: 'POST', body: form});
          if (response.status !== 200 && response.status !== 201) mediaStage('uploadFailed');
          const uploaded = await uploadResult(response);
          mediaStage('uploaded');
          const photos = uploaded.photos;
          const token = Array.isArray(photos) ? (photos[0] && photos[0].token)
            : (photos && typeof photos === 'object' ? (Object.values(photos)[0] || {}).token : '');
          if (!token) throw new Error('photo token');
          attach = {_type: 'PHOTO', photoToken: String(token)};
        } else if (kind === 'video') {
          const ack = await mediaRequest(82, {count: 1}, 'upload-url');
          const info = ack && Array.isArray(ack.info) ? ack.info[0] : null;
          const videoId = info ? fileIDOf(info.videoId) : null;
          if (!info || !info.url || !info.token || videoId === null) throw new Error('upload info');
          mediaStage('uploadRegistered');
          const headers = {
            'Content-Type': type || 'video/mp4',
            'Content-Disposition': 'attachment; filename=' + encodeURIComponent(fileName || 'video.mp4'),
            'Content-Range': 'bytes 0-' + (bytes.length - 1) + '/' + bytes.length
          };
          // Official tH uploader waits for opcode 136 before serializing TM.
          // Register the waiter before POST so an early processing push is retained.
          await uploadFile(fileSocket, videoId, info.url, headers, bytes, signal, 'video');
          validateRun();
          if (currentFileRun !== fileRun || fileSocket !== state.socket) throw new Error('offline');
          attach = {_type: 'VIDEO', videoId: videoId, token: String(info.token)};
        } else if (kind === 'videoNote') {
          // Experimental native MAX circle ("видеосообщение"). The official
          // web client registers a video-message upload (opcode 82, type 1)
          // with the direct uploader, POSTs raw bytes as octet-stream without
          // Content-Range, and requires a non-empty base64 thumbhash. On any
          // direct failure it retries through the processing uploader with a
          // fresh opcode-82 registration and a resumable POST. We mirror that
          // fallback; a failed circle never silently downgrades to VIDEO.
          const registerVideo = uploaderType => mediaRequest(82, {count: 1, type: 1, uploaderType: uploaderType}, 'upload-url');
          const readVideoInfo = ack => {
            const info = ack && Array.isArray(ack.info) ? ack.info[0] : null;
            const videoId = info ? bigintOrNull(info.videoId) : null;
            if (!info || !info.url || !info.token || videoId === null) throw new Error('upload info');
            return {info: info, videoId: videoId};
          };
          const direct = readVideoInfo(await registerVideo(1));
          mediaStage('uploadRegistered');
          let directThumbhash = null;
          try {
            const response = await upload(direct.info.url, {method: 'POST', headers: {
              'Content-Type': 'application/octet-stream',
              'Content-Disposition': 'attachment; filename=' + encodeURIComponent(fileName || 'video_note.mp4')
            }, body: bytes});
            const uploaded = await uploadResult(response);
            if (uploaded && uploaded.thumbhash) directThumbhash = bytesFromBase64(uploaded.thumbhash);
          } catch (_) {
            directThumbhash = null;
          }
          if (directThumbhash && directThumbhash.length > 0) {
            mediaStage('uploaded');
            // The official EM serializer always emits duration + wave on a
            // videoType:1 VIDEO attach. wave is a msgpack BIN; an empty array
            // is the official default and invents no waveform data.
            attach = {_type: 'VIDEO', videoId: direct.videoId, token: String(direct.info.token), videoType: 1,
                      duration: durationMs, wave: new Uint8Array(0), thumbhash: directThumbhash};
          } else {
            mediaStage('uploadFailed');
            mediaStage('processingFallback');
            const processing = readVideoInfo(await registerVideo(0));
            mediaStage('uploadRegistered');
            const response = await upload(processing.info.url, {method: 'POST', headers: {
              'Content-Type': type || 'video/mp4',
              'Content-Disposition': 'attachment; filename=' + encodeURIComponent(fileName || 'video_note.mp4'),
              'Content-Range': 'bytes 0-' + (bytes.length - 1) + '/' + bytes.length
            }, body: bytes});
            await uploadResult(response);
            mediaStage('uploaded');
            // The processing server produces the thumbhash later. Keep the
            // duration + wave fields the official serializer always sends.
            attach = {_type: 'VIDEO', videoId: processing.videoId, token: String(processing.info.token), videoType: 1,
                      duration: durationMs, wave: new Uint8Array(0)};
          }
        } else if (kind === 'voice') {
          // MAX's .ogg route uses the raw uploader and waits for confirmed
          // completion before serializing the registration's ID and token.
          const ack = await mediaRequest(82, {count: 1, type: 2, uploaderType: 1}, 'upload-url', undefined, diagnoseVoice ? state.socket : null);
          const info = ack && Array.isArray(ack.info) ? ack.info[0] : null;
          const audioId = info ? bigintOrNull(info.videoId) : null;
          // The decoder retains wide integers as bigint. Skip values that
          // already arrived as imprecise Numbers instead of rounding them.
          if (diagnoseVoice && voiceIDRangeActive() && audioId !== null &&
              (typeof info.videoId !== 'number' || Number.isSafeInteger(info.videoId))) {
            mediaStage(audioId > BigInt(Number.MAX_SAFE_INTEGER)
              ? 'voiceIDRangeAboveSafeMax' : 'voiceIDRangeAtOrBelowSafeMax');
          }
          if (!info || !info.url || !info.token || audioId === null) throw new Error('upload info');
          mediaStage('uploadRegistered');
          const response = await upload(info.url, {method: 'POST', headers: {
            'Content-Type': 'application/octet-stream',
            'Content-Disposition': 'attachment; filename=' + encodeURIComponent(fileName || 'voice.ogg'),
            'Content-Range': 'bytes 0-' + (bytes.length - 1) + '/' + bytes.length
          }, body: bytes});
          await confirmVoiceUpload(response, bytes.length);
          mediaStage('uploaded');
          attach = {_type: 'AUDIO', audioId: audioId, duration: durationMs, wave: new Uint8Array(0), token: String(info.token)};
        } else if (kind === 'file') {
          const ack = await mediaRequest(87, {count: 1, length: bytes.length}, 'upload-url', undefined, fileSocket);
          if (currentFileRun !== fileRun || fileSocket !== state.socket || fileSocket?.readyState !== 1) throw new Error('offline');
          const info = ack && Array.isArray(ack.info) ? ack.info[0] : null;
          const fileId = fileIDOf(info?.fileId);
          if (!info?.url || !fileId) throw new Error('upload info');
          mediaStage('uploadRegistered');
          const headers = {
            'Content-Type': type || 'application/octet-stream',
            'Content-Disposition': 'attachment; filename=' + encodeURIComponent(fileName || 'file'),
            'Content-Range': 'bytes 0-' + (bytes.length - 1) + '/' + bytes.length
          };
          validateRun();
          await uploadFile(fileSocket, fileId, info.url, headers, bytes, signal);
          if (currentFileRun !== fileRun || fileSocket !== state.socket || !state.enabled || !state.loggedIn) throw new Error('offline');
          // Fresh FILE attachments reference the processed upload by ID.
          // The upload's Content-Disposition already supplies the filename.
          attach = {_type: 'FILE', fileId: fileId};
        } else {
          throw new Error('media kind');
        }
        mediaStage('attachBuilt');
        return mediaRequest(64, {
          chatId: id,
          message: {text: run ? text + marker : text, cid: Date.now() * 1000 + Math.floor(Math.random() * 1000), elements: [], attaches: [attach]},
          notify: true
        }, kind === 'voice' ? 'send-voice' : 'send-media', undefined, diagnoseVoice ? state.socket : fileSocket)
          .then(result => {
            if (diagnoseVoice && voiceIDRangeActive()) mediaStage('voiceIDRangeSendAccepted');
            if (run && (result?.message?.id === undefined || result?.message?.id === null)) throw new Error('unconfirmed');
            mediaStage('sendAccepted');
            return recordSent(chat, result);
          })
          .catch(error => {
            const reason = error && typeof error.message === 'string' ? error.message : '';
            if (diagnoseVoice && voiceIDRangeActive()) {
              mediaStage(reason === 'timeout' ? 'voiceIDRangeSendTimeout'
                : reason === 'offline' ? 'voiceIDRangeSendOffline' : 'voiceIDRangeSendRejected');
            }
            if (reason === 'timeout' || reason === 'offline') {
              mediaStage(reason);
            } else {
              // Preserve the original sendRejected code and add only a fixed
              // allowlisted category for the opcode-64 rejection reason.
              mediaStage('sendRejected');
              const category = error && error.safeCategory;
              mediaStage(category === 'WithCode' ? 'sendRejectedWithCode'
                : category === 'WithError' ? 'sendRejectedWithError' : 'sendRejectedNoDetail');
              if (error && error.voiceStage) mediaStage(error.voiceStage);
              if (error && error.mediaStage) mediaStage(error.mediaStage);
            }
            throw error;
          });
      };

      state.sendAccountMedia = async (chat, kind, base64, text, fileName, mime, duration, run) => {
        if (!['photo', 'video', 'videoNote', 'file'].includes(kind)) throw new Error('offline');
        // Report the allowlisted branch before accountActive: a closing socket
        // can reject here before the host receives its disconnected event.
        mediaStage('sendStarted');
        mediaStage('accountMedia.' + kind);
        if (!accountActive(chat, run)) {
          mediaStage('offline');
          mediaStage('failed');
          throw new Error('offline');
        }
        if (accountUploads.size >= 3 || base64.length > 4 * Math.ceil(16 * 1024 * 1024 / 3)) {
          throw new Error('media limit');
        }
        const controller = new AbortController();
        accountUploads.add(controller);
        const timer = setTimeout(() => controller.abort(), 95000);
        try {
          return await state.sendMedia(chat, kind, base64, text, fileName, mime, duration, run, controller.signal);
        } catch (error) {
          mediaStage('failed');
          throw error;
        } finally {
          clearTimeout(timer);
          accountUploads.delete(controller);
        }
      };

      const handlePush = payload => {
        rememberContacts(payload);
        const chat = asString(payload.chatId);
        if (!allowedChats().includes(chat)) return;
        const m = payload.message;
        if (!m || m.id === undefined || m.id === null) return;
        if (m.status === 'EDITED' || m.status === 'REMOVED' || m.status === 'SPAM' || m.updateTime) return;
        const id = asString(m.id);
        const key = chat + ':' + id;
        if (state.sentIds.has(key)) return;
        if (state.seen.has(key)) return;
        state.seen.add(key);
        if (state.seen.size > 5000) state.seen.clear();
        const time = Number(m.time);
        if (!Number.isFinite(time) || time < state.since) return;
        const ownText = asString(m.text || m.caption || '');
        const ownRaw = Array.isArray(m.attaches) ? m.attaches : (Array.isArray(m.attachments) ? m.attachments : []);
        const ownElements = Array.isArray(m.elements) ? m.elements : [];
        // A forwarded message can carry only the origin in the outer message:
        // the text and attachments live in link.message (FORWARD). Fall back
        // to that payload when the outer message has no content of its own.
        const forwarded = m.link && m.link.type === 'FORWARD'
          && m.link.message && typeof m.link.message === 'object' ? m.link.message : null;
        const source = forwarded && !ownText && !ownRaw.length && !ownElements.length ? forwarded : m;
        const text = asString(source.text || source.caption || '');
        if (text.includes(marker) || text.includes('\u2063семейный-мост\u2063')) return;
        const raw = Array.isArray(source.attaches) ? source.attaches : (Array.isArray(source.attachments) ? source.attachments : []);
        const elements = Array.isArray(source.elements) ? source.elements : [];
        // Media in a forward belongs to the origin chat/message, not to the
        // connected chat where the forward was posted.
        const mediaChat = source === m ? chat : (asString(m.link.chatId) || chat);
        const mediaMessage = source === m ? m : source;
        const senderSource = m.sender != null ? m : (mediaMessage.sender != null ? mediaMessage : m);
        if (accountRun) {
          // The public ANIMOJI fixture establishes the element tag, but does
          // not establish a downloadable asset. Only send a fixed status and
          // the message's existing plain text to the host.
          const unsupportedNativeEmoji = elements.some(e => e?.type === 'ANIMOJI');
          if (text || raw.length || unsupportedNativeEmoji) {
            const accountMedia = raw.slice(0, 8).map(a => mediaFromAttach(a, mediaMessage, mediaChat)).filter(Boolean);
            const unsupportedNativeSticker = raw.some(a => a?._type === 'STICKER');
            post({kind:'message', accountRun, chat, id, sender:senderName(senderSource), text,
                  hasMedia:raw.length > 0 || unsupportedNativeEmoji, accountMedia, unsupportedNativeEmoji, unsupportedNativeSticker,
                  unsupportedMedia:unsupportedNativeEmoji || accountMedia.length !== raw.length});
          }
          return;
        }
        const rawMedia = raw.map(a => mediaFromAttach(a, mediaMessage, mediaChat)).filter(Boolean);
        if (!text && !rawMedia.length) return;
        const initialSender = senderName(senderSource);
        const senderId = asString((senderSource && senderSource.sender && typeof senderSource.sender === 'object')
          ? (senderSource.sender.id ?? senderSource.sender.userId ?? senderSource.sender.contactId)
          : senderSource.sender);
        const proceed = sender => {
          const finish = media => {
            if (!text && !media.length) return;
            post({kind:'message', chat:chat, id:id, sender:sender, text:text, media:media});
          };
          resolveMedia(rawMedia, mediaChat, mediaMessage && mediaMessage.id).then(finish).catch(() => {});
        };
        if (initialSender === 'Участник MAX' && /^-?\d+$/.test(senderId)) {
          fetchContacts(new Set([senderId])).then(() => proceed(state.contactNames.get(senderId) || initialSender)).catch(() => proceed(initialSender));
          return;
        }
        proceed(initialSender);
      };

      const onFrame = (f, type, ws) => {
        if (!f) return;
        const pending = state.pending.get(f.seq);
        if (pending && pending.opcode === f.opcode && pending.boundSocket) {
          settle(f, ws);
          return;
        }
        if (accountGroupDiscovery && f.opcode === 53 && f.seq < 0) return;
        if (f.cmd === 0 && f.opcode === 136) {
          const payload = f.payload;
          for (const kind of ['file', 'video']) {
            const id = fileIDOf(payload?.[kind + 'Id']);
            const upload = id === null ? null : fileUploads.get(kind + ':' + id);
            const error = payload?.error;
            if (upload?.socket === ws && (error === undefined || typeof error === 'string')) {
              upload.finish(error ? kind + 'ProcessingRejected' : '');
            }
          }
        }
        wire(f, type);
        const p = f.payload && typeof f.payload === 'object' ? f.payload : {};
        if (settle(f, ws)) return;

        if (f.cmd === 1 && f.opcode === 6) {
          post({kind:'debug', stage:'init'});
          return;
        }
        if (f.cmd === 1 && (f.opcode === 19 || f.opcode === 23)) {
          if (accountGroupDiscovery && (ws?.readyState !== 1 ||
              (lastAccountLogin?.socket === ws && lastAccountLogin.seq === f.seq && lastAccountLogin.opcode === f.opcode))) return;
          state.loggedIn = true;
          if (ws) state.socket = ws;
          rememberContacts(p);
          fetchContacts(contactIdsFromChats(p.chats)).catch(() => {});
          if (accountGroupDiscovery) {
            lastAccountLogin = {socket: ws, seq: f.seq, opcode: f.opcode};
            availableAccountGroups.clear();
            state.cancelAccountGroupDiscovery();
            post({kind:'ready', opcode:f.opcode, accountSession: ++groupSession});
          } else {
            post({kind:'ready', opcode:f.opcode, groups: applyGroups(p.chats, 'groups')});
            state.refreshGroups().catch(() => {});
          }
          return;
        }
        if (f.cmd === 3 && (f.opcode === 19 || f.opcode === 23)) {
          if (accountGroupDiscovery && state.loggedIn && ws !== state.socket) return;
          state.loggedIn = false;
          lastAccountLogin = undefined;
          availableAccountGroups.clear();
          state.cancelAccountGroupDiscovery();
          post({kind:'login-error', code:String(p.error || 'login')});
          return;
        }
        if (f.cmd === 1 && f.opcode === 53) {
          rememberContacts(p);
          fetchContacts(contactIdsFromChats(p.chats)).catch(() => {});
          if (!accountGroupDiscovery) applyGroups(p.chats, 'groups');
          return;
        }
        if (f.cmd === 0 && f.opcode === 128 && state.enabled && (!accountRun || ws === accountSocket)) {
          handlePush(p);
        }
      };

      const handleMessage = (event, ws) => {
        if (event && event.__relay_handled) return;
        if (event) event.__relay_handled = true;
        const data = event ? event.data : null;
        if (typeof data === 'string') {
          post({kind:'debug', stage:'frame', opcode:0, cmd:0, seq:0, len:data.length, comp:0, type:'text', error:'unexpected text frame'});
          return;
        }
        if (typeof Blob !== 'undefined' && data instanceof Blob) {
          data.arrayBuffer().then(buf => onFrame(parseFrame(buf), 'blob', ws)).catch(() => {});
          return;
        }
        onFrame(parseFrame(data), 'binary', ws);
      };

      window.WebSocket = class extends Native {
        constructor(...args) {
          super(...args);
          try { this.binaryType = 'arraybuffer'; } catch (_) {}
          let host;
          try { host = new URL(String(args[0])).hostname; } catch (_) { host = String(args[0] || ''); }
          if (!allowed(host)) {
            post({kind:'debug', stage:'ws-skip', host: host});
            return;
          }
          state.sockets.add(this);
          if (!state.socket || state.socket.readyState !== 1) state.socket = this;
          state.wsCount = (state.wsCount || 0) + 1;
          state.wsHost = host;
          post({kind:'debug', stage:'ws', host: host, count: state.wsCount});
          this.addEventListener('message', e => { handleMessage(e, this); });
          this.addEventListener('close', () => {
            state.sockets.delete(this);
            if (this === accountSocket) cancelAccountUploads();
            for (const upload of fileUploads.values()) {
              if (upload.socket === this) upload.cancel();
            }
            if (state.socket === this) {
              state.socket = Array.from(state.sockets).find(s => s.readyState === 1) || null;
              state.enabled = false;
              state.loggedIn = false;
              lastAccountLogin = undefined;
              availableAccountGroups.clear();
              state.cancelAccountGroupDiscovery();
              post({kind:'disconnected'});
            }
          });
        }
      };

      state.__test = {decode: decodeMsgpack, encode: encodeMsgpack, parse: parseFrame, frame: makeFrame, lz4: lz4Decompress, groups: groupsOf, mimeOf: mimeOf};
    })();
"""#
}
struct MaxPanel: NSViewRepresentable {
    let web: MaxWeb
    func makeNSView(context: Context) -> WKWebView {
        let view = web.view
        view.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        view.autoresizingMask = [.width, .height]
        // Loading publishes state, so start after SwiftUI returns from mounting.
        Task { @MainActor in web.autoLoad() }
        return view
    }
    func updateNSView(_ nsView: WKWebView, context: Context) {
        nsView.autoresizingMask = [.width, .height]
    }
}
