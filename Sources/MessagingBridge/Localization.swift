import Foundation
import TelegramAccountCore

enum AppLanguage: String, CaseIterable, Identifiable {
    case ru, en

    private static let preferenceKey = "messaging-bridge.interface-language"

    var id: String { rawValue }
    var selfName: String { self == .ru ? "Русский" : "English" }
    var locale: Locale { Locale(identifier: rawValue) }

    static func load(from defaults: UserDefaults) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .ru
    }

    func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.preferenceKey)
    }
}

struct L10n {
    static let resources: Bundle = {
        if let url = Bundle.main.url(forResource: "MessagingBridge_MessagingBridge", withExtension: "bundle"),
           let bundle = Bundle(url: url) {
            return bundle
        }
        return .module
    }()

    private static let launch = L10n(language: AppLanguage.load(from: .standard))
    @TaskLocal static var override: L10n?
    static var current: L10n { override ?? launch }

    let language: AppLanguage
    let bundle: Bundle

    init(language: AppLanguage, resources: Bundle = L10n.resources) {
        self.language = language
        let url = resources.url(forResource: language.rawValue, withExtension: "lproj")
        bundle = url.flatMap(Bundle.init(url:)) ?? resources
    }

    static func text(_ key: String, _ arguments: Any...) -> String {
        current.render(key, arguments: arguments)
    }

    func render(_ key: String, arguments: [Any] = []) -> String {
        let template = bundle.localizedString(forKey: key, value: nil, table: nil)
        guard !arguments.isEmpty else { return template }
        // Every slot is a positional %@ and all values are bridged as strings.
        // Names and diagnostics containing % or format tokens remain literal.
        return String(format: template, locale: language.locale,
                      arguments: arguments.map { String(describing: $0) as NSString })
    }

    static func date(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .numeric, time: .standard, locale: current.language.locale))
    }

    static func days(_ days: Int) -> String {
        Duration.seconds(days * 86_400).formatted(.units(allowed: [.days], width: .wide)
            .locale(current.language.locale))
    }

    static func bytes(_ count: Int) -> String {
        let style = ByteCountFormatStyle(style: .binary, allowedUnits: .all)
        return Int64(count).formatted(style.locale(current.language.locale))
    }
}

extension BridgeStatus {
    var displayText: String {
        switch self {
        case .clientCreated:
            return L10n.text("auth.clientCreated")
        case .authPending(let kind, let seconds):
            return L10n.text("auth.pending", kind.displayText, seconds)
        case .parameterInputRejected(let category):
            return L10n.text("auth.parametersRejected", category.displayText)
        case .phoneInputRejected:
            return L10n.text("auth.phoneRejected")
        case .authSucceeded(let kind):
            return L10n.text("auth.succeeded", kind.displayText)
        case .authFailed(let kind, let category, let code):
            return L10n.text("auth.failed", kind.displayText, category.displayText, code)
        case .authTimedOut(let kind):
            return L10n.text("auth.timedOut", kind.displayText)
        case .authDuplicateIgnored(let kind):
            return L10n.text("auth.duplicateIgnored", kind.displayText)
        case .authWrongStepIgnored(let kind):
            return L10n.text("auth.wrongStep", kind.displayText)
        case .authLateResultIgnored(let kind):
            return L10n.text("auth.lateResult", kind.displayText)
        case .unexpectedError(let category, let code):
            return L10n.text("auth.unexpectedError", category.displayText, code)
        }
    }
}

private extension AuthRequestKind {
    var displayText: String { L10n.text("auth.request.\(rawValue)") }
}

private extension TelegramErrorCategory {
    var displayText: String { L10n.text("auth.error.\(rawValue)") }
}
