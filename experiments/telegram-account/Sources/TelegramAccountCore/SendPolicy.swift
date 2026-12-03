import Foundation

/// Одно ручное отправление. Цель должна быть показана в UI, пользователь должен
/// явно нажать кнопку. Автоматической пересылки и повторных отправок нет.
struct SendGate {
    private(set) var targetShown: Bool
    private(set) var used: Bool = false

    init(targetShown: Bool = false) {
        self.targetShown = targetShown
    }

    mutating func showTarget() {
        targetShown = true
    }

    /// Единственный путь к sendMessage. `userConfirmed` выставляется только экшеном кнопки UI.
    mutating func claim(userConfirmed: Bool) -> Bool {
        guard targetShown, userConfirmed, !used else { return false }
        used = true
        return true
    }
}

/// Только безопасные события для лога/UI — никаких текстов сообщений и секретов.
enum SafeEvent: Equatable {
    case libraryLoaded(String)
    case clientCreated
    /// Стартовое updateOption(name="version") — приходит до авторизации,
    /// НЕ является ответом на наш getOption.
    case startupOptionVersion(String)
    /// Настоящий ответ на getOption, сопоставленный по @extra (если придёт).
    case optionVersionResponse(String)
    case authStep(AuthStep)
    /// Запрос авторизации отправлен и ожидает ответа TDLib; повтор блокируется.
    case authPending(AuthRequestKind, timeoutSeconds: Int)
    case parameterInputRejected(TelegramErrorCategory)
    case phoneInputRejected
    /// TDLib сменил состояние авторизации — запрос принят.
    case authSucceeded(AuthRequestKind)
    /// Ошибка, сопоставленная с текущим запросом по `@extra`.
    case authFailed(AuthRequestKind, TelegramErrorCategory, Int)
    /// Ответ не пришёл за отведённое время. Автоповтор не выполняется.
    case authTimedOut(AuthRequestKind)
    /// Повторное нажатие, пока предыдущий запрос ещё ожидает ответа.
    case authDuplicateIgnored(AuthRequestKind)
    /// Запрос не отправлен: текущий шаг авторизации уже другой.
    case authWrongStepIgnored(AuthRequestKind)
    /// Поздний ответ на предыдущую попытку: текущий шаг не перезаписывается.
    case authLateResultIgnored(AuthRequestKind)
    /// Ошибка вне текущего коррелированного запроса (например, без `@extra`).
    case unexpectedError(TelegramErrorCategory, Int)
    /// Очищенное состояние соединения TDLib.
    case connectionState(ConnectionState)
    case groupsCount(Int)
    case chatSelected(Int)
    case manualSendClaimed
    case manualSendRejected
    case readerStopped
    case error

    var line: String {
        switch self {
        case .libraryLoaded(let path): return "TDLib загружен: \(path)"
        case .clientCreated: return "TDLib-клиент создан"
        case .startupOptionVersion(let value): return "updateOption(version)=\(value): стартовое обновление, не ответ getOption"
        case .optionVersionResponse(let value): return "getOption(version) response=\(value): ответ с совпавшим @extra"
        case .authStep(let step): return "auth: \(step.rawValue)"
        case .authPending(let kind, let seconds):
            return "Запрос «\(kind.title)» отправлен; ждём ответ TDLib до \(seconds) с. Автоповтор не выполняется"
        case .parameterInputRejected(let category):
            return "Параметры TDLib не отправлены: \(category.title)"
        case .phoneInputRejected:
            return "Номер не отправлен. Введите +, код страны и номер без пробелов (от 2 до 15 цифр)"
        case .authSucceeded(let kind):
            return "TDLib принял шаг «\(kind.title)»: получено новое состояние авторизации"
        case .authFailed(let kind, let category, let code):
            return "Ошибка на шаге «\(kind.title)»: \(category.title) (код \(code))"
        case .authTimedOut(let kind):
            return "Нет ответа TDLib на шаг «\(kind.title)» за отведённое время. Автоповтор не выполнялся; можно повторить вручную"
        case .authDuplicateIgnored(let kind):
            return "Повторное нажатие на шаге «\(kind.title)» проигнорировано: запрос уже ожидает ответа"
        case .authWrongStepIgnored(let kind):
            return "Запрос «\(kind.title)» не отправлен: текущий шаг авторизации уже другой"
        case .authLateResultIgnored(let kind):
            return "Поздний ответ на попытку по шагу «\(kind.title)» проигнорирован: текущий шаг не перезаписан"
        case .unexpectedError(let category, let code):
            return "Ошибка TDLib вне текущего запроса: \(category.title) (код \(code)); текст сообщения не показывается"
        case .connectionState(let state):
            return "Соединение TDLib: \(state.title)"
        case .groupsCount(let count): return "групп в списке: \(count)"
        case .chatSelected(let index): return "выбрана группа #\(index)"
        case .manualSendClaimed: return "ручная отправка разрешена (1 раз)"
        case .manualSendRejected: return "отправка отклонена политикой"
        case .readerStopped: return "читающий поток остановлен"
        case .error: return "ошибка (без деталей, содержащих секреты)"
        }
    }
}
