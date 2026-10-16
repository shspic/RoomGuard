import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location("package_ios", Path(__file__).resolve().parents[1] / "package_ios.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class DeviceBundleChecks(unittest.TestCase):
    def setUp(self):
        workspace_temp = Path(__file__).resolve().parents[3] / ".cache" / "test-tmp"
        workspace_temp.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(prefix="ipa-unit-", dir=workspace_temp)
        if not Path(self.temp.name).resolve().is_relative_to(workspace_temp.resolve()):
            raise RuntimeError("测试临时目录越界，拒绝后续清理")
        self.addCleanup(self.temp.cleanup)
        self.app = Path(self.temp.name) / "Runner.app"
        self.app.mkdir()
        (self.app / "Runner").write_bytes(b"test metadata only, not an executable")
        self.info = {"CFBundleSupportedPlatforms": ["iPhoneOS"], "DTPlatformName": "iphoneos",
                     "MinimumOSVersion": "15.0", "CFBundleIdentifier": "com.roomguard.roomguard",
                     "CFBundleExecutable": "Runner", "NSMicrophoneUsageDescription": "test",
                     "UIBackgroundModes": ["audio"]}

    def check(self, report="platform IOS\n"):
        with (self.app / "Info.plist").open("wb") as target:
            plistlib.dump(self.info, target)
        return MODULE.validate_bundle(self.app, lambda _: report)

    def test_device_metadata(self):
        self.assertEqual(self.check()["minimum_os"], "15.0")

    def test_arm64_simulator_must_be_rejected(self):
        with self.assertRaisesRegex(ValueError, "Mach-O"):
            self.check("architecture arm64\nplatform IOSSIMULATOR\n")

    def test_simulator_plist_must_be_rejected(self):
        self.info["CFBundleSupportedPlatforms"] = ["iPhoneSimulator"]
        with self.assertRaises(ValueError):
            self.check()

    def test_newer_minimum_os_must_be_rejected(self):
        self.info["MinimumOSVersion"] = "18.2"
        with self.assertRaises(ValueError):
            self.check()

    def test_missing_consent_description_must_be_rejected(self):
        del self.info["NSMicrophoneUsageDescription"]
        with self.assertRaises(ValueError):
            self.check()

    def test_executable_path_escape_must_be_rejected(self):
        self.info["CFBundleExecutable"] = "../Runner"
        with self.assertRaises(ValueError):
            self.check()
