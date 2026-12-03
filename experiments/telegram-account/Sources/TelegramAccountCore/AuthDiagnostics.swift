import Foundation

/// Шаг авторизации, для которого можно отправить запрос с корреляцией `@extra`.
/// TDLib возвращает `@extra` запроса в ответе. Номер попытки отличает
/// поздний ответ даже после повторного ручного ввода на том же шаге.
public enum AuthRequestKind: String, Equatable, CaseIterable {
    case parameters
    case phone
    case emailAddress
    case emailCode
    case code
    case password

    private var extraPrefix: String {
        switch self {
        case .parameters: return "SPIKE_AUTH_PARAMETERS"
        case .phone: return "SPIKE_AUTH_PHONE"
        case .emailAddress: return "SPIKE_AUTH_EMAIL_ADDRESS"
        case .emailCode: return "SPIKE_AUTH_EMAIL_CODE"
        case .code: return "SPIKE_AUTH_CODE"
        case .password: return "SPIKE_AUTH_PASSWORD"
        }
    }

    func extra(generation: UInt64) -> String {
        "\(extraPrefix):\(generation)"
    }

    init?(extra: String) {
        let parts = extra.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, UInt64(parts[1]) != nil,
              let match = Self.allCases.first(where: { $0.extraPrefix == parts[0] })
        else { return nil }
        self = match
    }

    var inputKind: AuthInput? {
        switch self {
        case .parameters: return nil
        case .phone: return .phone
        case .emailAddress: return .emailAddress
        case .emailCode: return .emailCode
        case .code: return .code
        case .password: return .password
        }
    }

    var title: String {
        switch self {
        case .parameters: return "параметры TDLib"
        case .phone: return "телефон"
        case .emailAddress: return "электронная почта"
        case .emailCode: return "код из письма"
        case .code: return "код"
        case .password: return "пароль 2FA"
        }
    }
}

/// Фиксированный белый список категорий ошибок Telegram. Сырой `message` от TDLib
/// используется только внутри классификатора и НИКОГДА не попадает в UI/журнал:
/// в тексте ошибки могут оказаться номер, хеш, ссылка или фрагмент сессии.
public enum TelegramErrorCategory: String, Equatable, CaseIterable {
    case parameterApiID
    case parameterApiHash
    case parameterMetadata
    case parameterRequest
    case parameterState
    case parameterDatabaseDirectory
    case parameterFilesDirectory
    case parameterDatabaseLocked
    case parameterDatabaseFile
    case parameterDatabaseKey
    case loginUpdateRequired
    case loginAPIIDInvalid
    case loginAPIIDPublished
    case authRestartRequired
    case phoneRequest
    case phoneState
    case phoneInvalid
    case phoneBanned
    case phoneOccupied
    case phoneSignupForbidden
    case phonePasswordProtected
    case phoneCodeUnavailable
    case emailInvalid
    case codeInvalid
    case codeExpired
    case passwordInvalid
    case rateLimited
    case unauthorized
    case serverUnavailable
    case network
    case unknown

