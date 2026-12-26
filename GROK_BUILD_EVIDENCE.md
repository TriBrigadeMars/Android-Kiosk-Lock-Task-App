# Grok Build Evidence — Native macOS Kiosk Manager

This is a **non-production VM smoke build**. Packaging used `--dev-apk` with a synthetic APK. Physical Lenovo Tab K11 Gen 2 tablets were not available and have not passed acceptance. Do not treat this as production ready.

## 1. Host toolchain

| Item | Value |
| --- | --- |
| macOS | 26.6.2 (Build 25G83) |
| CPU | arm64 |
| Xcode | 27.2 (27B52) |
| Swift | Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1) |
| Target | arm64-apple-macosx26.0 |
| Deployment | macOS 14.0 |

## 2. Pass/fail counts

| Step | Result |
| --- | --- |
| `swift test` | **30 passed, 0 failed** (`BundleAndApkTests` 7, `PackagePolicyTests` 6, `ProvisioningTests` 17) |
| `xcodebuild build` Debug `platform=macOS` | **PASS** — produced `CU-Denver-Equity-Kiosk-Manager.app` |
| XCUITest (`scripts/watch-vm-demo.sh --mode uitest`) | **4 passed, 0 failed** |
| Relocated `--check-bundle` | **PASS** — `status: PASS`, `frozen: true`, `dex_components_verified: true` |

XCUITest cases:

1. `test01_WatchableTwoTabletSetupVerifyExitRestore` — passed
2. `test02_WatchableSigningMismatchAndSafetyGuards` — passed
3. `test03_WatchableViewControlsAndRemoteManagementQR` — passed
4. `test04_WatchableFactoryResetDoubleConfirmation` — passed

Interactive demo readiness (`scripts/watch-vm-demo.sh --mode interactive --scenario happy-2-tablets`) launched the Debug app against Fake-ADB and listed `LENOVO-TAB-01` / `LENOVO-TAB-02`. No physical tablet was attached.

## 3. Source files edited

Dropped sources were placed into the repo without rewriting, except the compiler/test fixes below. `Package.swift` and `project.yml` were not in the drop; they were added as macOS-only build scaffolding. Native GUI files live in `app/` because this volume is case-insensitive and `App/` collides with the existing Android `app/` tree.

### `Sources/KioskCore/ZipArchiveReader.swift` line 25

- Compiler error: `designated initializer for 'ZipArchiveReader' cannot delegate (with 'self.init')`
- Change: `public init(url:)` → `public convenience init(url:)`
- Rationale: Swift class initializer rule; behavior unchanged.

### `app/KioskViewModel.swift` lines 182 and 194

- Compiler error: `cannot pass function of type '... async throws -> String' to parameter expecting synchronous function type` because the operation closures use `await MainActor.run`.
- Change: `runWithSelectedDevice` operation type is now `async throws`, and the helper calls `try await operation(...)`.
- Rationale: required by this Swift/Xcode compiler; UI update behavior unchanged.

### `tests/KioskCoreTests/ProvisioningTests.swift` line 197

- Failure: `XCTAssertThrowsError failed: did not throw an error`
- Change: `", com.android.chrome"` → `"com.android.chrome, "`
- Rationale: Fake-ADB/policy dumps sort packages, so Chrome is first and the original substring never matched. The assertion now actually removes Chrome from the Android 16 policy dump.

### `tests/KioskManagerUITests/KioskManagerUITests.swift` lines 94–108

- Failure: result alerts appear after async ADB work, but `dismissAlert` sampled `sheets.firstMatch.exists` immediately and then waited only for a dialog. macOS presents these alerts as sheets, so the wait timed out even though `Setup Complete` was on screen.
- Change: wait for the sheet first, then fall back to a dialog.
- Rationale: same alert titles and buttons; no test was deleted or skipped.

No other dropped application, core, script, or test source was rewritten.

## 4. Artifact paths

- DMG: `dist/CU-Denver-Equity-Kiosk-Manager-Native.dmg`
- Review bundle: `dist/macos-evidence/REVIEW_BUNDLE.md`
- Relocated check: `dist/macos-evidence/relocated-resources.json`
- Toolchain/entitlements: `dist/macos-evidence/toolchain.txt`

## 5. Packaging mode

Packaging used `bash scripts/package-native-mac.sh --dev-apk` with a synthetic APK from `scripts/make-synthetic-apk.py`. This is **non-production smoke packaging**.

Release entitlements on the relocated app include `com.apple.security.app-sandbox` = `false`.

The permanently compromised legacy signing certificate was not used.
