import Foundation

public enum AccountSessionV2 {
    public static let keychainService = "telegram-account-spike-v2"
    public static let keychainAccount = "tdlib-database-encryption-key"
    public static let standaloneBundleID = "local.mr-avp.telegram-account-spike-v2"
    public static var databaseExists: Bool {
        FileManager.default.fileExists(atPath: SessionDirectory.database.path)
    }
}

/// Сессия TDLib лежит вне репозитория, в собственном Application Support с правами 0700.
/// Используется достаночно для обоих режимов: `local.mr-avp.telegram-account-spike-v2`.
enum SessionDirectory {
    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TelegramAccountSpike-v2", isDirectory: true)
    }

    static var database: URL {
        root.appendingPathComponent("tdlib", isDirectory: true)
    }

    @discardableResult
    static func prepare() throws -> String {
        let home = NSHomeDirectory()
        guard database.path.hasPrefix(home + "/Library/Application Support/") else {
            throw SpikeError.session("неожиданный каталог сессии")
        }
        let manager = FileManager.default
        for url in [root, database] {
            try manager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [
                .posixPermissions: 0o700
            ])
            var attributes = try manager.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  url.resolvingSymlinksInPath() == url.standardizedFileURL else {
                throw SpikeError.session("каталог новой сессии перенаправлен")
            }
            if (attributes[.posixPermissions] as? NSNumber)?.intValue != 0o700 {
                try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
                attributes = try manager.attributesOfItem(atPath: url.path)
            }
            guard (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700 else {
                throw SpikeError.session("не удалось выставить 0700 для \(url.path)")
            }
        }
        return database.path
    }
}
