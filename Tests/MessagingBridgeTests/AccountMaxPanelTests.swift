import AppKit
import XCTest
import WebKit
@testable import MessagingBridge

/// MAX seam that records navigation. Hiding the panel must never call `load()`.
@MainActor
private final class PanelMax: MaxWeb {
    override var websiteDataStore: WKWebsiteDataStore { fixtureStore }
    let fixtureStore = WKWebsiteDataStore.nonPersistent()
    private(set) var loadCount = 0
    override func load() { loadCount += 1 }
    override func refreshGroups() async throws -> [Group] { [] }
}

private final class PanelRecorder {
    var requests: [Bool] = []
}

@MainActor
final class AccountMaxPanelTests: XCTestCase {
    private var suites: [String] = []
    private var dirs: [URL] = []
    private var delegates: [AppDelegate] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() {
        for delegate in delegates {
            delegate.settingsWindow?.delegate = nil
            delegate.settingsWindow?.orderOut(nil)
            delegate.settingsWindow?.close()
        }
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
        suites.removeAll(); dirs.removeAll(); delegates.removeAll()
        super.tearDown()
    }

    private func make(accountEnabled: Bool = true) -> (Model, PanelMax, PanelRecorder) {
        let suite = "AccountPanel." + UUID().uuidString
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccountPanel-\(UUID().uuidString)", isDirectory: true)
        dirs.append(dir)
        let journal = AccountTwoRoutesJournal(fileURL: dir.appendingPathComponent("journal.jsonl"))
        let max = PanelMax()
        let model = Model(defaults: defaults,
                          eventLog: EventLog(fileURL: dir.appendingPathComponent("events.jsonl")),
                          max: max, accountEnabled: accountEnabled, accountJournal: journal)
        let recorder = PanelRecorder()
        model.maxPanelVisibilityRequest = { visible in recorder.requests.append(visible) }
        return (model, max, recorder)
    }

