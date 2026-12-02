"""Final code test suite for Area 1: Windows Desktop Installer & Provisioning.

Designed for GPT Sol review and direct execution against:
  https://github.com/oe-marscruz/Android-Kiosk-Lock-Task-App

Drop this file into `tests/test_windows_installer_final.py` and run:
    python -m unittest tests/test_windows_installer_final.py -v

Or run against any checkout path:
    KIOSK_REPO_ROOT=/path/to/repo python -m unittest test_windows_installer_final.py -v

Tests tagged `[DEFECT-W*]` intentionally expose real bugs identified during code
review; they will FAIL on the current `master` commit until remediated and
become permanent regression guards afterward.
"""

from __future__ import annotations

import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock
import zipfile


def _resolve_repo_root() -> Path:
    env_root = os.environ.get("KIOSK_REPO_ROOT")
    if env_root:
        return Path(env_root).resolve()
    here = Path(__file__).resolve()
    for candidate in (here.parent.parent, here.parent):
        if (candidate / "provisioning.py").is_file():
            return candidate
    raise RuntimeError(
        "Could not locate repository root containing provisioning.py. "
        "Place this file in tests/ or set KIOSK_REPO_ROOT."
    )


REPO_ROOT = _resolve_repo_root()
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import bundle_resources  # noqa: E402
import package_policy  # noqa: E402
import provisioning  # noqa: E402


def _load_kiosk_manager_headless():
    """Import kiosk-manager.py with lightweight headless Tk stubs."""
    fake_tk = types.ModuleType("tkinter")
    fake_ttk = types.ModuleType("tkinter.ttk")
    fake_mb = types.ModuleType("tkinter.messagebox")
    fake_st = types.ModuleType("tkinter.scrolledtext")

    class _StubWidget:
        def __init__(self, *args, **kwargs):
            self.config_calls = []
            self.props = dict(kwargs)

        def configure(self, *args, **kwargs):
            if kwargs.get("highlightcolor") == "":
                raise RuntimeError("TclError: unknown color name ''")
            self.config_calls.append((args, kwargs))
            self.props.update(kwargs)

        def title(self, *args, **kwargs):
            pass

        def geometry(self, *args, **kwargs):
            pass

        def minsize(self, *args, **kwargs):
            pass

        def transient(self, *args, **kwargs):
            pass

        def map(self, *args, **kwargs):
            pass

        config = configure

        def pack(self, *args, **kwargs):
            return self

        def grid(self, *args, **kwargs):
            return self

        def bind(self, *args, **kwargs):
            pass

        def destroy(self):
            pass

        def insert(self, *args, **kwargs):
            pass

        def see(self, *args, **kwargs):
            pass

        def winfo_children(self):
            return []

    class _StubVar:
        def __init__(self, value=""):
            self._v = value

        def get(self):
            return self._v

        def set(self, value):
            self._v = value

    fake_tk.Tk = _StubWidget
    fake_tk.Toplevel = _StubWidget
    fake_tk.Frame = _StubWidget
    fake_tk.Label = _StubWidget
    fake_tk.Button = _StubWidget
    fake_tk.Entry = _StubWidget
    fake_tk.StringVar = _StubVar
    fake_tk.END = "end"
    fake_tk.DISABLED = "disabled"
    fake_tk.NORMAL = "normal"

    fake_ttk.Style = _StubWidget
    fake_ttk.Frame = _StubWidget
    fake_ttk.LabelFrame = _StubWidget
    fake_ttk.Button = _StubWidget
    fake_ttk.Combobox = _StubWidget

    fake_mb.askyesno = mock.Mock(return_value=False)
    fake_mb.showerror = mock.Mock()
    fake_mb.showinfo = mock.Mock()
    fake_st.ScrolledText = _StubWidget

    fake_tk.ttk = fake_ttk
    fake_tk.messagebox = fake_mb
    fake_tk.scrolledtext = fake_st

    stub_modules = {
        "tkinter": fake_tk,
        "tkinter.ttk": fake_ttk,
        "tkinter.messagebox": fake_mb,
        "tkinter.scrolledtext": fake_st,
    }
    with mock.patch.dict(sys.modules, stub_modules):
        spec = importlib.util.spec_from_file_location(
            "kiosk_manager_headless", REPO_ROOT / "kiosk-manager.py"
        )
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module, fake_mb


