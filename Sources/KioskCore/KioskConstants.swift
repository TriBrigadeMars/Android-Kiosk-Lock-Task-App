import Foundation

public enum KioskConstants {
    public static let packageName = "com.example.webkiosk"
    public static let adminReceiver = "com.example.webkiosk/.KioskDeviceAdminReceiver"
    public static let homeActivity = "com.example.webkiosk/com.example.kiosklauncher.LauncherActivity"
    public static let expectedHomeClass = "com.example.kiosklauncher.LauncherActivity"
    public static let expectedAdminClass = "com.example.webkiosk.KioskDeviceAdminReceiver"

    public static let lockPackages: Set<String> = [
        "com.example.webkiosk",
        "com.android.chrome",
        "com.android.settings"
    ]

    public static let requiredPackages: Set<String> = [
        "com.example.webkiosk",
        "com.android.chrome",
        "com.android.settings",
        "com.google.android.deskclock"
    ]

    public static let reviewedOptionalPackages: Set<String> = [
        "com.google.android.youtube",
        "com.google.android.apps.youtube.music"
    ]

    public static let requiredRestrictions: Set<String> = [
        "no_safe_boot",
        "no_factory_reset",
        "no_usb_file_transfer"
    ]

    /// Permanently compromised legacy signing certificate SHA-256 (see SIGNING.md).
    /// Retained solely so verification gates can explicitly reject it.
    public static let compromisedLegacyCertSHA256 = "ccfbb9fe8d73e37df1361975c65dfa84ab1eb7be48fc31c931b6390c83b6d102"

    public static let bundleIdentifier = "edu.ucdenver.equity-kiosk-manager"
    public static let appProductName = "CU-Denver-Equity-Kiosk-Manager"
    public static let bundledApkFilename = "CU-Denver-Equity-Kiosk.apk"
    public static let stateDirectoryName = "CU-Denver-Equity-Kiosk"
    public static let stateFilename = "package-state.json"
    public static let stateVersion = 1
    public static let remoteConsoleURL = "https://business.android.com/enterprise"
}

public struct ProvisioningError: LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

public struct PackagePolicyError: LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

public struct BundleResourceError: LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

public struct ApkInspectionError: LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

public enum RegexHelper {
    public static func compile(
        _ pattern: String,
        options: NSRegularExpression.Options = []
    ) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            preconditionFailure("Invalid regex pattern '\(pattern)': \(error)")
        }
    }

    public static func contains(
        _ pattern: String,
        in text: String,
        options: NSRegularExpression.Options = []
    ) -> Bool {
        let regex = compile(pattern, options: options)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    public static func firstMatch(
        _ pattern: String,
        in text: String,
        options: NSRegularExpression.Options = []
    ) -> [String]? {
        let regex = compile(pattern, options: options)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else {
            return nil
        }
        return (0..<match.numberOfRanges).map { idx in
            let r = match.range(at: idx)
            guard let swiftRange = Range(r, in: text) else { return "" }
            return String(text[swiftRange])
        }
    }

    public static func firstMatchRange(
        _ pattern: String,
        in text: String,
        options: NSRegularExpression.Options = []
    ) -> Range<String.Index>? {
        let regex = compile(pattern, options: options)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else {
            return nil
        }
        return Range(match.range, in: text)
    }

    public static func allMatches(
        _ pattern: String,
        in text: String,
        options: NSRegularExpression.Options = []
    ) -> [[String]] {
        let regex = compile(pattern, options: options)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: range).map { match in
            (0..<match.numberOfRanges).map { idx in
                let r = match.range(at: idx)
                guard let swiftRange = Range(r, in: text) else { return "" }
                return String(text[swiftRange])
            }
        }
    }

    public static func fullMatch(
        _ pattern: String,
        in text: String,
        options: NSRegularExpression.Options = []
    ) -> [String]? {
        let regex = compile(pattern, options: options)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.range.location == range.location,
              match.range.length == range.length else {
            return nil
        }
        return (0..<match.numberOfRanges).map { idx in
            let r = match.range(at: idx)
            guard let swiftRange = Range(r, in: text) else { return "" }
            return String(text[swiftRange])
        }
    }
}
