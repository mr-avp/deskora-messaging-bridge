import Foundation

/// The settings window tabs. The two transports (Telegram account and Telegram
/// bot) share a single "Bridge" tab whose content follows the persisted mode
/// selected in Settings; the inactive mode never gets its own tab.
enum AppSection: String, CaseIterable, Identifiable, Codable {
    case bridge
    case settings, journal, help

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bridge: return L10n.text("bridge")
        case .settings: return L10n.text("settings")
        case .journal: return L10n.text("journal")
        case .help: return L10n.text("help")
        }
    }
}

enum SettingsPane: String, Identifiable {
    case connections = "connections"
    case automation = "automation"
    case telegram = "telegram"
    case experimental = "experimental"
    case status = "status"

    static let allCases: [SettingsPane] = [.status, .connections, .telegram, .automation, .experimental]

    var id: String { rawValue }
    var title: String {
        switch self {
        case .connections: return L10n.text("connections")
        case .automation: return L10n.text("automation")
        case .telegram: return L10n.text("telegram_bot")
        case .experimental: return L10n.text("experiment_2_routes")
        case .status: return L10n.text("bridge_controls")
        }
    }

    /// Compact label for the fixed 400pt menu pane. The segmented control used
    /// to overflow the pane whenever the long experimental title was present;
    /// the full title stays in each pane's heading and in accessibility labels.
    var tabTitle: String {
        switch self {
        case .connections: return L10n.text("conn")
        case .automation: return L10n.text("auto")
        case .telegram: return L10n.text("bot")
        case .experimental: return L10n.text("exp")
        case .status: return L10n.text("bridge")
        }
    }
}

enum AppMetadata {
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }

    static var bundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? "local.messaging-bridge"
    }
}

typealias AppVersion = AppMetadata
typealias BundleInfo = AppMetadata
typealias AppInfo = AppMetadata
typealias SettingsSection = AppSection
typealias MainSection = AppSection
typealias AppTab = AppSection
typealias SettingsTab = AppSection
