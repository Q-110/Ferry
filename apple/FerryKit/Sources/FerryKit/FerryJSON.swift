import Foundation

public enum FerryJSON {
    public static func encoder() -> JSONEncoder {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            guard let date = FerryDate.parse(value) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "无法解析 UTC 时间"
                )
            }
            return date
        }
        return decoder
    }
}

public enum FerryDate {
    public static func parse(_ value: String) -> Date? {
        let normalized = normalizeFraction(value)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: normalized.value), normalized.hasFraction {
            return date
        }

        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: strippedFraction(value))
    }

    private static func normalizeFraction(_ value: String) -> (value: String, hasFraction: Bool) {
        guard let dotIndex = value.firstIndex(of: ".") else {
            return (value, false)
        }

        let fractionStart = value.index(after: dotIndex)
        var cursor = fractionStart
        while cursor < value.endIndex, value[cursor].isNumber {
            cursor = value.index(after: cursor)
        }
        let digitCount = value.distance(from: fractionStart, to: cursor)
        guard digitCount > 0 else {
            return (value, false)
        }
        if digitCount < 3 {
            let padding = String(repeating: "0", count: 3 - digitCount)
            return (
                String(value[..<cursor]) + padding + String(value[cursor...]),
                true
            )
        }
        guard digitCount > 3 else {
            return (value, true)
        }

        let shortenedEnd = value.index(fractionStart, offsetBy: 3)
        return (String(value[..<shortenedEnd]) + String(value[cursor...]), true)
    }

    private static func strippedFraction(_ value: String) -> String {
        guard let dotIndex = value.firstIndex(of: ".") else {
            return value
        }
        var cursor = value.index(after: dotIndex)
        while cursor < value.endIndex, value[cursor].isNumber {
            cursor = value.index(after: cursor)
        }
        return String(value[..<dotIndex]) + String(value[cursor...])
    }
}
