import Foundation

/// Секрет, введённый пользователем в UI. Никогда не пишется в лог и не сохраняется на диск.
/// `description`/`debugDescription` всегда замаскированы; открытое значение доступно только
/// через `revealed` в момент сборки конкретного JSON-запроса TDLib (в памяти).
struct SecretString {
    private let revealedValue: String

    init(_ value: String) {
        self.revealedValue = value
    }

    var revealed: String { revealedValue }

    var isEmpty: Bool { revealedValue.isEmpty }

    func withRevealed(_ body: (String) -> Void) {
        body(revealedValue)
    }
}

extension SecretString: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "‹redacted›" }
    var debugDescription: String { "‹redacted›" }
}

/// Маскировка диагностического текста. Используется только для сообщений, которые
/// теоретически могут прийти от TDLib (например, текст ошибки) — но не для запросов.
enum Redaction {
    private static let sensitiveKeys = [
        "api_hash", "phone_number", "phone", "email_address", "code", "password",
        "database_encryption_key", "encryption_key", "api_id"
    ]

    static func scrub(_ text: String) -> String {
        var output = text
        // "key":"value" или "key": value — маскируем значение чувствительного ключа.
        for key in sensitiveKeys {
            let patterns = [
                "\"\(key)\"\\s*:\\s*\"[^\"]*\"",
                "\"\(key)\"\\s*:\\s*-?[0-9]+"
            ]
            for pattern in patterns {
                if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                    let range = NSRange(output.startIndex..., in: output)
                    output = regex.stringByReplacingMatches(
                        in: output, range: range, withTemplate: "\"\(key)\":\"‹redacted›\""
                    )
                }
            }
        }
        return output
    }
}
