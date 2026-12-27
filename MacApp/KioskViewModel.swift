import AppKit
import Foundation
import KioskCore
import SwiftUI

enum StatusKind: Equatable {
    case neutral
    case connected
    case selectNeeded
    case verified
    case error
}

struct AlertItem: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

enum ActiveSheet: Identifiable {
    case remoteIntro
    case remoteToken
    case remoteQRCode(token: String)

    var id: String {
        switch self {
        case .remoteIntro: return "remoteIntro"
        case .remoteToken: return "remoteToken"
        case .remoteQRCode(let token): return "remoteQRCode:\(token)"
        }
    }
}

@MainActor
final class KioskViewModel: ObservableObject {
    @Published var devices: [DeviceRow] = []
    @Published var selectedSerial: String = ""
    @Published var statusTitle: String = "Checking..."
    @Published var statusDetail: String = ""
    @Published var statusKind: StatusKind = .neutral
    @Published var isBusy: Bool = false
    @Published var logLines: [String] = []
    @Published var isDarkMode: Bool = false
    @Published var isAccessibilityMode: Bool = false
    @Published var isFullscreen: Bool = false
    @Published var apkDisplayName: String = "Not configured"
    @Published var apkVerifiedSummary: String = ""

    @Published var resultAlert: AlertItem?
    @Published var activeSheet: ActiveSheet?
    @Published var showRestoreConfirm: Bool = false
    @Published var showRemoteResetConfirm: Bool = false
    @Published var showFactoryResetStep1: Bool = false
    @Published var showFactoryResetStep2: Bool = false
    @Published var pendingEnrollmentToken: String = ""

    let resourcePaths: ResourcePaths
    let statePath: URL
    private let client: AdbClient

    init() {
        let env = ProcessInfo.processInfo.environment
        let resolved = BundleResources.resolveResourcePaths(environment: env)
        self.resourcePaths = resolved
        self.client = AdbClient(executable: resolved.adbPath)

        var stateURL = PackagePolicy.defaultStatePath()
        #if DEBUG
        if let testState = env["KIOSK_TEST_STATE_PATH"], !testState.isEmpty {
            stateURL = URL(fileURLWithPath: testState)
        }
        #endif
        self.statePath = stateURL

        if !resolved.apkPath.isEmpty {
            self.apkDisplayName = URL(fileURLWithPath: resolved.apkPath).lastPathComponent
        }

        inspectApkBanner()
        refreshDevices()
    }

    var readyDevices: [DeviceRow] {
        devices.filter { $0.state == "device" }
    }

    var logText: String {
        logLines.joined(separator: "\n")
    }

    func appendLog(_ message: String) {
        logLines.append(message)
    }

    func clearLog() {
        logLines.removeAll()
    }