    var title: String {
        switch self {
        case .parameterApiID: return "api_id должен быть целым числом от 1 до 2147483647"
        case .parameterApiHash: return "требуется непустой api_hash"
        case .parameterMetadata: return "TDLib отклонила сведения о приложении или системе"
        case .parameterRequest: return "TDLib отклонила формат запроса параметров"
        case .parameterState: return "TDLib уже перешла к другому шагу инициализации"
        case .parameterDatabaseDirectory: return "TDLib не удалось подготовить каталог БД"
        case .parameterFilesDirectory: return "TDLib не удалось подготовить каталог файлов"
        case .parameterDatabaseLocked: return "файл БД занят другим клиентом TDLib"
        case .parameterDatabaseFile: return "TDLib не удалось открыть файл БД"
        case .parameterDatabaseKey: return "TDLib отклонила ключ локальной БД"
        case .loginUpdateRequired: return "для входа требуется обновить клиент"
        case .loginAPIIDInvalid: return "Telegram отклонил пару api_id / api_hash"
        case .loginAPIIDPublished: return "Telegram заблокировал использование опубликованного api_id"
        case .authRestartRequired: return "Telegram требует начать авторизацию заново"
        case .phoneRequest: return "TDLib отклонила формат запроса номера"
        case .phoneState: return "TDLib отклонила запрос номера в текущем состоянии авторизации"
        case .phoneInvalid: return "неверный номер телефона"
        case .phoneBanned: return "номер заблокирован"
        case .phoneOccupied: return "номер уже занят"
        case .phoneSignupForbidden: return "Telegram запретил регистрацию номера через это приложение"
        case .phonePasswordProtected: return "Telegram сообщил, что номер защищён паролем"
        case .phoneCodeUnavailable: return "Telegram не смог предоставить код входа"
        case .emailInvalid: return "Telegram отклонил адрес электронной почты"
        case .codeInvalid: return "неверный код"
        case .codeExpired: return "код истёк"
        case .passwordInvalid: return "неверный пароль 2FA"
        case .rateLimited: return "слишком много запросов (лимит)"
        case .unauthorized: return "сессия или ключ не приняты"
        case .serverUnavailable: return "сервер Telegram недоступен"
        case .network: return "сетевая ошибка"
        case .unknown: return "неизвестная ошибка (текст скрыт)"
        }
    }
}

/// Классификация только по коду и известным маркерам. Наружу отдаётся категория
/// и числовой код; исходная строка нигде не сохраняется и не печатается.
enum TelegramErrorClassifier {
    static func classify(code: Int, message: String, request: AuthRequestKind? = nil) -> TelegramErrorCategory {
        if request == .parameters, code == 400 {
            return classifyParameters(message)
        }
        if request == .parameters, code == 401, message == "Wrong database encryption key" {
            return .parameterDatabaseKey
        }
        if request == .phone, code == 400 {
            // AuthManager.cpp и ClientJson.cpp закреплённой ревизии.
            switch message {
            case "Call to setAuthenticationPhoneNumber unexpected",
                 "Cannot set phone number after bot token was entered. You need to log out first",
                 "Another authorization query has started":
                return .phoneState
            case "Phone number can't be empty":
                return .phoneInvalid
            case "Strings must be encoded in UTF-8":
                return .phoneRequest
            default:
                if message.hasPrefix(requestParseErrorPrefix) { return .phoneRequest }
            }
        }

        // Точные RPC-маркеры из core.telegram.org/method/auth.sendCode и
        // auth.resendCode (SEND_CODE_UNAVAILABLE), а также локальная ошибка AuthManager.
        switch message {
        case "UPDATE_APP_TO_LOGIN", "Application update is needed to log in": return .loginUpdateRequired
        case "API_ID_INVALID": return .loginAPIIDInvalid
        case "API_ID_PUBLISHED_FLOOD": return .loginAPIIDPublished
        case "AUTH_RESTART": return .authRestartRequired
        case "PHONE_NUMBER_INVALID": return .phoneInvalid
        case "PHONE_NUMBER_BANNED": return .phoneBanned
        case "PHONE_NUMBER_OCCUPIED": return .phoneOccupied
        case "PHONE_NUMBER_APP_SIGNUP_FORBIDDEN": return .phoneSignupForbidden
        case "PHONE_PASSWORD_PROTECTED": return .phonePasswordProtected
        case "SEND_CODE_UNAVAILABLE", "SMS_CODE_CREATE_FAILED": return .phoneCodeUnavailable
        case "PHONE_NUMBER_FLOOD", "PHONE_PASSWORD_FLOOD": return .rateLimited
        case "EMAIL_INVALID", "EMAIL_NOT_ALLOWED", "Email address must be non-empty": return .emailInvalid
        case "PHONE_CODE_INVALID", "PHONE_CODE_EMPTY", "CODE_INVALID", "Code must be non-empty": return .codeInvalid
        case "PHONE_CODE_EXPIRED", "EMAIL_VERIFY_EXPIRED": return .codeExpired
        case "PASSWORD_HASH_INVALID": return .passwordInvalid
        case "AUTH_KEY_UNREGISTERED", "AUTH_KEY_INVALID", "SESSION_REVOKED",
             "USER_DEACTIVATED", "USER_DEACTIVATED_BAN":
            return .unauthorized
        default: break
        }
        if message.range(of: #"\AAUTH_RESTART_[0-9]+\z"#, options: .regularExpression) != nil {
            return .authRestartRequired
        }
        if message.range(of: #"\A(?:FLOOD_WAIT_|Too Many Requests: retry after )[0-9]+\z"#,
                         options: .regularExpression) != nil {
            return .rateLimited
        }
        switch code {
        case 420, 429: return .rateLimited
        case 500, 502, 503: return .serverUnavailable
        case 0: return .network
        default: return .unknown
        }
    }

