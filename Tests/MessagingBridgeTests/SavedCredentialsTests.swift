import XCTest
import TelegramAccountCore
@testable import MessagingBridge

private final class InMemorySecretStore: SecretStore {
    var items: [String: Data] = [:]
    var unavailable = false

    func read(account: String) throws -> Data? {
        if unavailable { throw RelayError.storage }
        return items[account]
    }

    func save(_ data: Data, account: String) throws {
        if unavailable { throw RelayError.storage }
        items[account] = data
    }

    func forget(account: String) throws {
        if unavailable { throw RelayError.storage }
        items.removeValue(forKey: account)
    }
}

private final class CredentialsTransport: BridgeTransport {
    func send(_ json: String) {}
    func receive(timeout: Double) -> String? {
        Thread.sleep(forTimeInterval: 0.01)
        return nil
    }
    func execute(_ json: String) -> String? { nil }
    func close() {}
}

@MainActor
final class SavedCredentialsTests: XCTestCase {
    private func settle(_ condition: @escaping @MainActor () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while !condition() && clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    func testAccountSavesAcceptedCredentialsAndRestoresWithoutRefillingFields() async throws {
        let suite = "SavedCredentials." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InMemorySecretStore()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: root) }

        func makeBridge() -> (AccountTwoRouteBridge, (BridgeEvent) -> Void) {
            let bridge = AccountTwoRouteBridge(
                defaults: defaults, max: MaxWeb(), enabled: true,
                journal: AccountTwoRoutesJournal(fileURL: root
                    .appendingPathComponent("\(UUID())/journal.jsonl"), loadExisting: false),
                secretStore: store
            )
            var callback: ((BridgeEvent) -> Void)?
            bridge.sessionFactory = { handler in
                callback = handler
                return BridgeSession(transport: CredentialsTransport(), onEvent: handler)
            }
            bridge.standaloneIsRunning = { false }
            return (bridge, { callback?($0) })
        }

        let (first, firstEvent) = makeBridge()
        defer { first.shutdown() }
        first.parameterApplier = { _, _ in }
        first.initialize()
        first.rememberCredentials = true
        first.apiIDText = "101"
        first.apiHashText = "synthetic_account"
        first.applyCredentials()
        XCTAssertFalse(first.savedCredentials.isSaved)
        XCTAssertTrue(first.apiIDText.isEmpty && first.apiHashText.isEmpty)
        firstEvent(.parametersAccepted)
        firstEvent(.pending(nil))
        firstEvent(.authStep("ready"))
        await settle { first.savedCredentials.isSaved && first.authStep == "ready" }

        let (reopened, reopenedEvent) = makeBridge()
        defer { reopened.shutdown() }
        var restored: (Int, String)?
        reopened.parameterApplier = { restored = ($0, $1) }
        reopened.restoreTelegramOnLaunch()
        XCTAssertTrue(reopened.libraryLoaded)
        XCTAssertTrue(restored?.0 == 101 && restored?.1 == "synthetic_account")
        XCTAssertTrue(reopened.apiIDText.isEmpty && reopened.apiHashText.isEmpty)
        reopenedEvent(.pending(nil))
        reopenedEvent(.authStep("ready"))
        await settle { reopened.authStep == "ready" }

        store.unavailable = true
        reopened.apiIDText = "102"
        reopened.apiHashText = "synthetic_replacement"
        XCTAssertFalse(reopened.saveCredentialsForNextLaunch())
        XCTAssertNotNil(reopened.savedCredentials.error)
        XCTAssertTrue(reopened.savedCredentials.isSaved)
        reopened.forgetCredentials()
        XCTAssertTrue(reopened.savedCredentials.isSaved)
        store.unavailable = false
        XCTAssertEqual(try reopened.savedCredentials.read()?.apiID, 101)
        reopened.apiIDText = "103"
        reopened.apiHashText = "synthetic_replacement"
        XCTAssertTrue(reopened.saveCredentialsForNextLaunch())
        XCTAssertEqual(try reopened.savedCredentials.read()?.apiID, 103)
        reopened.forgetCredentials()
        XCTAssertFalse(reopened.savedCredentials.isSaved)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(reopened.authStep, "ready")
        XCTAssertTrue(reopened.libraryLoaded)
    }

    func testBotOptInRestoreReplacementAndForgetWithMockAPI() async throws {
        let suite = "SavedBotCredentials." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defer {
            StubURLProtocol.handler = nil
            StubURLProtocol.requests = []
        }
        StubURLProtocol.handler = { request, _ in
            let status = request.url?.path.contains("bad") == true ? 401 : 200
            let response: [String: Any] = request.url?.lastPathComponent == "getMe"
                ? ["can_read_all_group_messages": true] : ["url": ""]
            let data = try! JSONSerialization.data(withJSONObject: ["ok": status == 200, "result": response])
            return (status, data)
        }
        let store = InMemorySecretStore()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: root) }
        func makeModel() -> Model {
            let model = Model(defaults: defaults,
                              eventLog: EventLog(fileURL: root.appendingPathComponent("events.jsonl")),
                              accountEnabled: false, botSecretStore: store)
            model.makeTelegram = { token in
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [StubURLProtocol.self]
                return Telegram(token: token, session: URLSession(configuration: config))
            }
            return model
        }

        let first = makeModel()
        first.token = "1:synthetic"
        await first.connectTelegram()
        XCTAssertTrue(first.hasTelegram)
        XCTAssertTrue(store.items.isEmpty)

        first.rememberBotToken = true
        first.token = "1:synthetic"
        await first.connectTelegram()
        XCTAssertTrue(first.savedBotToken.isSaved)
        XCTAssertTrue(first.token.isEmpty)
        first.token = "2:bad"
        await first.connectTelegram()
        XCTAssertEqual(try first.savedBotToken.read(), "1:synthetic")

        let reopened = makeModel()
        store.unavailable = true
        await reopened.restoreTelegramOnLaunch()
        XCTAssertFalse(reopened.hasTelegram)
        XCTAssertNotNil(reopened.savedBotToken.error)
        store.unavailable = false
        await reopened.restoreTelegramOnLaunch()
        XCTAssertTrue(reopened.hasTelegram)
        XCTAssertTrue(reopened.token.isEmpty)
        XCTAssertEqual(reopened.botBridgePhase, .stopped)
        XCTAssertNil(reopened.botTelegramAvailability.count)
        reopened.deleteToken()
        XCTAssertTrue(reopened.hasTelegram)
        XCTAssertFalse(reopened.savedBotToken.isSaved)
        XCTAssertTrue(store.items.isEmpty)
    }

    func testLegacyPreferenceMigrationWaitsForKeychainWrite() throws {
        let suite = "BotTokenMigration." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tokenKey = "local.messaging-bridge.telegram-token"
        defaults.set("1:synthetic", forKey: tokenKey)
        let keychain = InMemorySecretStore()
        let adapter = BotTokenStore(keychain: keychain, defaults: defaults, legacyDefaults: nil)
        var saved = RememberedCredential<String>(store: adapter, account: "test-bot")
        keychain.unavailable = true
        XCTAssertNil(saved.restore())
        XCTAssertNotNil(saved.error)
        XCTAssertNotNil(defaults.object(forKey: tokenKey))
        keychain.unavailable = false
        XCTAssertEqual(saved.restore(), "1:synthetic")
        XCTAssertNil(defaults.object(forKey: tokenKey))
        XCTAssertTrue(saved.forget())
        XCTAssertNil(saved.restore())
    }
}
