import Foundation

/// Минимальный сериализатор JSON для запросов TDLib.
/// Отличает секретные строки от обычных: `secret` попадает только в выходной буфер
/// (память), но не может быть случайно выведена через `description` или Codable.
enum JSONValue {
    case string(String)
    case secret(SecretString)
    case int(Int)
    case bool(Bool)
    case bytes(Data)
    case null
    case array([JSONValue])
    case object([(String, JSONValue)])

    var serialized: String {
        switch self {
        case .string(let value):
            return escape(value)
        case .secret(let value):
            return escape(value.revealed)
        case .int(let value):
            return String(value)
        case .bool(let value):
            return value ? "true" : "false"
        case .null:
            return "null"
        case .bytes(let value):
            return escape(value.base64EncodedString())
        case .array(let values):
            return "[" + values.map(\.serialized).joined(separator: ",") + "]"
        case .object(let fields):
            let body = fields.map { escape($0.0) + ":" + $0.1.serialized }.joined(separator: ",")
            return "{" + body + "}"
        }
    }

    private func escape(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}

enum TDJSON {
    static func object(_ fields: [(String, JSONValue)]) -> String {
        JSONValue.object(fields).serialized
    }

    static func parse(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data),
              let object = value as? [String: Any]
        else { return nil }
        return object
    }

    static func string(_ object: [String: Any], _ key: String) -> String? {
        object[key] as? String
    }

    static func bool(_ object: [String: Any], _ key: String) -> Bool? {
        object[key] as? Bool
    }

    /// TDLib передаёт int64 в JSON строкой; int32 и int53 — числом. Поддерживаем оба вида.
    static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let text = value as? String { return Int64(text) }
        return nil
    }

    static func child(_ object: [String: Any], _ key: String) -> [String: Any]? {
        object[key] as? [String: Any]
    }
}
