import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


DEV = Path(__file__).resolve().parent
SCRIPT = DEV / "check_android_apk.sh"
sys.path.insert(0, str(DEV))

from test_check_apk import V2_ID, build_apk  # noqa: E402

EXPECTED_ID = "io.github.adambenhassen.kanban"

# Stands in for aapt2: prints the badging line for the package named in the
# FAKE_PACKAGE_NAME environment variable.
FAKE_AAPT2 = """#!/bin/sh
echo "package: name='$FAKE_PACKAGE_NAME' versionCode='1' versionName='1.0'"
"""


class CheckAndroidApkTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.sdk = root / "sdk"
        build_tools = self.sdk / "build-tools" / "35.0.0"
        build_tools.mkdir(parents=True)
        aapt2 = build_tools / "aapt2"
        aapt2.write_text(FAKE_AAPT2)
        aapt2.chmod(0o755)
        self.apk = root / "app.apk"
        self.apk.write_bytes(build_apk([(V2_ID, b"v2")]))

    def run_check(self, package_name):
        env = {
            **os.environ,
            "ANDROID_HOME": str(self.sdk),
            "FAKE_PACKAGE_NAME": package_name,
        }
        return subprocess.run(
            ["bash", str(SCRIPT), str(self.apk)],
            env=env,
            capture_output=True,
            text=True,
        )

    def test_expected_application_id_passes(self):
        result = self.run_check(EXPECTED_ID)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_other_application_ids_fail(self):
        for package_name in [
            "io.github.adambenhassen.kanban.debug",
            "io.github.adambenhassen.kanbanX",
            # Unescaped dots in the pattern used to match any character.
            "ioXgithubXadambenhassenXkanban",
            "io.github.adambenhassen.kanban2",
        ]:
            with self.subTest(package_name=package_name):
                result = self.run_check(package_name)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("not io.github.adambenhassen.kanban", result.stderr)


if __name__ == "__main__":
    unittest.main()
