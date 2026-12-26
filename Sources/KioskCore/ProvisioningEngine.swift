import Foundation

public enum ProvisioningEngine {
    private static let componentPattern = #"[\w.]+/[\w.$]+"#

    public static func componentName(_ value: String) throws -> String {
        let parts = value.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw ProvisioningError("Invalid component name: \(value)")
        }
        let package = String(parts[0])
        let cls = String(parts[1])
        return package + "/" + (cls.hasPrefix(".") ? package + cls : cls)
    }

    public static func ownerComponent(from output: String) throws -> String? {
        guard RegexHelper.contains(#"Device Policy Manager|Device Owner:"#, in: output, options: [.caseInsensitive]) else {
            throw ProvisioningError("Could not parse device-owner state.")
        }
        let blocks = RegexHelper.allMatches(
            #"^\s*Device Owner:\s*\n((?:[ \t]+[^\n]*\n?)+)"#,
            in: output,
            options: [.caseInsensitive, .anchorsMatchLines]
        )
        if blocks.isEmpty {
            if RegexHelper.contains(#"Device Owner:"#, in: output) {
                throw ProvisioningError("Unrecognized device-owner record.")
            }
            return nil
        }
        if blocks.count != 1 {
            throw ProvisioningError("Ambiguous device-owner records.")
        }
        let block = blocks[0][1]
        guard let adminMatch = RegexHelper.firstMatch(#"admin=ComponentInfo\{("# + componentPattern + #")\}"#, in: block),
              let userMatch = RegexHelper.firstMatch(#"User ID:\s*(\d+)"#, in: block),
              userMatch[1] == "0" else {
            throw ProvisioningError("Device owner could not be verified for user 0.")
        }
        return try componentName(adminMatch[1])
    }

    public static func protectedPackages(on device: AdbDevice) throws -> Set<String> {
        var packages = Set<String>()
        for setting in ["default_input_method", "enabled_accessibility_services"] {
            let value = try device.output(["shell", "settings", "get", "secure", setting])
            packages.formUnion(PackagePolicy.componentPackages(from: value))
        }
        return packages
    }

    public static func verifyRequiredPackages(on device: AdbDevice) throws {
        for package in PackagePolicy.requiredPackages.sorted() {
            let dump = try device.output(["shell", "dumpsys", "package", package])
            guard let userMatch = RegexHelper.firstMatch(
                #"^\s*User 0:\s*(.*)$"#,
                in: dump,
                options: [.anchorsMatchLines]
            ) else {
                throw ProvisioningError("Required package \(package) is absent, disabled, hidden or suspended.")
            }
            let userLine = userMatch[1]
            let requiredPatterns = [
                #"\binstalled=true\b"#,
                #"\bhidden=false\b"#,
                #"\bsuspended=false\b"#,
                #"\benabled=[01](?:\s|$)"#
            ]
            for pattern in requiredPatterns {
                if !RegexHelper.contains(pattern, in: userLine) {
                    throw ProvisioningError("Required package \(package) is absent, disabled, hidden or suspended.")
                }
            }
        }
    }

    public static func verifyOwner(on device: AdbDevice) throws {
        let policy = try device.output(["shell", "dumpsys", "device_policy"])
        let owner = try ownerComponent(from: policy)
        let expected = try componentName(KioskConstants.adminReceiver)
        if owner != expected {
            throw ProvisioningError("The exact kiosk receiver is not device owner for user 0.")
        }
    }

    public static func verifyHome(on device: AdbDevice) throws {
        let output = try device.output([
            "shell", "cmd", "package", "resolve-activity", "--brief", "--user", "0",
            "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME"
        ])
        let matches = RegexHelper.allMatches(
            #"^\s*("# + componentPattern + #")\s*$"#,
            in: output,
            options: [.anchorsMatchLines]
        )
        guard matches.count == 1,
              try componentName(matches[0][1]) == KioskConstants.homeActivity else {
            throw ProvisioningError("The kiosk launcher is not the resolved Home activity for user 0.")
        }
    }

    /// Fallback for Android 16+ where `mLockTaskFeatures` moved from `dumpsys activity activities`
    /// into `dumpsys device_policy` under `User 0:` -> `DefaultPolicyKey lockTask` -> `Resolved Policy (...)`.
    public static func devicePolicyLockTaskFlagsZero(policyOutput: String) -> Bool {
        guard !policyOutput.isEmpty else { return false }
        let userMatches = RegexHelper.allMatches(
            #"^([ \t]*)User 0:[ \t]*$"#,
            in: policyOutput,
            options: [.anchorsMatchLines]
        )
        guard !userMatches.isEmpty else { return false }

        let regex = RegexHelper.compile(#"^([ \t]*)User 0:[ \t]*$"#, options: [.anchorsMatchLines])
        let fullRange = NSRange(policyOutput.startIndex..<policyOutput.endIndex, in: policyOutput)
        let nsMatches = regex.matches(in: policyOutput, options: [], range: fullRange)

        for nsMatch in nsMatches {
            guard let indentRange = Range(nsMatch.range(at: 1), in: policyOutput),
                  let matchRange = Range(nsMatch.range, in: policyOutput) else {
                continue
            }
            let indent = policyOutput[indentRange].count
            let tail = String(policyOutput[matchRange.upperBound...])
            var blockLines: [String] = []
            for lineSub in tail.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" }) {
                let line = String(lineSub)
                let stripped = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !stripped.isEmpty {
                    let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" }).count
                    if leadingSpaces <= indent {
                        break
                    }
                }
                blockLines.append(line)
            }
            let block = blockLines.joined(separator: "\n")
            if let resolved = RegexHelper.firstMatch(
                #"DefaultPolicyKey lockTask\b.*?Resolved Policy \([^)]+\):\s*\n[ \t]*LockTaskPolicy \{mPackages=\s*([^;]+);\s*mFlags=\s*0\s*\}"#,
                in: block,
                options: [.dotMatchesLineSeparators]
            ), resolved.count > 1 {
                let packages = Set(
                    resolved[1]
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                )
                if packages == KioskConstants.lockPackages {
                    return true
                }
            }
        }
        return false
    }

    public static func verifyLockTask(activityOutput: String, policyOutput: String = "") throws {
        guard let packagesBlock = RegexHelper.firstMatch(
            #"mLockTaskPackages \(userId:packages\)=\s*\n((?:[ \t]+u\d+:\[[^\n]*\]\s*\n?)+)"#,
            in: activityOutput
        ),
              let userPackages = RegexHelper.firstMatch(
                #"^\s*u0:\[([^\]]*)\]"#,
                in: packagesBlock[1],
                options: [.anchorsMatchLines]
              ) else {
            throw ProvisioningError("User 0 lock-task packages are missing, unexpected or unrecognized.")
        }

        let allowed = Set(
            userPackages[1]
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        if allowed != KioskConstants.lockPackages {
            throw ProvisioningError("User 0 lock-task packages are missing, unexpected or unrecognized.")
        }

        if let featuresBlock = RegexHelper.firstMatch(
            #"mLockTaskFeatures \(userId:flags\)=\s*\n((?:[ \t]+u\d+:[^\n]+\n?)+)"#,
            in: activityOutput
        ) {
            if !RegexHelper.contains(#"^\s*u0:0\s*$"#, in: featuresBlock[1], options: [.anchorsMatchLines]) {
                throw ProvisioningError("User 0 lock-task features are not verified as disabled.")
            }
        } else if !devicePolicyLockTaskFlagsZero(policyOutput: policyOutput) {
            throw ProvisioningError("User 0 lock-task features are not verified as disabled.")
        }

        if !RegexHelper.contains(#"\bmLockTaskModeState=LOCKED\b"#, in: activityOutput) {
            throw ProvisioningError("Managed lock task is not active (screen pinning does not qualify).")
        }

        guard let tasksBlock = RegexHelper.firstMatch(
            #"mLockTaskModeTasks=\s*\n(.*?)(?=\n\s*mLockTaskPackages|\z)"#,
            in: activityOutput,
            options: [.dotMatchesLineSeparators]
        ),
              RegexHelper.contains(
                #"\b"# + NSRegularExpression.escapedPattern(for: KioskConstants.packageName) + #"(?:/|\s|\})"#,
                in: tasksBlock[1]
              ) else {
            throw ProvisioningError("The kiosk package was not found in active locked tasks.")
        }

        let escapedHome = NSRegularExpression.escapedPattern(for: KioskConstants.homeActivity)
        if !RegexHelper.contains(#"(?:topResumedActivity|mResumedActivity)[^\n]*"# + escapedHome, in: activityOutput) {
            throw ProvisioningError("The kiosk Home activity is not resumed; unlock the test tablet and retry.")
        }
    }

    public static func verifyRestrictions(userOutput: String) throws {
        guard let userRange = RegexHelper.firstMatchRange(
            #"^[ \t]*UserInfo\{0:[^\n]*\n"#,
            in: userOutput,
            options: [.anchorsMatchLines]
        ) else {
            throw ProvisioningError("User 0 restrictions could not be inspected.")
        }
        let afterUser0 = String(userOutput[userRange.upperBound...])
        let block: String
        if let nextUserRange = RegexHelper.firstMatchRange(
            #"^[ \t]*UserInfo\{\d+:"#,
            in: afterUser0,
            options: [.anchorsMatchLines]
        ) {
            block = String(afterUser0[..<nextUserRange.lowerBound])
        } else {
            block = afterUser0
        }

        var enabled = Set<String>()
        if let effectiveRange = RegexHelper.firstMatchRange(
            #"^([ \t]*)Effective restrictions:[ \t]*$"#,
            in: block,
            options: [.anchorsMatchLines]
        ),
           let effectiveMatch = RegexHelper.firstMatch(
            #"^([ \t]*)Effective restrictions:[ \t]*$"#,
            in: block,
            options: [.anchorsMatchLines]
           ) {
            let indentation = effectiveMatch[1].count
            let tail = String(block[effectiveRange.upperBound...])
            for lineSub in tail.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" }) {
                let line = String(lineSub)
                if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }
                let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" }).count
                if leadingSpaces <= indentation {
                    break
                }
                if let restrictionMatch = RegexHelper.fullMatch(#"\s*(no_[a-z_]+)(?:=true)?\s*"#, in: line),
                   restrictionMatch.count > 1 {
                    enabled.insert(restrictionMatch[1])
                }
            }
        }

        let missing = KioskConstants.requiredRestrictions.subtracting(enabled).sorted()
        if !missing.isEmpty {
            throw ProvisioningError(
                "Required user restrictions are missing or unrecognized: \(missing.joined(separator: ", "))"
            )
        }
    }

    private static func readLockTaskPolicyFallback(on device: AdbDevice, activityState: String) throws -> String {
        if RegexHelper.contains(#"mLockTaskFeatures \(userId:flags\)="#, in: activityState) {
            return ""
        }
        return try device.output(["shell", "dumpsys", "device_policy"])
    }

    public static func verifySetup(on device: AdbDevice) throws {
        try device.requirePrimaryUser()
        try verifyOwner(on: device)
        try verifyHome(on: device)
        try verifyRequiredPackages(on: device)
        let userOutput = try device.output(["shell", "dumpsys", "user"])
        try verifyRestrictions(userOutput: userOutput)
        let activityState = try device.output(["shell", "dumpsys", "activity", "activities"])
        let policyState = try readLockTaskPolicyFallback(on: device, activityState: activityState)
        try verifyLockTask(activityOutput: activityState, policyOutput: policyState)
    }

    public static func setup(
        device: AdbDevice,
        apkPath: String,
        statePath: URL,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        log: (String) -> Void = { _ in }
    ) throws {
        var isDirectory: ObjCBool = false
        guard !apkPath.isEmpty,
              FileManager.default.fileExists(atPath: apkPath, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw ProvisioningError("APK missing. Provide a reviewed APK with --apk or KIOSK_RELEASE_APK.")
        }

        let resolvedApkPath = URL(fileURLWithPath: apkPath).standardizedFileURL.resolvingSymlinksInPath().path
        log("Selected tablet: \(device.serial)")
        try device.requirePrimaryUser()

        let owner = try ownerComponent(from: device.output(["shell", "dumpsys", "device_policy"]))
        let expectedAdmin = try componentName(KioskConstants.adminReceiver)
        if let owner, owner != expectedAdmin {
            throw ProvisioningError("Another device owner is installed: \(owner). No migration or wipe attempted.")
        }

        log("[1/5] Installing the selected APK...")
        let installOutput = try device.output(["install", "-r", resolvedApkPath], timeout: 120)
        if !RegexHelper.contains(#"^Success\s*$"#, in: installOutput, options: [.anchorsMatchLines]) {
            throw ProvisioningError("Install did not confirm success; setup stopped.")
        }

        log("[2/5] Verifying device ownership...")
        if owner == nil {
            try device.run(["shell", "dpm", "set-device-owner", "--user", "0", KioskConstants.adminReceiver])
        }
        try verifyOwner(on: device)
        try verifyRequiredPackages(on: device)

        log("[3/5] Applying the reviewed optional-package policy...")
        let launchers = try device.output([
            "shell", "pm", "query-activities", "--brief", "--user", "0",
            "-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER"
        ])
        let protected = try protectedPackages(on: device)
        let result = try PackagePolicy.applyPackagePolicy(
            adbRunner: { args in device.runRaw(args) },
            statePath: statePath,
            deviceID: device.serial,
            discoveredLauncherPackages: PackagePolicy.launcherPackages(from: launchers),
            protectedPackages: protected
        )
        if !result.failures.isEmpty {
            throw ProvisioningError("Package changes failed verification: \(result.failures.joined(separator: ", "))")
        }
        try verifyRequiredPackages(on: device)

        log("[4/5] Setting Home and applying device-owner policy...")
        try device.run(["shell", "cmd", "package", "set-home-activity", "--user", "0", KioskConstants.homeActivity])
        try verifyHome(on: device)
        try device.run(["shell", "am", "start", "-W", "--user", "0", "-n", KioskConstants.homeActivity])

        log("[5/5] Verifying owner, Home, packages and active managed lock task...")
        // Policy application / startLockTask cross Binder asynchronously.
        // Device reads stay OUTSIDE the do/catch so a disconnect fails immediately on attempt 1.
        for attempt in 0..<5 {
            let activityState = try device.output(["shell", "dumpsys", "activity", "activities"])
            let policyState = try readLockTaskPolicyFallback(on: device, activityState: activityState)
            do {
                try verifyLockTask(activityOutput: activityState, policyOutput: policyState)
                break
            } catch let error as ProvisioningError {
                if attempt == 4 {
                    throw error
                }
                sleep(0.5)
            }
        }

        try verifySetup(on: device)
        log("Setup verified on \(device.serial).")
    }

    public static func exitKiosk(on device: AdbDevice) throws {
        try device.run(["shell", "am", "force-stop", "--user", "0", KioskConstants.packageName])
        let output = try device.output(["shell", "dumpsys", "activity", "activities"])
        if !RegexHelper.contains(#"\bmLockTaskModeState=NONE\b"#, in: output) {
            throw ProvisioningError(
                "Stop requested, but exit from lock task is unconfirmed. Device-owner policy remains installed."
            )
        }
    }

    public static func restore(device: AdbDevice, statePath: URL) throws -> PolicyResult {
        try device.requirePrimaryUser()
        let result = try PackagePolicy.restorePackagePolicy(
            adbRunner: { args in device.runRaw(args) },
            statePath: statePath,
            deviceID: device.serial
        )
        if !result.failures.isEmpty {
            throw ProvisioningError("Restoration failed: \(result.failures.joined(separator: ", "))")
        }
        return result
    }

    public static func factoryReset(on device: AdbDevice) throws {
        try device.run(["shell", "recovery", "--wipe_data"])
    }
}
