import Foundation

/// Heuristic detector for text that looks like a password, API key, or secret
/// token so EchoCopy can blur it in the UI by default.
enum SensitiveContentDetector {
    private static let knownSecretPrefixes: [String] = [
        "ghp_",
        "gho_",
        "ghu_",
        "ghs_",
        "ghr_",
        "github_pat_",
        "glpat-",
        "sk-proj-",
        "sk-ant-",
        "sk_live_",
        "sk_test_",
        "rk_live_",
        "rk_test_",
        "pk_live_",
        "pk_test_",
        "sk-",
        "xoxb-",
        "xoxp-",
        "xoxa-",
        "xoxr-",
        "xoxs-",
        "AIza",
        "npm_",
        "AKIA",
        "ASIA",
        "Bearer "
    ]

    private static let strongPasswordSymbols = Set("!@#$%^&*+=?~`|\\:;\"'<>[]{}()")
    private static let identifierSeparators = Set("_-.")

    static func isPotentialPassword(_ item: ClipboardItem) -> Bool {
        switch item.contentType {
        case .text:
            return isPotentialPassword(item.content)
        case .url:
            return urlContainsCredentials(item.content)
        case .image, .file:
            return false
        }
    }

    static func isPotentialPassword(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if trimmed.contains("-----BEGIN ") && trimmed.contains("PRIVATE KEY-----") {
            return true
        }

        // Remaining checks apply to single-line snippets.
        guard !trimmed.contains(where: \.isNewline) else { return false }

        if matchesKnownSecretPrefix(trimmed) {
            return true
        }

        if isJWT(trimmed) {
            return true
        }

        if matchesExplicitSecretAssignment(trimmed) {
            return true
        }

        if urlContainsCredentials(trimmed) {
            return true
        }

        guard !trimmed.contains(where: \.isWhitespace) else { return false }
        return looksLikePasswordToken(trimmed)
    }

    private static func matchesKnownSecretPrefix(_ value: String) -> Bool {
        for prefix in knownSecretPrefixes {
            guard value.hasPrefix(prefix) else { continue }
            let remainder = value.dropFirst(prefix.count)
            if prefix == "Bearer " {
                return remainder.count >= 16 && !remainder.contains(where: \.isWhitespace)
            }
            if prefix == "AKIA" || prefix == "ASIA" {
                return value.count == 20 && value.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
            }
            if prefix == "sk-" {
                return remainder.count >= 16 && !remainder.contains(where: \.isWhitespace)
            }
            if remainder.count >= 8 && !remainder.contains(where: \.isWhitespace) {
                return true
            }
        }
        return false
    }

    private static func isJWT(_ value: String) -> Bool {
        guard value.hasPrefix("eyJ") else { return false }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        let isBase64URL: (Substring) -> Bool = { part in
            part.count >= 10 && part.allSatisfy { char in
                char.isASCII && (char.isLetter || char.isNumber || char == "-" || char == "_")
            }
        }
        return isBase64URL(parts[0]) && isBase64URL(parts[1]) && isBase64URL(parts[2])
    }