    private static let requestParseErrorPrefix = "Failed to parse JSON object as TDLib request: "

    /// Сообщения локальной инициализации из Td.cpp, TdDb.cpp, ClientJson.cpp и FileFd.cpp закреплённой ревизии.
    /// Для ошибок пути и файла совпадают только фиксированные части сообщения.
    private static func classifyParameters(_ message: String) -> TelegramErrorCategory {
        switch message {
        case "Valid api_id must be provided. Can be obtained at https://my.telegram.org":
            return .parameterApiID
        case "Valid api_hash must be provided. Can be obtained at https://my.telegram.org":
            return .parameterApiHash
        case "Strings must be encoded in UTF-8", "System language code must be non-empty",
             "Device model must be non-empty", "Application version must be non-empty":
            return .parameterMetadata
        case "Unexpected setTdlibParameters":
            return .parameterState
        default:
            break
        }
        if message.hasPrefix(requestParseErrorPrefix) { return .parameterRequest }
        if message.hasPrefix("Can't init database in the directory \"") { return .parameterDatabaseDirectory }
        if message.hasPrefix("Can't init files directory \"") { return .parameterFilesDirectory }
        if message.hasPrefix("Can't lock file \""),
           message.hasSuffix("because it is already in use by current program")
            || message.hasSuffix("because it is already in use; check for another program instance running") {
            return .parameterDatabaseLocked
        }
        if message.hasPrefix("File \""), message.contains(".binlog\" can't be ") { return .parameterDatabaseFile }
        return .unknown
    }
}

/// Состояние соединения TDLib, очищенное от деталей. UI показывает только эту
/// категорию; вложенные поля `state` (включая возможные адреса/задержки) не читаются.
enum ConnectionState: String, Equatable {
    case waitingForNetwork
    case connecting
    case updating
    case ready
    case unknown

    var title: String {
        switch self {
        case .waitingForNetwork: return "ожидание сети"
        case .connecting: return "подключение"
        case .updating: return "обновление данных"
        case .ready: return "соединение готово"
        case .unknown: return "неизвестное состояние (детали скрыты)"
        }
    }

    static func from(_ state: [String: Any]) -> ConnectionState {
        switch TDJSON.string(state, "@type") ?? "" {
        case "connectionStateWaitingForNetwork": return .waitingForNetwork
        case "connectionStateConnecting", "connectionStateConnectingToProxy": return .connecting
        case "connectionStateUpdating": return .updating
        case "connectionStateReady": return .ready
        default: return .unknown
        }
    }
}

/// Тайм-аут ожидания ответа TDLib. Инъекция нужна тестам: реальное ожидание
/// не должно замедлять проверки, а автоповтор запрещён в любом случае.
protocol AuthTimeoutScheduling: AnyObject {
    func schedule(after seconds: Double, _ action: @escaping () -> Void) -> UUID
    func cancel(_ token: UUID)
}

/// Планировщик по умолчанию: срабатывает в serial-очереди сессии.
final class DispatchAuthTimeoutScheduler: AuthTimeoutScheduling {
    private let queue: DispatchQueue
    private var items: [UUID: DispatchWorkItem] = [:]

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func schedule(after seconds: Double, _ action: @escaping () -> Void) -> UUID {
        let token = UUID()
        let item = DispatchWorkItem { [weak self] in
            self?.items.removeValue(forKey: token)
            action()
        }
        items[token] = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
        return token
    }

    func cancel(_ token: UUID) {
        items.removeValue(forKey: token)?.cancel()
    }
}
