import Foundation

/// Состояние авторизации по закреплённому td_api.tl.
/// Содержит только тип шага, без секретов и без ссылок подтверждения.
enum AuthStep: String, Equatable {
    case waitTdlibParameters
    case waitPhoneNumber
    case waitEmailAddress
    case waitEmailCode
    case waitPremiumPurchase
    case waitCode
    case waitPassword
    case waitOtherDeviceConfirmation
    case waitRegistration
    case loggingOut
    case closing
    case ready
    case closed
    case unknown

    var prompt: String {
        switch self {
        case .waitTdlibParameters: return "Введите api_id / api_hash и нажмите «Применить»"
        case .waitPhoneNumber: return "Введите номер телефона и нажмите «Отправить»"
        case .waitEmailAddress: return "Telegram запросил адрес электронной почты для входа"
        case .waitEmailCode: return "Введите код из письма Telegram и нажмите «Отправить»"
        case .waitPremiumPurchase: return "Telegram требует Premium для входа. Оплата в прототипе недоступна"
        case .waitCode: return "Введите код из Telegram и нажмите «Отправить»"
        case .waitPassword: return "Введите пароль 2FA и нажмите «Отправить»"
        case .waitOtherDeviceConfirmation: return "Запрошено подтверждение другим устройством — спайк не поддерживает этот шаг"
        case .waitRegistration: return "Запрошена регистрация — спайк не регистрирует аккаунты"
        case .loggingOut: return "Выполняется выход"
        case .closing: return "TDLib закрывается"
        case .ready: return "Авторизовано"
        case .closed: return "TDLib закрыт"
        case .unknown: return "Неизвестное состояние TDLib"
        }
    }

    /// Какой ввод ожидает UI. `nil` означает, что поле ввода не нужно.
    var inputKind: AuthInput? {
        switch self {
        case .waitPhoneNumber: return .phone
        case .waitEmailAddress: return .emailAddress
        case .waitEmailCode: return .emailCode
        case .waitCode: return .code
        case .waitPassword: return .password
        default: return nil
        }
    }
}

enum AuthInput: Equatable {
    case phone, emailAddress, emailCode, code, password
}

/// Чистая машина состояний: обрабатывает updateAuthorizationState и ничего не отправляет сама.
struct AuthStateMachine {
    private(set) var step: AuthStep = .waitTdlibParameters

    /// Возвращает новый шаг, если он изменился.
    @discardableResult
    mutating func consume(update: [String: Any]) -> AuthStep? {
        guard TDJSON.string(update, "@type") == "updateAuthorizationState",
              let state = TDJSON.child(update, "authorization_state")
        else { return nil }
        let next = Self.step(from: state)
        guard next != step else { return nil }
        step = next
        return next
    }

    static func step(from state: [String: Any]) -> AuthStep {
        let name = TDJSON.string(state, "@type") ?? ""
        switch name {
        case "authorizationStateWaitTdlibParameters": return .waitTdlibParameters
        case "authorizationStateWaitPhoneNumber": return .waitPhoneNumber
        case "authorizationStateWaitCode": return .waitCode
        case "authorizationStateWaitPassword": return .waitPassword
        case "authorizationStateWaitEmailAddress": return .waitEmailAddress
        case "authorizationStateWaitEmailCode": return .waitEmailCode
        case "authorizationStateWaitPremiumPurchase": return .waitPremiumPurchase
        case "authorizationStateWaitOtherDeviceConfirmation": return .waitOtherDeviceConfirmation
        case "authorizationStateWaitRegistration": return .waitRegistration
        case "authorizationStateLoggingOut": return .loggingOut
        case "authorizationStateClosing": return .closing
        case "authorizationStateReady": return .ready
        case "authorizationStateClosed": return .closed
        default: return .unknown
        }
    }
}
