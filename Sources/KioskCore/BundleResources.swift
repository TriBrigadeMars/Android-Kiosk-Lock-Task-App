import Foundation

public struct ResourcePaths: Equatable, Sendable {
    public let resourceRoot: URL
    public let adbPath: String
    public let apkPath: String
    public let isBundledApp: Bool

    public init(resourceRoot: URL, adbPath: String, apkPath: String, isBundledApp: Bool) {
        self.resourceRoot = resourceRoot
        self.adbPath = adbPath
        self.apkPath = apkPath
        self.isBundledApp = isBundledApp
    }
}

public struct BundleCheckReport: Codable, Equatable, Sendable {
    public let status: String
    public let resourceRoot: String?
    public let apkSHA256: String?
    public let adbVersion: String?
    public let platform: String?
    public let architecture: String?
    public let frozen: Bool?
    public let dexComponentsVerified: Bool?
    public let dexClassCount: Int?
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case status
        case resourceRoot = "resource_root"
        case apkSHA256 = "apk_sha256"
        case adbVersion = "adb_version"
        case platform
        case architecture
        case frozen
        case dexComponentsVerified = "dex_components_verified"
        case dexClassCount = "dex_class_count"
        case error
    }

    public static func pass(
        resourceRoot: String,
        apkSHA256: String,
        adbVersion: String,
        dexClassCount: Int
    ) -> BundleCheckReport {
        BundleCheckReport(
            status: "PASS",
            resourceRoot: resourceRoot,
            apkSHA256: apkSHA256,
            adbVersion: adbVersion,
            platform: ProcessInfo.processInfo.operatingSystemVersionString,
            architecture: currentArchitecture(),
            frozen: true,
            dexComponentsVerified: true,
            dexClassCount: dexClassCount,
            error: nil
        )
    }

    public static func fail(_ message: String) -> BundleCheckReport {
        BundleCheckReport(
            status: "FAIL",
            resourceRoot: nil,
            apkSHA256: nil,
            adbVersion: nil,
            platform: nil,
            architecture: nil,
            frozen: nil,
            dexComponentsVerified: nil,
            dexClassCount: nil,
            error: message
        )
    }

    private static func currentArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }
}

public enum BundleResources {
    #if DEBUG
    public static let defaultAllowDebugOverrides = true
    #else
    public static let defaultAllowDebugOverrides = false
    #endif

    public static func resolveResourcePaths(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        allowDebugOverrides: Bool = defaultAllowDebugOverrides
    ) -> ResourcePaths {
        let isBundledApp = bundle.bundleURL.pathExtension == "app"

        if isBundledApp {
            let root = bundle.resourceURL ?? bundle.bundleURL
                .appendingPathComponent("Contents", isDirectory: true)
                .appendingPathComponent("Resources", isDirectory: true)
            var adbPath = root
                .appendingPathComponent("platform-tools", isDirectory: true)
                .appendingPathComponent("adb", isDirectory: false)
                .path
            var apkPath = root
                .appendingPathComponent(KioskConstants.bundledApkFilename, isDirectory: false)
                .path

            #if DEBUG
            if allowDebugOverrides {
                if let testAdb = environment["KIOSK_TEST_ADB_PATH"], !testAdb.isEmpty {
                    adbPath = testAdb
                }
                if let testApk = environment["KIOSK_TEST_APK_PATH"], !testApk.isEmpty {
                    apkPath = testApk
                } else if let releaseApk = environment["KIOSK_RELEASE_APK"], !releaseApk.isEmpty {
                    apkPath = releaseApk
                }
            }
            #endif

            return ResourcePaths(resourceRoot: root, adbPath: adbPath, apkPath: apkPath, isBundledApp: true)
        }

        let cwdRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        var adbPath = cwdRoot
            .appendingPathComponent("platform-tools", isDirectory: true)
            .appendingPathComponent("adb", isDirectory: false)
            .path
        var apkPath = environment["KIOSK_RELEASE_APK"] ?? ""

        #if DEBUG
        if allowDebugOverrides {
            if let testAdb = environment["KIOSK_TEST_ADB_PATH"], !testAdb.isEmpty {
                adbPath = testAdb
            }
            if let testApk = environment["KIOSK_TEST_APK_PATH"], !testApk.isEmpty {
                apkPath = testApk
            }
        }
        #endif

        return ResourcePaths(resourceRoot: cwdRoot, adbPath: adbPath, apkPath: apkPath, isBundledApp: false)
    }

