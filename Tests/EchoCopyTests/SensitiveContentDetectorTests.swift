import XCTest
@testable import EchoCopy

final class SensitiveContentDetectorTests: XCTestCase {
    func testDetectsCommonPasswords() {
        let passwords = [
            "Tr0ub4dor&3",
            "P@ssw0rd123",
            "Summer2025!",
            "k9$mP2!xQ7vL",
            "pass1234!",
            "xK9mP2qL7vN4",
            "r8k3m9p2x5w7",
            "MyPass!@#",
            "aB3$cD4%"
        ]

        for password in passwords {
            XCTAssertTrue(
                SensitiveContentDetector.isPotentialPassword(password),
                "Expected '\(password)' to be detected as a potential password"
            )
        }
    }

    func testDetectsTokensKeysAndExplicitAssignments() {
        let secrets = [
            "ghp" + "_1234567890abcdef1234567890abcdef1234",
            "sk-" + "proj-1234567890abcdefghijklmnopqrstuvwxyz",
            "sk_" + "live_" + "51N1234567890abcdef123456",
            "xoxb" + "-123456789012-123456789012-abcdefghijklmnop",
            "AKIA" + "IOSFODNN7EXAMPLE",
            "AIza" + "SyD-1234567890abcdef1234567890abcdef",
            "Bearer " + "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9" + ".eyJzdWIiOiIxMjM0NTY3ODkwIn0" + ".dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
            "-----BEGIN RSA " + "PRIVATE KEY-----\nMIIEpAIBAAKCAQEA\n-----END RSA " + "PRIVATE KEY-----",
            "password: my-secret-value",
            "api_key=abcdef123456",
            "https://admin:s3cr3tPass@example.com/dashboard"
        ]

        for secret in secrets {
            XCTAssertTrue(
                SensitiveContentDetector.isPotentialPassword(secret),
                "Expected secret to be detected: \(secret)"
            )
        }
    }

    func testIgnoresOrdinaryNonPasswordClipboardText() {
        let ordinaryValues = [
            "Hello world, this is a normal sentence!",
            "https://github.com/conman777/EchoCopy",
            "user.name@example.com",
            "/Users/conordart/Developer/EchoCopy/App.swift",
            "Sources/EchoCopy/App.swift",
            "550e8400-e29b-41d4-a716-446655440000",
            "be5539dcc268cacb933a4ac9d447b95a80586db1",
            "v1.0.7-beta.1",
            "2026-11-26T13:23:15Z",
            "com.apple.Safari",
            "com.1password.1password",
            "ClipboardHistoryController",
            "my_variable_name_2",
            "some-css-class-name",
            "1Password",
            "EchoCopy2024",
            "iPhone15Pro",
            "short1!",
            "123456789012"
        ]

        for value in ordinaryValues {
            XCTAssertFalse(
                SensitiveContentDetector.isPotentialPassword(value),
                "Did not expect '\(value)' to be flagged as a password"
            )
        }
    }

    func testClipboardItemRespectsContentType() {
        let textPassword = ClipboardItem(content: "Tr0ub4dor&3", contentType: .text)
        XCTAssertTrue(textPassword.isPotentialPassword)

        let credURL = ClipboardItem(content: "https://user:s3cr3t@example.com", contentType: .url)
        XCTAssertTrue(credURL.isPotentialPassword)

        let normalURL = ClipboardItem(content: "https://example.com/aB3$cD4%", contentType: .url)
        XCTAssertFalse(normalURL.isPotentialPassword)

        let fileItem = ClipboardItem(content: "/tmp/Tr0ub4dor&3.txt", contentType: .file, filename: "Tr0ub4dor&3.txt")
        XCTAssertFalse(fileItem.isPotentialPassword)

        let imageItem = ClipboardItem(content: "", contentType: .image, filename: "Screenshot.png")
        XCTAssertFalse(imageItem.isPotentialPassword)
    }
}