# ---------------------------------------------------------------------------
# 1. package_policy.py — Corruption, Exception Safety & State Atomicity
# ---------------------------------------------------------------------------
class PackagePolicyHardeningTests(unittest.TestCase):
    def test_defect_w1_apply_catches_adb_runner_exception_and_cleans_state(self):
        """[DEFECT-W1] When Device.run raises ProvisioningError during pm disable-user,
        apply_package_policy must record the failure and roll back the persisted state
        entry instead of crashing with a leaked state record.
        """
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / "state.json"

            def raising_runner(cmd: str):
                if "list packages -d" in cmd:
                    return ("", "", 0)
                if "disable-user" in cmd:
                    raise provisioning.ProvisioningError("Failure: permission denied")
                return ("", "", 0)

            result = package_policy.apply_package_policy(
                raising_runner,
                state_path,
                "SERIAL123",
                ["com.google.android.youtube", "com.google.android.apps.youtube.music"],
            )
            self.assertEqual(result.changed, ())
            self.assertEqual(
                set(result.failures),
                {"com.google.android.youtube", "com.google.android.apps.youtube.music"},
            )
            if state_path.exists():
                saved = json.loads(state_path.read_text(encoding="utf-8"))
                self.assertNotIn("SERIAL123", saved.get("devices", {}))

    def test_defect_w1_restore_catches_adb_runner_exception(self):
        """[DEFECT-W1] When Device.run raises ProvisioningError during pm enable,
        restore_package_policy must record the failure and keep the entry for retry
        rather than aborting remaining packages.
        """
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / "state.json"
            state_path.write_text(
                json.dumps(
                    {
                        "version": 1,
                        "devices": {
                            "SERIAL123": {
                                "packages": {
                                    "com.google.android.youtube": "enabled",
                                    "com.google.android.apps.youtube.music": "enabled",
                                }
                            }
                        },
                    }
                ),
                encoding="utf-8",
            )

            def raising_runner(cmd: str):
                if "list packages -d" in cmd:
                    return (
                        "package:com.google.android.youtube\n"
                        "package:com.google.android.apps.youtube.music\n",
                        "",
                        0,
                    )
                if "youtube.music" in cmd:
                    raise provisioning.ProvisioningError("Failure: transient error")
                return ("", "", 0)

            result = package_policy.restore_package_policy(
                raising_runner, state_path, "SERIAL123"
            )
            self.assertIn("com.google.android.apps.youtube.music", result.failures)

    def test_defect_w2_load_state_rejects_non_dict_json_cleanly(self):
        """[DEFECT-W2] Non-object JSON ([], null, 'text') in package-policy-state.json
        must raise PackagePolicyError rather than AttributeError.
        """
        for payload in ("[]", "null", '"corrupted"', "42"):
            with self.subTest(payload=payload), tempfile.TemporaryDirectory() as tmp:
                state_path = Path(tmp) / "state.json"
                state_path.write_text(payload, encoding="utf-8")
                with self.assertRaises(package_policy.PackagePolicyError):
                    package_policy.restore_package_policy(
                        lambda cmd: ("", "", 0), state_path, "SERIAL123"
                    )

    def test_multi_device_state_isolation(self):
        """Restoring Device A must not disturb recorded state for Device B."""
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / "state.json"
            disabled = {"A": set(), "B": set()}

            def make_runner(dev):
                def runner(cmd: str):
                    if "list packages -d" in cmd:
                        return ("\n".join(f"package:{p}" for p in sorted(disabled[dev])), "", 0)
                    if "disable-user" in cmd:
                        disabled[dev].add(cmd.split()[-1])
                        return ("", "", 0)
                    if "pm enable" in cmd:
                        disabled[dev].discard(cmd.split()[-1])
                        return ("", "", 0)
                    return ("", "", 0)

                return runner

            package_policy.apply_package_policy(
                make_runner("A"), state_path, "DEV_A", ["com.google.android.youtube"]
            )
            package_policy.apply_package_policy(
                make_runner("B"), state_path, "DEV_B", ["com.google.android.youtube"]
            )
            package_policy.restore_package_policy(make_runner("A"), state_path, "DEV_A")
            saved = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertNotIn("DEV_A", saved["devices"])
            self.assertIn("DEV_B", saved["devices"])
            self.assertEqual(
                saved["devices"]["DEV_B"]["packages"],
                {"com.google.android.youtube": "enabled"},
            )

    def test_rejects_blank_or_sentinel_device_serial(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / "state.json"
            for bad_serial in ("", "unknown", "null"):
                with self.subTest(serial=bad_serial):
                    with self.assertRaises(package_policy.PackagePolicyError):
                        package_policy.apply_package_policy(
                            lambda cmd: ("", "", 0),
                            state_path,
                            bad_serial,
                            ["com.google.android.youtube"],
                        )


# ---------------------------------------------------------------------------
# 2. provisioning.py — Timeout, Error Regex, Android 15 Fallback & Exit Gates
# ---------------------------------------------------------------------------
class ProvisioningEdgeCaseTests(unittest.TestCase):
    def test_run_command_returns_nonzero_tuple_on_timeout_and_oserror(self):
        with mock.patch(
            "subprocess.run", side_effect=subprocess.TimeoutExpired(["adb"], 5)
        ):
            out, err, rc = provisioning.run_command(["adb", "devices"], timeout=5)
            self.assertEqual((out, rc), ("", 1))
            self.assertIn("timed out", err.lower())

        with mock.patch("subprocess.run", side_effect=FileNotFoundError("adb missing")):
            out, err, rc = provisioning.run_command(["adb", "devices"], timeout=5)
            self.assertEqual((out, rc), ("", 1))
            self.assertIn("adb missing", err)

    def test_device_run_string_tokenization_and_signing_mismatch_guidance(self):
        captured = []

        def fake_runner(args, timeout=30):
            captured.append(args)
            return ("Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: signatures do not match]", "", 1)

        client = provisioning.AdbClient("adb.exe", runner=fake_runner)
        device = provisioning.Device(client, "TAB01")
        with self.assertRaises(provisioning.ProvisioningError) as ctx:
            device.run("install -r kiosk.apk")
        self.assertEqual(captured[0], ["adb.exe", "-s", "TAB01", "install", "-r", "kiosk.apk"])
        self.assertIn("SIGNING.md", str(ctx.exception))

    def test_verify_lock_task_accepts_android15_device_policy_fallback(self):
        """Android 15 omits mLockTaskFeatures in dumpsys activity; verify fallback to
        dumpsys device_policy succeeds when LockTaskPolicy mFlags=0 matches LOCK_PACKAGES.
        """
        activity_out = (
            "mLockTaskModeState=LOCKED\n"
            "mLockTaskModeTasks=\n"
            "  Task{123 #45 type=home A=10123:com.example.webkiosk}\n"
            "mLockTaskPackages (userId:packages)=\n"
            "  u0:[com.example.webkiosk, com.android.chrome, com.android.settings]\n"
            "topResumedActivity=ActivityRecord{abc u0 com.example.webkiosk/com.example.kiosklauncher.LauncherActivity t45}\n"
        )
        policy_out = (
            "  User 0:\n"
            "    DefaultPolicyKey lockTask:\n"
            "      Resolved Policy (DevicePolicy):\n"
            "        LockTaskPolicy {mPackages= com.example.webkiosk, com.android.chrome, com.android.settings; mFlags= 0}\n"
        )
        provisioning.verify_lock_task(activity_out, policy_out)

    def test_verify_lock_task_rejects_screen_pinning_mode(self):
        activity_out = (
            "mLockTaskModeState=PINNED\n"
            "mLockTaskPackages (userId:packages)=\n"
            "  u0:[com.example.webkiosk, com.android.chrome, com.android.settings]\n"
            "mLockTaskFeatures (userId:flags)=\n"
            "  u0:0\n"
        )
        with self.assertRaises(provisioning.ProvisioningError):
            provisioning.verify_lock_task(activity_out)

    def test_verify_restrictions_ignores_secondary_user_restrictions(self):
        """Restrictions enabled only on User 10 must not satisfy User 0 verification."""
        user_dump = (
            "  UserInfo{0:Owner:4c13} serialNo=0\n"
            "    Effective restrictions:\n"
            "      no_safe_boot\n"
            "  UserInfo{10:Guest:400} serialNo=10\n"
            "    Effective restrictions:\n"
            "      no_safe_boot\n"
            "      no_factory_reset\n"
            "      no_usb_file_transfer\n"
        )
        with self.assertRaises(provisioning.ProvisioningError) as ctx:
            provisioning.verify_restrictions(user_dump)
        self.assertIn("no_factory_reset", str(ctx.exception))

    def test_exit_kiosk_fails_if_lock_task_remains_active(self):
        def fake_runner(args, timeout=30):
            if "force-stop" in args:
                return ("", "", 0)
            return ("mLockTaskModeState=LOCKED\n", "", 0)

        client = provisioning.AdbClient("adb.exe", runner=fake_runner)
        device = provisioning.Device(client, "TAB01")
        with self.assertRaises(provisioning.ProvisioningError):
            provisioning.exit_kiosk(device)

    def test_windows_run_command_sets_create_no_window(self):
        """On Windows, provisioning.run_command should pass CREATE_NO_WINDOW
        so the --windowed PyInstaller GUI does not flash console windows per ADB call.
        """
        source = (REPO_ROOT / "provisioning.py").read_text(encoding="utf-8")
        self.assertIn(
            "CREATE_NO_WINDOW",
            source,
            "provisioning.run_command does not suppress console windows on Windows.",
        )


# ---------------------------------------------------------------------------
# 3. bundle_resources.py — Frozen Integrity & Whitespace Robustness
# ---------------------------------------------------------------------------
class BundleResourcesHardeningTests(unittest.TestCase):
    def test_defect_w5_expected_sha256_strips_surrounding_whitespace(self):
        """[DEFECT-W5] check_bundle should tolerate trailing newline/spaces in
        expected_sha256 (common when read from CI outputs or files).
        """
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pt = root / "platform-tools"
            pt.mkdir()
            adb = pt / ("adb.exe" if sys.platform == "win32" else "adb")
            adb.write_bytes(b"fake-adb-binary")
            apk = root / "CU-Denver-Equity-Kiosk.apk"
            with zipfile.ZipFile(apk, "w") as zf:
                zf.writestr("AndroidManifest.xml", b"manifest")
                zf.writestr("classes.dex", b"dex")
            import hashlib

            digest = hashlib.sha256(apk.read_bytes()).hexdigest()
            fake_completed = subprocess.CompletedProcess(
                [str(adb), "version"], 0, stdout="Android Debug Bridge version 1.0.41\n", stderr=""
            )
            with (
                mock.patch.object(sys, "frozen", True, create=True),
                mock.patch.object(sys, "_MEIPASS", str(root), create=True),
                mock.patch("subprocess.run", return_value=fake_completed),
            ):
                report = bundle_resources.check_bundle(f"  {digest.upper()}\n")
                self.assertEqual(report["status"], "PASS")


# ---------------------------------------------------------------------------
# 4. kiosk-manager.py — Headless GUI Logic, Guards & Defect Checks
# ---------------------------------------------------------------------------
class KioskManagerGuiLogicTests(unittest.TestCase):
    def setUp(self):
        self.gui, self.fake_mb = _load_kiosk_manager_headless()

    def _make_stub_app(self):
        app = object.__new__(self.gui.KioskManager)
        app._busy = False
        app.is_dark = False
        app.is_a11y = False
        app.logs = []
        app.log_add = lambda msg: app.logs.append(msg)
        app._ui = lambda fn, *args: fn(*args)
        app.root = self.gui.tk.Tk()
        app.device_var = self.gui.tk.StringVar("TAB01")
        app.header = self.gui.tk.Label()
        app.sub = self.gui.tk.Label()
        app.status_label = self.gui.tk.Label()
        app.status_details = self.gui.tk.Label(fg="#555")
        app.instr = self.gui.tk.Label()
        app.danger_label = self.gui.tk.Label()
        app.log = self.gui.tk.Label()
        app.fs_btn = self.gui.tk.Button()
        app.dark_btn = self.gui.tk.Button()
        app.a11y_btn = self.gui.tk.Button()
        app._all_buttons = [app.fs_btn, app.dark_btn, app.a11y_btn]
        app._tk_widgets = [app.header, app.sub, app.instr, app.danger_label]
        app.style = self.gui.ttk.Style()
        return app

    def test_factory_reset_requires_selected_serial_and_double_confirmation(self):
        app = self._make_stub_app()
        app.device_var.set("")
        app.factory_reset()
        self.fake_mb.showerror.assert_called()

        self.fake_mb.showerror.reset_mock(); self.fake_mb.askyesno.reset_mock()
        app.device_var.set("TAB01")
        self.fake_mb.askyesno.side_effect = [True, False]
        app._with_device = mock.Mock()
        app.factory_reset()
        app._with_device.assert_not_called()

    def test_defect_w3_show_enrollment_qr_handles_missing_pillow_gracefully(self):
        """[DEFECT-W3] If qrcode is installed but PIL.ImageTk is missing,
        show_enrollment_qr must fall back gracefully instead of raising ImportError
        on the UI thread.
        """
        app = self._make_stub_app()
        fake_qrcode = types.ModuleType("qrcode")

        class _FakeImg:
            def save(self, buf, format="PNG"):
                buf.write(b"PNG")

            def resize(self, size):
                return self

        fake_qrcode.make = lambda token: _FakeImg()

        real_import = __import__

        def blocked_pil_import(name, *args, **kwargs):
            if name == "PIL" or name.startswith("PIL."):
                raise ImportError("No module named 'PIL'")
            return real_import(name, *args, **kwargs)

        with (
            mock.patch.dict(sys.modules, {"qrcode": fake_qrcode}),
            mock.patch("builtins.__import__", side_effect=blocked_pil_import),
        ):
            app.show_enrollment_qr("afw#setup-test-token")

    def test_defect_w4_apply_accessibility_disable_does_not_fail_with_empty_focus_color(self):
        """[DEFECT-W4] Disabling accessibility mode sets focus_color='' which raises
        TclError on real Tk widgets and leaves the yellow #ffcc00 ring stuck.
        """
        app = self._make_stub_app()
        app.is_a11y = True
        app.apply_accessibility()
        self.assertEqual(app.header.props.get("highlightcolor"), "#ffcc00")

        app.is_a11y = False
        app.apply_accessibility()
        self.assertNotEqual(
            app.header.props.get("highlightcolor"),
            "#ffcc00",
            "Disabling accessibility failed to clear #ffcc00 highlightcolor.",
        )

    def test_defect_w4_apply_theme_updates_status_details_foreground_in_dark_mode(self):
        """[DEFECT-W4] Dark mode must update status_details foreground color so it does
        not remain low-contrast #555 on #1e1e1e.
        """
        app = self._make_stub_app()
        app.is_dark = True
        app.apply_theme()
        self.assertNotEqual(
            app.status_details.props.get("fg"),
            "#555",
            "status_details foreground remained #555 in dark mode.",
        )


# ---------------------------------------------------------------------------
# 5. Windows Packaging & Batch Script Contract Checks
# ---------------------------------------------------------------------------
class WindowsPackagingContractTests(unittest.TestCase):
    def test_package_win_verifies_release_apk_before_pyinstaller(self):
        script = (REPO_ROOT / "package-win.sh").read_text(encoding="utf-8")
        verify_idx = script.find("verify-release-apk.sh")
        pyinstaller_idx = script.find("PyInstaller")
        self.assertGreater(verify_idx, -1, "package-win.sh must call verify-release-apk.sh")
        self.assertGreater(pyinstaller_idx, verify_idx, "APK verification must precede PyInstaller")

    def test_defect_w6_package_win_runs_post_build_check_bundle_gate(self):
        """[DEFECT-W6] package-win.sh should run --check-bundle on the built .exe
        just like package-mac.sh does for the macOS app bundle.
        """
        script = (REPO_ROOT / "package-win.sh").read_text(encoding="utf-8")
        self.assertIn(
            "--check-bundle",
            script,
            "package-win.sh does not run --check-bundle to verify the built .exe.",
        )

    def test_defect_w7_exit_kiosk_bat_has_no_stale_apk_comment(self):
        """[DEFECT-W7] exit-kiosk.bat should not tell operators to pass --apk, which
        provisioning.py exit does not use.
        """
        bat = (REPO_ROOT / "exit-kiosk.bat").read_text(encoding="utf-8")
        self.assertNotIn("--apk", bat, "exit-kiosk.bat contains stale --apk setup comment.")

    def test_no_exposed_signing_password_or_keystore_in_windows_scripts(self):
        for rel in (
            "kiosk-manager.py",
            "provisioning.py",
            "bundle_resources.py",
            "package_policy.py",
            "package-win.sh",
            "setup-kiosk.bat",
            "exit-kiosk.bat",
        ):
            content = (REPO_ROOT / rel).read_text(encoding="utf-8")
            self.assertNotIn("debug.keystore", content, f"Legacy debug.keystore referenced in {rel}")
            self.assertNotIn("androiddebugkey", content, f"Legacy debug key alias referenced in {rel}")


if __name__ == "__main__":
    unittest.main(verbosity=2)