    public static func isPathContained(filePath: String, within containerURL: URL) -> Bool {
        let resolvedFile = URL(fileURLWithPath: filePath).standardizedFileURL.resolvingSymlinksInPath().path
        let resolvedContainer = containerURL.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = resolvedContainer.hasSuffix("/") ? resolvedContainer : resolvedContainer + "/"
        return resolvedFile.hasPrefix(prefix)
    }

    public static func checkBundle(
        expectedSHA256: String,
        bundle: Bundle = .main,
        runner: CommandRunning = SystemProcessRunner()
    ) throws -> BundleCheckReport {
        guard bundle.bundleURL.pathExtension == "app" else {
            throw BundleResourceError("Bundle verification requires the packaged .app application")
        }

        // Strict containment: NEVER honor environment overrides during bundle acceptance check.
        let paths = resolveResourcePaths(bundle: bundle, environment: [:], allowDebugOverrides: false)
        let contentsContainer = bundle.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)

        for candidate in [paths.adbPath, paths.apkPath] {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue else {
                throw BundleResourceError("Missing or empty bundled resource: \(candidate)")
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: candidate)
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            guard size > 0 else {
                throw BundleResourceError("Missing or empty bundled resource: \(candidate)")
            }
            guard isPathContained(filePath: candidate, within: contentsContainer) else {
                throw BundleResourceError("Resource resolves outside the frozen bundle: \(candidate)")
            }
        }

        let apkURL = URL(fileURLWithPath: paths.apkPath)
        let apkData = try Data(contentsOf: apkURL)
        let actualDigest = DexInspector.sha256Hex(of: apkData)
        guard actualDigest.caseInsensitiveCompare(expectedSHA256) == .orderedSame else {
            throw BundleResourceError("Bundled APK SHA-256 differs from the verified packaging input")
        }

        let dexSummary = try DexInspector.inspectApkDex(apkURL: apkURL)

        // Execute ONLY `adb version` — never start the server or contact a tablet.
        let result = runner.run(executable: paths.adbPath, arguments: ["version"], timeout: 15)
        guard result.exitCode == 0 else {
            throw BundleResourceError("Bundled ADB failed to execute: \(result.stderr.isEmpty ? result.stdout : result.stderr)")
        }
        guard result.stdout.contains("Android Debug Bridge version ") else {
            throw BundleResourceError("Bundled ADB did not report its version")
        }

        return BundleCheckReport.pass(
            resourceRoot: paths.resourceRoot.path,
            apkSHA256: actualDigest,
            adbVersion: result.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            dexClassCount: dexSummary.classCount
        )
    }

    public static func runCheckBundleCLI(
        arguments: [String],
        bundle: Bundle = .main,
        runner: CommandRunning = SystemProcessRunner()
    ) -> Int32 {
        var expectedSHA = ""
        var reportPath = ""

        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--expected-apk-sha256", idx + 1 < arguments.count {
                expectedSHA = arguments[idx + 1]
                idx += 2
            } else if arg == "--report", idx + 1 < arguments.count {
                reportPath = arguments[idx + 1]
                idx += 2
            } else {
                idx += 1
            }
        }

        let report: BundleCheckReport
        if expectedSHA.isEmpty || reportPath.isEmpty {
            report = .fail("Usage: --check-bundle --expected-apk-sha256 <HEX> --report <PATH>")
        } else {
            do {
                report = try checkBundle(expectedSHA256: expectedSHA, bundle: bundle, runner: runner)
            } catch {
                report = .fail(error.localizedDescription)
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report) {
            var out = data
            out.append(0x0A)
            if !reportPath.isEmpty {
                let reportURL = URL(fileURLWithPath: reportPath)
                try? FileManager.default.createDirectory(
                    at: reportURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? out.write(to: reportURL, options: [.atomic])
            }
            FileHandle.standardOutput.write(out)
        }
        return report.status == "PASS" ? 0 : 1
    }
}
