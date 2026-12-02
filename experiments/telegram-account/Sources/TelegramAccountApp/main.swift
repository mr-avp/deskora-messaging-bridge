import AppKit
import Foundation
import Security
import SwiftUI

final class AccountAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct TelegramAccountSpikeApp: App {
    @NSApplicationDelegateAdaptor(AccountAppDelegate.self) private var appDelegate
    @StateObject private var model = AccountViewModel()

    var body: some Scene {
        Window("TDLib Account Spike", id: "account") {
            AccountView()
                .environmentObject(model)
                .frame(minWidth: 560, minHeight: 620)
        }
    }
}

/// Ключ БД создаётся локально и хранится в Keychain с доступом только этому устройству.
/// Он не пишется в файлы и не передаётся в чат/лог.
private enum KeychainKey {
    static let service = AccountSessionV2.keychainService
    static let account = AccountSessionV2.keychainAccount

    static func loadOrCreate() throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess {
            guard let data = item as? Data, data.count == 32 else { throw SpikeError.session("ключ в Keychain имеет неверный формат") }
            return data
        }
        guard status == errSecItemNotFound else {
            throw SpikeError.session("Keychain недоступен (status \(status))")
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == 0 else {
            throw SpikeError.session("не удалось сгенерировать ключ")
        }
        let key = Data(bytes)
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw SpikeError.session("не удалось сохранить ключ в Keychain (status \(addStatus))")
        }
        return key
    }
}

@MainActor
final class AccountViewModel: ObservableObject {
    @Published var step: AuthStep = .waitTdlibParameters
    @Published var status = "TDLib ещё не инициализирован"
    @Published var apiIDText = ""
    @Published var apiHashText = ""
    @Published var inputText = ""
    @Published var groups: [ChatSummary] = []
    @Published var selectedGroup: ChatSummary?
    @Published var messages: [IncomingTextEvent] = []
    @Published var safeLines: [String] = []
    @Published var sendText = ""
    @Published private(set) var sendUsed = false
    @Published private(set) var isInitialized = false
    /// Какой шаг авторизации сейчас ожидает ответа TDLib. Пока не nil, повторная
    /// отправка заблокирована (двойной клик не создаёт второй запрос).
    @Published private(set) var pendingAuth: AuthRequestKind?
    /// Очищенное состояние соединения; подробности TDLib в UI не попадают.
    @Published private(set) var connection: ConnectionState?

    private var controller: SessionController?

    private var libraryPath: String {
        "@executable_path/../Frameworks/libtdjson.dylib"
    }

    func initialize() {
        guard !isInitialized else { return }
        do {
            let transport = try DlopenTDLibTransport(libraryPath: libraryPath)
            let controller = SessionController(transport: transport) { [weak self] event in
                DispatchQueue.main.async { self?.handle(event) }
            }
            self.controller = controller
            isInitialized = true
            appendSafe(SafeEvent.libraryLoaded(libraryPath))
            controller.start()
            controller.probeVersion()
        } catch {
            status = "Не удалось загрузить TDLib (детали — в выводе сборки)"
            appendSafe(.error)
        }
    }

    func applyCredentials() {
        guard pendingAuth == nil else {
            status = "Запрос уже ожидает ответа TDLib — дождитесь его или тайм-аута"
            return
        }
        guard let controller, step == .waitTdlibParameters else { return }
        let apiID = Int(apiIDText.trimmingCharacters(in: .whitespacesAndNewlines))
        let hash = SecretString(apiHashText)
        if let error = TDLibRequests.parameterInputError(apiID: apiID, apiHash: hash) {
            let event = SafeEvent.parameterInputRejected(error)
            status = event.line
            appendSafe(event)
            return
        }
        guard let apiID else { return }
        do {
            let key = try KeychainKey.loadOrCreate()
            try controller.applyParameters(apiID: apiID, apiHash: hash, key: key)
            pendingAuth = .parameters
            status = "Параметры и ключ БД отправлены. Ждём ответ TDLib"
        } catch {
            status = "Ошибка подготовки сессии (путь/права/Keychain)"
            appendSafe(.error)
        }
        apiIDText = ""
        apiHashText = ""
    }

    func submitCurrentInput() {
        guard pendingAuth == nil else {
            status = "Запрос уже ожидает ответа TDLib — повторное нажатие заблокировано"
            return
        }
        guard let kind = step.inputKind, !inputText.isEmpty else { return }
        let secret = SecretString(inputText)
        let requestKind: AuthRequestKind
        switch kind {
        case .phone:
            requestKind = .phone
            controller?.submitPhone(secret)
        case .emailAddress:
            requestKind = .emailAddress
            controller?.submitEmailAddress(secret)
        case .emailCode:
            requestKind = .emailCode
            controller?.submitEmailCode(secret)
        case .code:
            requestKind = .code
            controller?.submitCode(secret)
        case .password:
            requestKind = .password
            controller?.submitPassword(secret)
        }
        pendingAuth = requestKind
        inputText = ""
        status = "Введено вручную, значение из поля удалено. Ждём ответ TDLib; автоповтор не выполняется"
    }

    func loadGroups() {
        controller?.requestGroups()
        status = "Запрошен список чатов; группы появятся после явного выбора"
    }

    func choose(_ chat: ChatSummary) {
        controller?.selectGroup(id: chat.id)
        selectedGroup = chat
        messages.removeAll()
        status = "Цель показана: \(chat.title). История не загружалась."
    }