    func copyLog() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(logText, forType: .string)
        appendLog("Log copied to clipboard.")
    }

    private func inspectApkBanner() {
        let path = resourcePaths.apkPath
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
            apkVerifiedSummary = "APK missing"
            return
        }
        Task.detached(priority: .utility) {
            do {
                let summary = try DexInspector.inspectApkDex(apkURL: URL(fileURLWithPath: path))
                let shortHash = String(summary.sha256.prefix(12))
                await MainActor.run {
                    self.apkVerifiedSummary = "DEX verified • \(shortHash)…"
                }
            } catch {
                await MainActor.run {
                    self.apkVerifiedSummary = "APK check failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private func beginOperation() -> Bool {
        if isBusy {
            appendLog("An operation is already running. Wait for its result.")
            return false
        }
        isBusy = true
        return true
    }

    func refreshDevices() {
        guard beginOperation() else { return }
        let client = self.client
        Task.detached(priority: .userInitiated) {
            do {
                let rows = try client.devices()
                await MainActor.run {
                    self.applyDeviceList(rows)
                    self.isBusy = false
                }
            } catch {
                await MainActor.run {
                    self.devices = []
                    self.selectedSerial = ""
                    self.statusTitle = "ADB discovery failed"
                    self.statusDetail = error.localizedDescription
                    self.statusKind = .error
                    self.appendLog("Refresh failed: \(error.localizedDescription)")
                    self.resultAlert = AlertItem(title: "Operation Failed", message: error.localizedDescription)
                    self.isBusy = false
                }
            }
        }
    }

    private func applyDeviceList(_ rows: [DeviceRow]) {
        devices = rows
        let ready = rows.filter { $0.state == "device" }.map(\.serial)
        if !ready.contains(selectedSerial) {
            selectedSerial = ready.count == 1 ? ready[0] : ""
        }
        let detail = rows.map { "\($0.serial): \($0.state)" }.joined(separator: "; ")
        if ready.count > 1 {
            statusTitle = "Select a tablet"
            statusKind = .selectNeeded
        } else if ready.count == 1 {
            statusTitle = "Tablet connected"
            statusKind = .connected
        } else {
            statusTitle = "No authorized tablet"
            statusKind = .neutral
        }
        statusDetail = detail.isEmpty ? "Connect USB and accept the debugging prompt." : detail
    }

    private func runWithSelectedDevice(
        action: String,
        operation: @escaping @Sendable (AdbDevice, @escaping @Sendable (String) -> Void) async throws -> String
    ) {
        guard beginOperation() else { return }
        let serialArg: String? = selectedSerial.isEmpty ? nil : selectedSerial
        let client = self.client

        Task.detached(priority: .userInitiated) {
            do {
                let device = try client.select(serial: serialArg)
                await MainActor.run {
                    self.appendLog("\(action): selected tablet \(device.serial)")
                }
                let completionMessage = try await operation(device) { line in
                    Task { @MainActor in
                        self.appendLog(line)
                    }
                }
                await MainActor.run {
                    if !completionMessage.isEmpty {
                        self.appendLog(completionMessage)
                    }
                    self.isBusy = false
                }
            } catch {
                await MainActor.run {
                    self.appendLog("\(action) failed: \(error.localizedDescription)")
                    self.statusTitle = "\(action) failed"
                    self.statusDetail = error.localizedDescription
                    self.statusKind = .error
                    self.resultAlert = AlertItem(
                        title: "\(action) Failed",
                        message: "\(error.localizedDescription)\n\nDevice changes may be partial. Inspect before retrying."
                    )
                    self.isBusy = false
                }
            }
        }
    }

    func setupKiosk() {
        let apkPath = resourcePaths.apkPath
        let statePath = self.statePath
        runWithSelectedDevice(action: "Setup") { device, log in
            try ProvisioningEngine.setup(device: device, apkPath: apkPath, statePath: statePath, log: log)
            await MainActor.run {
                self.statusTitle = "Setup verified"
                self.statusDetail = device.serial
                self.statusKind = .verified
                self.resultAlert = AlertItem(
                    title: "Setup Complete",
                    message: "Owner, Home, required apps and active managed lock task verified on \(device.serial)."
                )
            }
            return ""
        }
    }

    func verifyKiosk() {
        runWithSelectedDevice(action: "Verification") { device, _ in
            try ProvisioningEngine.verifySetup(on: device)
            await MainActor.run {
                self.statusTitle = "Setup verified"
                self.statusDetail = device.serial
                self.statusKind = .verified
                self.resultAlert = AlertItem(
                    title: "Verification Passed",
                    message: "All kiosk invariants verified on \(device.serial)."
                )
            }
            return "Verification passed on \(device.serial)."
        }
    }

    func exitKiosk() {
        runWithSelectedDevice(action: "Exit") { device, _ in
            try ProvisioningEngine.exitKiosk(on: device)
            await MainActor.run {
                self.statusTitle = "Kiosk exited"
                self.statusDetail = device.serial
                self.statusKind = .connected
                self.resultAlert = AlertItem(
                    title: "Kiosk Exited",
                    message: "Lock task is inactive on \(device.serial). Device-owner policy remains installed."
                )
            }
            return "Lock task exit verified on \(device.serial). Device-owner policy remains installed."
        }
    }

    func requestRestoreChanges() {
        guard !isBusy else { return }
        showRestoreConfirm = true
    }

    func confirmRestoreChanges() {
        let statePath = self.statePath
        runWithSelectedDevice(action: "Restore") { device, _ in
            let result = try ProvisioningEngine.restore(device: device, statePath: statePath)
            let count = result.changed.count
            await MainActor.run {
                self.resultAlert = AlertItem(
                    title: "Setup Changes Restored",
                    message: "Restored \(count) setup change(s) on \(device.serial)."
                )
            }
            return "Restored \(count) setup change(s) on \(device.serial)."
        }
    }

    func beginRemoteManagement() {
        guard !isBusy else { return }
        guard !selectedSerial.isEmpty else {
            resultAlert = AlertItem(
                title: "Select Tablet",
                message: "Select the target serial before enrollment."
            )
            return
        }
        activeSheet = .remoteIntro
    }

    func openEnterpriseConsole() {
        appendLog("=== REMOTE MANAGEMENT SETUP ===")
        appendLog("Opening Google Android Enterprise console...")
        if let url = URL(string: KioskConstants.remoteConsoleURL) {
            NSWorkspace.shared.open(url)
        }
    }

    func advanceToTokenEntry() {
        pendingEnrollmentToken = ""
        activeSheet = .remoteToken
    }

    func submitRemoteToken(_ rawToken: String) {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            resultAlert = AlertItem(
                title: "Token Required",
                message: "Paste a valid enrollment token before continuing."
            )
            return
        }
        pendingEnrollmentToken = trimmed
        appendLog("Enrollment token received.")
        activeSheet = nil
        showRemoteResetConfirm = true
    }

    func confirmRemoteResetAndShowQR() {
        let token = pendingEnrollmentToken
        runWithSelectedDevice(action: "Enrollment reset") { device, _ in
            try ProvisioningEngine.factoryReset(on: device)
            await MainActor.run {
                self.activeSheet = .remoteQRCode(token: token)
            }
            return "Reset request accepted on \(device.serial); completion is unconfirmed."
        }
    }

    func requestFactoryReset() {
        guard !isBusy else { return }
        guard !selectedSerial.isEmpty else {
            resultAlert = AlertItem(
                title: "Select Tablet",
                message: "Select and verify the target serial before requesting a reset."
            )
            return
        }
        showFactoryResetStep1 = true
    }

    func confirmFactoryResetStep1() {
        showFactoryResetStep2 = true
    }

    func confirmFactoryResetFinal() {
        runWithSelectedDevice(action: "Reset") { device, _ in
            try ProvisioningEngine.factoryReset(on: device)
            await MainActor.run {
                self.resultAlert = AlertItem(
                    title: "Reset Requested",
                    message: "Request accepted on \(device.serial). Verify completion on the tablet."
                )
            }
            return "Reset request accepted on \(device.serial); completion is unconfirmed."
        }
    }

    func toggleDarkMode() {
        isDarkMode.toggle()
        appendLog("Dark mode \(isDarkMode ? "on" : "off")")
    }

    func toggleAccessibilityMode() {
        isAccessibilityMode.toggle()
        appendLog("Accessibility mode \(isAccessibilityMode ? "on" : "off") — larger text + high contrast")
    }

    func toggleFullscreen() {
        if let window = NSApp.keyWindow ?? NSApp.windows.first {
            window.toggleFullScreen(nil)
            isFullscreen.toggle()
            appendLog(isFullscreen ? "Fullscreen toggled" : "Fullscreen exited")
        }
    }
}