    private static func matchesExplicitSecretAssignment(_ value: String) -> Bool {
        let lower = value.lowercased()
        let keyNames = ["password", "passwd", "passphrase", "pwd", "secret", "secret_key", "api_key", "apikey", "access_token", "auth_token", "client_secret"]
        for key in keyNames {
            for separator in ["=", ":"] {
                let prefix = key + separator
                if lower.hasPrefix(prefix) {
                    let remainder = value.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                    if remainder.count >= 4 {
                        return true
                    }
                }
                let spacedPrefix = key + " " + separator
                if lower.hasPrefix(spacedPrefix) {
                    let remainder = value.dropFirst(spacedPrefix.count).trimmingCharacters(in: .whitespaces)
                    if remainder.count >= 4 {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func urlContainsCredentials(_ value: String) -> Bool {
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              ["http", "https", "ftp", "ftps", "postgres", "postgresql", "mysql", "redis", "mongodb", "mongodb+srv", "amqp", "amqps", "ssh"].contains(scheme),
              let password = url.password,
              !password.isEmpty else {
            return false
        }
        return true
    }

    private static func looksLikePasswordToken(_ token: String) -> Bool {
        guard token.count >= 8 && token.count <= 128 else { return false }

        // Exclude common structured non-password tokens.
        if isExcludedStructuredToken(token) {
            return false
        }

        var hasLower = false
        var hasUpper = false
        var hasDigit = false
        var hasStrongSymbol = false
        var hasAnySymbol = false
        var digitCount = 0

        enum CharCategory { case lower, upper, digit, symbol }
        var lastCategory: CharCategory?
        var categoryTransitions = 0
        var coarseTransitions = 0 // letter vs digit vs symbol
        var lastCoarse: Int?

        for scalar in token.unicodeScalars {
            guard scalar.isASCII, scalar.value >= 33, scalar.value <= 126 else {
                // Non-ASCII printable characters count as symbol/letter diversity
                // only when mixed with ASCII classes; avoid flagging ordinary non-English words.
                if CharacterSet.letters.contains(scalar) {
                    hasLower = true
                } else {
                    hasAnySymbol = true
                }
                continue
            }
            let char = Character(scalar)
            let category: CharCategory
            let coarse: Int
            if scalar.value >= 97 && scalar.value <= 122 {
                hasLower = true
                category = .lower
                coarse = 0
            } else if scalar.value >= 65 && scalar.value <= 90 {
                hasUpper = true
                category = .upper
                coarse = 0
            } else if scalar.value >= 48 && scalar.value <= 57 {
                hasDigit = true
                digitCount += 1
                category = .digit
                coarse = 1
            } else {
                hasAnySymbol = true
                if strongPasswordSymbols.contains(char) {
                    hasStrongSymbol = true
                }
                category = .symbol
                coarse = 2
            }

            if let lastCategory, lastCategory != category {
                categoryTransitions += 1
            }
            if let lastCoarse, lastCoarse != coarse {
                coarseTransitions += 1
            }
            lastCategory = category
            lastCoarse = coarse
        }

        let classCount = [hasLower, hasUpper, hasDigit, hasAnySymbol].filter { $0 }.count
        let entropy = shannonEntropy(token)

        // 4 character classes (upper + lower + digit + symbol)
        if classCount == 4 {
            return true
        }

        // 3 character classes
        if classCount == 3 {
            if hasAnySymbol {
                if hasStrongSymbol {
                    return true
                }
                // Only separator symbols ('_', '-', '.')
                if hasUpper && hasLower {
                    // Avoid flagging Pascal_Case_Name or Foo-Bar.Baz; require enough entropy/complexity.
                    return entropy >= 3.4 && categoryTransitions >= 4
                }
                // e.g. lowercase + digits + '_' (snake_case_2) -> require high entropy & length
                return token.count >= 12 && entropy >= 3.5 && coarseTransitions >= 4
            }

            // Upper + lower + digit (no symbols)
            if isSimpleWordWithDigits(token) {
                return false
            }
            if digitCount >= 2 && (coarseTransitions >= 3 || entropy >= 3.2) {
                return true
            }
            return token.count >= 10 && entropy >= 3.4 && categoryTransitions >= 5
        }

        // 2 character classes: generated alphanumeric or letter+symbol passwords
        if classCount == 2 && token.count >= 12 {
            let hasLetter = hasLower || hasUpper
            if hasLetter && hasDigit {
                return entropy >= 3.3 && coarseTransitions >= 4
            }
            if hasLetter && hasStrongSymbol {
                return entropy >= 3.3 && coarseTransitions >= 3
            }
        }

        return false
    }

    private static func isExcludedStructuredToken(_ token: String) -> Bool {
        let lower = token.lowercased()

        // URLs and schemes
        if lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || lower.hasPrefix("ftp://") || lower.hasPrefix("mailto:")
            || lower.hasPrefix("file://") || lower.hasPrefix("www.") {
            return true
        }

        // File paths
        if token.hasPrefix("/") || token.hasPrefix("~/") || token.hasPrefix("./") || token.hasPrefix("../") {
            return true
        }
        if token.count >= 3,
           let first = token.first, first.isLetter,
           token.dropFirst().hasPrefix(":\\") {
            return true
        }
        // Relative file paths like Sources/EchoCopy/App.swift (slashes, no strong symbols)
        if token.contains("/"),
           !token.contains(where: { strongPasswordSymbols.contains($0) }),
           token.split(separator: "/").count >= 2 {
            return true
        }

        // Email address
        if isEmail(token) {
            return true
        }

        // UUID
        if UUID(uuidString: token) != nil {
            return true
        }

        // Pure hex string (git commit hashes, SHA/MD5 digests)
        if isPureHex(token) {
            return true
        }

        // Semantic version (e.g. v1.2.3, 1.0.7-beta.1)
        if isVersionString(lower) {
            return true
        }

        // ISO-like date/timestamp (e.g. 2026-11-26, 2026-11-26T13:23:15Z)
        if isTimestamp(token) {
            return true
        }

        // Reverse-DNS bundle identifiers or hostnames (e.g. com.apple.Safari, com.1password.1password)
        if isDotSeparatedIdentifier(token) {
            return true
        }

        return false
    }

    private static func isEmail(_ token: String) -> Bool {
        let parts = token.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2,
              !parts[0].isEmpty,
              parts[1].contains("."),
              !parts[1].hasPrefix("."),
              !parts[1].hasSuffix(".") else {
            return false
        }
        let localAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._%+-"))
        let domainAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        return parts[0].unicodeScalars.allSatisfy { localAllowed.contains($0) }
            && parts[1].unicodeScalars.allSatisfy { domainAllowed.contains($0) }
    }

    private static func isPureHex(_ token: String) -> Bool {
        token.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 70)
                || (scalar.value >= 97 && scalar.value <= 102)
        }
    }

    private static func isVersionString(_ lower: String) -> Bool {
        let stripped = lower.hasPrefix("v") ? String(lower.dropFirst()) : lower
        let mainPart = stripped.split(separator: "-", maxSplits: 1).first ?? Substring(stripped)
        let segments = mainPart.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 && segments.count <= 4 else { return false }
        return segments.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    private static func isTimestamp(_ token: String) -> Bool {
        guard token.count >= 8 else { return false }
        let allowed = CharacterSet.decimalDigits.union(CharacterSet(charactersIn: "-:T.Z+"))
        guard token.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        return token.contains("-") || token.contains(":")
    }

    private static func isDotSeparatedIdentifier(_ token: String) -> Bool {
        guard !token.contains(where: { strongPasswordSymbols.contains($0) }) else { return false }
        let segments = token.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return false }
        return segments.allSatisfy { segment in
            !segment.isEmpty && segment.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
    }

    /// Detects ordinary words/brand names with a small number attached, such as
    /// `1Password`, `EchoCopy2024`, or `iPhone15Pro`.
    private static func isSimpleWordWithDigits(_ token: String) -> Bool {
        let chars = Array(token)
        // Leading 1-2 digits followed by a capitalized word (e.g. 1Password)
        var index = 0
        while index < chars.count && chars[index].isNumber { index += 1 }
        if index > 0 && index <= 2 && index < chars.count {
            let rest = chars[index...]
            if rest.first?.isUppercase == true && rest.dropFirst().allSatisfy(\.isLowercase) {
                return true
            }
        }

        // Word(s) followed by 1-4 trailing digits (e.g. EchoCopy2024, Swift5)
        var trailingDigits = 0
        var back = chars.count - 1
        while back >= 0 && chars[back].isNumber {
            trailingDigits += 1
            back -= 1
        }
        if trailingDigits > 0 && trailingDigits <= 4 && back >= 2 {
            let prefix = chars[0...back]
            if prefix.allSatisfy(\.isLetter) {
                return true
            }
        }

        // Single digit run of length 1-2 embedded between two clean words (e.g. iPhone15Pro)
        let digitRuns = token.split(whereSeparator: { !$0.isNumber })
        if digitRuns.count == 1, let run = digitRuns.first, run.count <= 2 {
            let wordRuns = token.split(whereSeparator: { $0.isNumber })
            if wordRuns.count == 2,
               wordRuns.allSatisfy({ $0.count >= 2 && $0.allSatisfy(\.isLetter) }) {
                return true
            }
        }

        return false
    }

    private static func shannonEntropy(_ string: String) -> Double {
        guard !string.isEmpty else { return 0 }
        var counts: [Character: Int] = [:]
        for char in string {
            counts[char, default: 0] += 1
        }
        let total = Double(string.count)
        var entropy = 0.0
        for count in counts.values {
            let probability = Double(count) / total
            entropy -= probability * log2(probability)
        }
        return entropy
    }
}