    func sendOnce() {
        guard let selectedGroup, !sendUsed, !sendText.isEmpty else { return }
        sendUsed = true
        status = "Ручная отправка в группу «\(selectedGroup.title)» запрошена"
        controller?.manualSend(text: sendText, userConfirmed: true)
        sendText = ""
    }

    private func handle(_ event: SessionEvent) {
        switch event {
        case .auth(let next):
            step = next
            pendingAuth = nil
            status = next.prompt
            appendSafe(.authStep(next))
        case .chats(let list):
            groups = list
        case .selected(let index, let summary):
            selectedGroup = summary
            appendSafe(.chatSelected(index))
        case .message(let message):
            messages.append(message)
        case .error:
            appendSafe(.error)
        case .safe(let safe):
            switch safe {
            case .startupOptionVersion:
                status = "Получено стартовое обновление версии TDLib"
            case .optionVersionResponse:
                status = "Получен ответ getOption(version) с совпавшим @extra"
            case .authPending(let kind, _):
                pendingAuth = kind
                status = safe.line
            case .authSucceeded, .authFailed, .authTimedOut, .authWrongStepIgnored,
                 .parameterInputRejected, .phoneInputRejected:
                pendingAuth = nil
                status = safe.line
            case .authDuplicateIgnored, .unexpectedError:
                status = safe.line
            case .connectionState(let state):
                // Только видимый очищенный статус; не перезаписываем статус авторизации.
                connection = state
            default:
                break
            }
            appendSafe(safe)
        }
    }

    private func appendSafe(_ event: SafeEvent) {
        safeLines.append(event.line)
        if safeLines.count > 80 { safeLines.removeFirst(safeLines.count - 80) }
    }
}

struct AccountView: View {
    @EnvironmentObject var model: AccountViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Изолированный TDLib-спайк").font(.title2.bold())
                Text("Эта сборка использует отдельную сессию. После применения параметров TDLib подключается к Telegram.")
                    .font(.caption).foregroundStyle(.secondary)

                section("1. Локальная инициализация (без сети)") {
                    Button("Инициализировать TDLib и показать стартовое version", action: model.initialize)
                        .disabled(model.isInitialized)
                    Text("Статус: \(model.status)").font(.caption)
                    Text("Соединение: \(model.connection?.title ?? "ещё не наблюдалось")").font(.caption)
                }

                section("2.api_id / api_hash (получите самостоятельно на my.telegram.org/apps)") {
                    TextField("api_id (число)", text: $model.apiIDText)
                        .textFieldStyle(.roundedBorder)
                    SecureField("api_hash", text: $model.apiHashText)
                        .textFieldStyle(.roundedBorder)
                    Button("Применить параметры", action: model.applyCredentials)
                        .disabled(!model.isInitialized || model.pendingAuth != nil || model.step != .waitTdlibParameters)
                    Text("Поля очищаются после передачи. Пока TDLib ожидает ответ, повторное нажатие заблокировано.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                section("3. Авторизация (только по вашему нажатию)") {
                    Text("Шаг: \(model.step.prompt)").font(.caption)
                    if let pending = model.pendingAuth {
                        Text("Ожидает ответа TDLib: \(pending.title). Автоповтор и повторное нажатие заблокированы.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if model.step.inputKind != nil {
                        SecureField(inputPlaceholder, text: $model.inputText)
                            .textFieldStyle(.roundedBorder)
                        Button("Отправить вручную", action: model.submitCurrentInput)
                            .disabled(model.pendingAuth != nil || model.inputText.isEmpty)
                        Text("После ошибки или тайм-аута запрос не повторяется автоматически: "
                           + "введите значение заново и нажмите кнопку ещё раз.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                section("4. Группы — только явный выбор") {
                    Button("Загрузить группы", action: model.loadGroups)
                        .disabled(model.step != .ready)
                    if model.groups.isEmpty {
                        Text("Список пока пуст. Каналы и личные чаты отфильтрованы.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(model.groups, id: \.id) { chat in
                            Button("Выбрать: \(chat.title)") { model.choose(chat) }
                                .buttonStyle(.borderless)
                        }
                    }
                }

                section("5. Новые текстовые события выбранной группы") {
                    if let group = model.selectedGroup {
                        Text("Цель: \(group.title)").font(.headline)
                        Text("Показываются только новые сообщения после выбора; история не запрашивается.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Группа не выбрана — события не отображаются.").font(.caption)
                    }
                    ForEach(model.messages, id: \.messageID) { event in
                        Text("#\(event.messageID): \(event.text)")
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }

                section("6. Одно ручное отправление") {
                    TextField("Текст для ручной отправки", text: $model.sendText)
                        .textFieldStyle(.roundedBorder)
                    Button(model.sendUsed ? "Отправка уже использована" : "Отправить один раз в: \(model.selectedGroup?.title ?? "группа не выбрана")")
                    { model.sendOnce() }
                        .disabled(model.selectedGroup == nil || model.sendUsed || model.sendText.isEmpty)
                }

                section("Безопасный журнал (без секретов и текстов)") {
                    ForEach(model.safeLines, id: \.self) { line in
                        Text(line).font(.system(.caption, design: .monospaced))
                    }
                    Button("Выйти из прототипа") {
                        NSApp.terminate(nil)
                    }
                }
            }
            .padding(16)
        }
    }

    private var inputPlaceholder: String {
        switch model.step.inputKind {
        case .phone: return "+код страны и номер без пробелов"
        case .emailAddress: return "Адрес электронной почты"
        case .emailCode: return "Код из письма Telegram"
        case .code: return "Код из Telegram"
        case .password: return "Пароль 2FA"
        case nil: return ""
        }
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .windowBackgroundColor)))
    }
}
