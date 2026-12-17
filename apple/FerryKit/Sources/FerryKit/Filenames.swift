import Foundation

public enum FilenamePlanner {
    private static let reservedNames: Set<String> = [
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"
    ]

    public static func sanitized(_ rawName: String) -> String {
        let replaced = rawName.map { character -> Character in
            let scalarValue = character.unicodeScalars.first?.value ?? 0
            if scalarValue < 32 || "<>:\"/\\|?*".contains(character) {
                return "_"
            }
            return character
        }

        var value = String(replaced).trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasPrefix(".") {
            value.removeFirst()
        }
        while value.hasSuffix(".") || value.hasSuffix(" ") {
            value.removeLast()
        }
        if value.isEmpty || value == "." || value == ".." {
            return "未命名文件"
        }

        let baseName = String(value.split(separator: ".", maxSplits: 1).first ?? "")
        if reservedNames.contains(baseName.uppercased()) {
            value = "_" + value
        }
        if value.utf8.count > 200 {
            let parts = splitExtension(value)
            let suffix = parts.suffix.utf8.count <= 32 ? parts.suffix : ""
            let budget = 200 - suffix.utf8.count
            var stem = ""
            for character in parts.stem {
                let piece = String(character)
                if stem.utf8.count + piece.utf8.count > budget {
                    break
                }
                stem.append(character)
            }
            value = stem.isEmpty ? "未命名文件" : stem + suffix
        }
        return value
    }

    public static func uniqueName(_ rawName: String, existing: Set<String>) -> String {
        let name = sanitized(rawName)
        let normalizedExisting = Set(existing.map { normalizeForComparison($0) })
        guard !normalizedExisting.contains(normalizeForComparison(name)) else {
            let parts = splitExtension(name)
            var sequence = 1
            while true {
                let candidate = "\(parts.stem) (\(sequence))\(parts.suffix)"
                if !normalizedExisting.contains(normalizeForComparison(candidate)) {
                    return candidate
                }
                sequence += 1
            }
        }
        return name
    }

    private static func splitExtension(_ name: String) -> (stem: String, suffix: String) {
        guard let dotIndex = name.lastIndex(of: "."), dotIndex != name.startIndex else {
            return (name, "")
        }
        return (
            String(name[..<dotIndex]),
            String(name[dotIndex...])
        )
    }

    private static func normalizeForComparison(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.lowercased()
    }
}