    private func makeDelegate(for model: Model) -> AppDelegate {
        let delegate = AppDelegate()
        delegate.panelModelForTests = model
        delegate.makeSettingsContent = { NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600)) }
        delegates.append(delegate)
        return delegate
    }

    // MARK: - Pure UI policy

    func testPurePolicyAuthLifecycle() {
        var policy = MaxPanelAutoHidePolicy()
        XCTAssertTrue(policy.canReveal, "before auth the login panel is available")
        XCTAssertNil(policy.onTransportDisconnect(), "a pre-auth transport loss changes nothing")

        XCTAssertEqual(policy.onReady(), .hide, "first real authentication hides the panel")
        XCTAssertFalse(policy.canReveal, "authenticated MAX must not be reopened as a messenger")
        XCTAssertNil(policy.onReady(), "repeated ready must not hide again")
        XCTAssertFalse(policy.onManualToggle(visible: true), "manual reveal is rejected while authenticated")
        XCTAssertTrue(policy.onManualToggle(visible: false), "hiding is always accepted")

        XCTAssertNil(policy.onTransportDisconnect(), "transport loss is not an auth loss")
        XCTAssertNil(policy.onReady(), "reconnect must stay hidden")

        XCTAssertEqual(policy.onAuthenticationLost(), .show, "confirmed auth loss re-offers login")
        XCTAssertTrue(policy.canReveal)
        XCTAssertEqual(policy.onReady(), .hide, "the next authenticated session hides once again")
        XCTAssertNil(policy.onReady())
    }

    // MARK: - Model integration

    func testUnauthenticatedPanelStaysUsableForLogin() {
        let (model, max, recorder) = make()
        XCTAssertTrue(model.maxPanelVisible, "login stays usable before authentication")
        XCTAssertTrue(model.canRevealMaxPanel)
        XCTAssertTrue(model.noteMaxPanelManualToggle(visible: true))
        XCTAssertTrue(recorder.requests.isEmpty, "no automatic request without a real ready")
        XCTAssertEqual(max.loadCount, 0)
    }

    func testMountBeforeAccountStartupDoesNotReplaceInitialNavigation() {
        let (model, max, _) = make()
        max.autoLoad()
        model.openMAXForAccount()
        XCTAssertEqual(max.loadCount, 1)
        XCTAssertNil(max.desiredChatID)
    }

    func testAccountStartupBeforeMountOnlyLoadsOnce() {
        let (model, max, _) = make()
        model.openMAXForAccount()
        max.autoLoad()
        XCTAssertEqual(max.loadCount, 1)
        XCTAssertNil(max.desiredChatID)
    }

    func testProvisionalFailureReportsOnlyAnAllowlistedCategory() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        let max = PanelMax()
        var event: [String: Any]?
        max.onMessage = { event = $0 }
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost,
                              userInfo: [NSLocalizedDescriptionKey: "fixture-private-detail"])

        max.webView(view, didFailProvisionalNavigation: nil, withError: failure)

        XCTAssertEqual(event?["stage"] as? String, "fail-provisional")
        XCTAssertEqual(event?["category"] as? String, "dns")
        XCTAssertNil(event?["error"])
        XCTAssertNil(event?["url"])
    }

    func testReadyHidesWithoutReloadingOrReplacingWebview() {
        let (model, max, recorder) = make()
        let webviewID = ObjectIdentifier(max.view)
        let dataStore = max.view.configuration.websiteDataStore
        XCTAssertTrue(dataStore === max.fixtureStore)

        model.receive(["kind": "ready", "groups": [["id": "-2001", "title": "MAX A"]]])

        XCTAssertEqual(recorder.requests, [false], "one hide request through the delegate")
        XCTAssertFalse(model.maxPanelVisible)
        XCTAssertFalse(model.canRevealMaxPanel)
        XCTAssertTrue(model.maxReady)
        XCTAssertEqual(ObjectIdentifier(max.view), webviewID, "the same WKWebView instance is kept")
        XCTAssertTrue(max.view.configuration.websiteDataStore === dataStore)
        XCTAssertEqual(max.loadCount, 0, "hiding must not navigate/reload MAX")
    }

    func testNavigationFailureOffersOneManualRetryWithoutRecreatingWebView() {
        let (model, max, recorder) = make()
        let view = max.view
        model.openMAXForAccount()
        max.webView(view, didStartProvisionalNavigation: nil)
        XCTAssertEqual(model.maxPageLoad, .loading)
        max.webView(view, didFailProvisionalNavigation: nil,
                    withError: URLError(.notConnectedToInternet))

        XCTAssertEqual(model.maxPageLoad, .failed(.offline))
        XCTAssertEqual(max.loadCount, 1)
        XCTAssertTrue(recorder.requests.isEmpty)
        XCTAssertTrue(model.canRevealMaxPanel)
        XCTAssertFalse(model.maxReady)

        model.retryAccountMAXPage()
        model.retryAccountMAXPage()
        max.autoLoad()
        XCTAssertEqual(model.maxPageLoad, .requested)
        XCTAssertEqual(max.loadCount, 2)
        XCTAssertNil(max.desiredChatID)
        XCTAssertTrue(max.view === view)
        XCTAssertTrue(view.configuration.websiteDataStore === max.fixtureStore)

        max.webView(view, didStartProvisionalNavigation: nil)
        max.webView(view, didCommit: nil)
        XCTAssertEqual(model.maxPageLoad, .committed)
        max.webView(view, didFinish: nil)
        XCTAssertEqual(model.maxPageLoad, .finished)
        XCTAssertFalse(model.maxReady)
        model.receive(["kind": "ready"])
        XCTAssertEqual(recorder.requests, [false])
        XCTAssertEqual(model.maxPageLoad, .idle)
        model.retryAccountMAXPage()
        XCTAssertEqual(max.loadCount, 2)
    }

    func testRepeatedReadyDoesNotChangeVisibility() {
        let (model, _, recorder) = make()
        model.receive(["kind": "ready"])

        for _ in 0..<5 { model.receive(["kind": "ready"]) }

        XCTAssertEqual(recorder.requests, [false], "repeated ready never re-hides")
        XCTAssertFalse(model.maxPanelVisible)
    }

    func testManualReopenRejectedAfterReadyFromEveryEntryPoint() {
        let (model, max, recorder) = make()
        let delegate = makeDelegate(for: model)
        model.maxPanelVisibilityRequest = { [weak delegate] visible in
            recorder.requests.append(visible)
            delegate?.setMaxPanelVisible(visible, userInitiated: false)
        }
        model.receive(["kind": "ready"])
        XCTAssertFalse(model.maxPanelVisible)
        XCTAssertFalse(delegate.isMaxPanelVisible, "the automatic hide uses the same geometry path")
        XCTAssertEqual(recorder.requests, [false])

        // Model funnel (called by every UI button through the delegate).
        XCTAssertFalse(model.noteMaxPanelManualToggle(visible: true))
        XCTAssertEqual(recorder.requests, [false])
        XCTAssertFalse(model.maxPanelVisible)

        // Account-section / bridge-pane button path.
        delegate.setMaxPanelVisible(true)
        XCTAssertEqual(recorder.requests, [false], "a rejected reveal touches no geometry")
        XCTAssertFalse(delegate.isMaxPanelVisible)
        XCTAssertFalse(model.maxPanelVisible)

        // Tray / Dock reopen and section switches never reveal the panel either.
        _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        delegate.showWindow()
        model.selectedSection = .settings
        model.selectedSection = .bridge
        XCTAssertFalse(model.maxPanelVisible)
        XCTAssertFalse(delegate.isMaxPanelVisible)

        XCTAssertEqual(ObjectIdentifier(max.view), ObjectIdentifier(model.max.view))
        XCTAssertEqual(max.loadCount, 0, "no rejected entry point navigates MAX")
    }

    func testTransientDisconnectStaysHiddenAcrossReconnect() {
        let (model, max, recorder) = make()
        let webviewID = ObjectIdentifier(max.view)
        model.receive(["kind": "ready"])

        model.receive(["kind": "disconnected"])
        XCTAssertEqual(recorder.requests, [false], "transport loss does not re-offer the panel")
        XCTAssertFalse(model.maxPanelVisible)
        XCTAssertFalse(model.canRevealMaxPanel)

        // A reconnect posts `ready` again: the panel must stay hidden.
        model.receive(["kind": "ready"])
        XCTAssertEqual(recorder.requests, [false])
        XCTAssertFalse(model.maxPanelVisible)
        XCTAssertEqual(ObjectIdentifier(max.view), webviewID)
        XCTAssertEqual(max.loadCount, 0)
    }

    func testTerminatedContentProcessRetriesAndKeepsAuthenticatedPanelHidden() async {
        let (model, max, recorder) = make()
        defer { model.prepareForTermination() }
        let view = max.view
        model.openMAXForAccount()
        model.receive(["kind": "ready"])

        max.webViewWebContentProcessDidTerminate(view)
        XCTAssertFalse(model.maxReady)
        XCTAssertEqual(model.maxPageLoad, .recovering(attempt: 1, waiting: true))
        XCTAssertEqual(max.loadCount, 1, "retry waits for backoff")
        await waitFor { max.loadCount == 2 }
        XCTAssertEqual(max.loadCount, 2, "WebKit termination schedules the proven reload path")
        XCTAssertEqual(model.maxPageLoad, .recovering(attempt: 1, waiting: false))

        max.webView(view, didStartProvisionalNavigation: nil)
        max.webView(view, didFinish: nil)
        model.receive(["kind": "ready"])
        XCTAssertTrue(model.maxReady)
        XCTAssertEqual(recorder.requests, [false])
        XCTAssertFalse(model.canRevealMaxPanel)
        XCTAssertTrue(max.view === view)
        XCTAssertTrue(view.configuration.websiteDataStore === max.fixtureStore)
    }

    func testProcessCrashBackoffExhaustsAndAllowsManualRetryWhileHidden() async {
        let (model, max, recorder) = make()
        defer { model.prepareForTermination() }
        let view = max.view
        var delays: [Duration] = []
        model.sleepBeforeMAXProcessRetry = { delays.append($0) }
        model.receive(["kind": "ready"])
        for attempt in 1...3 {
            max.webViewWebContentProcessDidTerminate(view)
            max.webViewWebContentProcessDidTerminate(view)
            XCTAssertEqual(model.maxPageLoad, .recovering(attempt: attempt, waiting: true))
            await waitFor { max.loadCount == attempt }
        }

        max.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(model.maxPageLoad, .recoveryExhausted)
        XCTAssertEqual(delays, [.seconds(1), .seconds(3), .seconds(10)])
        XCTAssertTrue(model.maxPageLoad.canRetry)
        model.retryAccountMAXPage()
        model.retryAccountMAXPage()
        XCTAssertEqual(max.loadCount, 4)
        XCTAssertEqual(recorder.requests, [false])
    }

    func testRollingCapSurvivesReadyBetweenCrashes() async {
        let (model, max, _) = make()
        defer { model.prepareForTermination() }
        let view = max.view
        model.sleepBeforeMAXProcessRetry = { _ in }
        for attempt in 1...6 {
            model.receive(["kind": "ready"])
            max.webViewWebContentProcessDidTerminate(view)
            XCTAssertEqual(model.maxPageLoad, .recovering(attempt: 1, waiting: true))
            await waitFor { max.loadCount == attempt }
        }
        model.receive(["kind": "ready"])
        max.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(model.maxPageLoad, .recoveryExhausted)
        XCTAssertEqual(max.loadCount, 6)
    }

    func testManualRetryTakesOverBackoffAndCoalescesInitialLoads() async {
        let (model, max, _) = make()
        defer { model.prepareForTermination() }
        var release: CheckedContinuation<Void, Never>?
        model.sleepBeforeMAXProcessRetry = { _ in
            await withCheckedContinuation { release = $0 }
        }
        max.webViewWebContentProcessDidTerminate(max.view)
        await waitFor { release != nil }
        model.openMAXForAccount()
        max.autoLoad()
        XCTAssertEqual(max.loadCount, 0)
        model.retryAccountMAXPage()
        model.retryAccountMAXPage()
        model.openMAXForAccount()
        release?.resume()
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(max.loadCount, 1)
        XCTAssertEqual(model.maxPageLoad, .requested)
    }

    func testShutdownUserCancellationAndAuthLossCancelPendingReload() async {
        enum Outcome: CaseIterable { case shutdown, cancel, authLoss }
        for outcome in Outcome.allCases {
            let (model, max, recorder) = make()
            let view = max.view
            var release: CheckedContinuation<Void, Never>?
            model.sleepBeforeMAXProcessRetry = { _ in
                await withCheckedContinuation { release = $0 }
            }
            model.receive(["kind": "ready"])
            max.webViewWebContentProcessDidTerminate(view)
            await waitFor { release != nil }
            switch outcome {
            case .shutdown:
                model.prepareForTermination()
                model.retryAccountMAXPage()
            case .cancel:
                model.cancelAccountMAXPageRecovery()
                XCTAssertEqual(model.maxPageLoad, .recoveryCancelled)
            case .authLoss:
                model.receive(["kind": "login-error", "code": "fixture-private-detail"])
                XCTAssertTrue(model.canRevealMaxPanel)
                XCTAssertEqual(recorder.requests, [false, true])
                XCTAssertEqual(model.maxPageLoad, .idle)
            }
            max.webViewWebContentProcessDidTerminate(view)
            release?.resume()
            try? await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(max.loadCount, 0)
            model.prepareForTermination()
        }
    }

    func testOrdinaryFailureAndWaitingForLoginDoNotScheduleReload() async {
        let (model, max, _) = make()
        defer { model.prepareForTermination() }
        let view = max.view
        model.sleepBeforeMAXProcessRetry = { _ in XCTFail("unexpected WebKit retry") }
        model.openMAXForAccount()
        max.webView(view, didStartProvisionalNavigation: nil)
        max.webView(view, didFailProvisionalNavigation: nil, withError: URLError(.timedOut))
        XCTAssertEqual(model.maxPageLoad, .failed(.timeout))
        model.retryAccountMAXPage()
        max.webView(view, didStartProvisionalNavigation: nil)
        max.webView(view, didFinish: nil)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(model.maxPageLoad, .finished)
        XCTAssertEqual(max.loadCount, 2)
    }

    private func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "condition timed out", file: file, line: line)
    }

    func testConfirmedAuthLossReoffersLoginPanelThenHidesAgain() {
        let (model, _, recorder) = make()
        model.receive(["kind": "ready"])

        model.receive(["kind": "login-error", "code": "401"])
        XCTAssertEqual(recorder.requests, [false, true], "confirmed auth loss offers the panel")
        XCTAssertTrue(model.maxPanelVisible)
        XCTAssertTrue(model.canRevealMaxPanel)
        XCTAssertTrue(model.noteMaxPanelManualToggle(visible: true))

        model.receive(["kind": "ready"])
        XCTAssertEqual(recorder.requests, [false, true, false], "the new session hides once")
        XCTAssertFalse(model.maxPanelVisible)
        XCTAssertFalse(model.noteMaxPanelManualToggle(visible: true), "auth-only again")
    }

    func testStableFlagOffNeverRequestsPanelChange() {
        let (model, max, recorder) = make(accountEnabled: false)
        XCTAssertTrue(model.canRevealMaxPanel, "stable mode has no auth-only restriction")

        model.receive(["kind": "ready"])
        model.receive(["kind": "disconnected"])
        model.receive(["kind": "login-error", "code": "x"])
        XCTAssertTrue(model.noteMaxPanelManualToggle(visible: true))

        XCTAssertTrue(recorder.requests.isEmpty, "stable Bot API mode has no panel policy")
        XCTAssertTrue(model.maxPanelVisible, "stable panel visibility is untouched")
        // The stable `disconnected` path still reloads MAX; that is unchanged
        // behavior and is unrelated to the account panel policy.
        XCTAssertEqual(max.loadCount, 1)
    }
}
