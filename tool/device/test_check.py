from pathlib import Path
import struct
import tempfile
import unittest
import zipfile

import check


class Checks(unittest.TestCase):
    def fixture(self, path, libraries):
        with zipfile.ZipFile(path, "w") as out:
            for file in ("AndroidManifest.xml", "resources.arsc", "classes.dex"):
                out.writestr(file, b"fixture")
            for name, abi in libraries.items():
                kind, machine = check.ABI[abi]
                elf = bytearray(20)
                elf[:6] = bytes((127, 69, 76, 70, kind, 1))
                struct.pack_into("<H", elf, 18, machine)
                out.writestr(name, elf)

    def test_reads_elf_and_rejects_mismatched_abi(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "test.apk"
            self.fixture(path, {"lib/arm64-v8a/libflutter.so": "arm64-v8a"})
            got = check.inspect_zip(path, ["arm64-v8a"], ["libflutter.so"])
            self.assertEqual(got, {"arm64-v8a": ["libflutter.so"]})
            with self.assertRaisesRegex(check.CheckError, "ABI set differs"):
                check.inspect_zip(path, ["arm64-v8a", "x86_64"], ["libflutter.so"])
            with self.assertRaisesRegex(check.CheckError, "missing a required"):
                check.inspect_zip(path, ["arm64-v8a"], ["libtorrent4j.so"])
            self.fixture(path, {"lib/arm64-v8a/libflutter.so": "x86_64"})
            with self.assertRaisesRegex(check.CheckError, "ELF architecture"):
                check.inspect_zip(path, ["arm64-v8a"], [])

    def test_badging_allowlists_fields(self):
        text = chr(10).join([
            "package: name='app.kazumi.enhanced' versionCode='12' versionName='test'",
            "sdkVersion:'29'", "targetSdkVersion:'36'", "ignored private payload",
        ])
        badge = check.read_badging(text, check.PACKAGE)
        self.assertEqual(badge["version_code"], 12)
        self.assertEqual(badge["min_sdk"], 29)
        self.assertNotIn("private", str(badge))
        with self.assertRaises(check.CheckError):
            check.read_badging(text, "unrelated.package")

    def test_sample_only_retains_metrics(self):
        raw = {
            "meminfo": chr(10).join(["MEMINFO in pid 123 [private]", "TOTAL PSS: 560 TOTAL RSS: 2048"]),
            "gfxinfo": chr(10).join(["Total frames rendered: 449", "Janky frames: 6 (1%)"]),
            "thermalservice": "Thermal Status: 3",
            "battery": chr(10).join(["  level: 51", "  temperature: 320", "  Charge counter: 1200000"]),
        }
        metrics = check.sample(lambda label, *commands: raw[commands[2]], check.PACKAGE)
        self.assertEqual(metrics["pss_kib"], 560)
        self.assertEqual(metrics["battery_temperature_deci_c"], 320)
        self.assertEqual(metrics["thermal_status"], 3)
        self.assertEqual(metrics["ui_janky_frames_total"], 6)
        self.assertNotIn("private", str(metrics))
        raw["meminfo"] += chr(10) + "MEMINFO in pid 124 [different]"
        self.assertIsNone(check.sample(lambda label, *c: raw[c[2]], check.PACKAGE)["pss_kib"])


if __name__ == "__main__":
    unittest.main()
