import hashlib
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github" / "workflows" / "release.yml"

ARTIFACTS = [
    "planka-android.apk",
    "planka-macos-universal.zip",
    "planka-linux-x64.tar.gz",
    "planka-windows-x64.zip",
]

# The bytes each fake release asset holds. SHA256SUMS is computed from these,
# so a gate that checks the downloaded files against it passes only when they
# are the same bytes.
ARTIFACT_BYTES = {name: f"{name} build output\n".encode() for name in ARTIFACTS}

# A fake gh: the gate reads asset names, downloads named assets from $FIX/files
# and records a publish. Any other call fails the case, so a gate that starts
# calling gh differently is caught here rather than on a real tag.
FAKE_GH = """#!/usr/bin/env bash
case "$1 $2" in
  "release view") cat "$FIX/assets.txt" ;;
  "release download")
    name=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "--pattern" ]; then name="$2"; shift; fi
      shift
    done
    [ -f "$FIX/files/$name" ] || { echo "no $name asset" >&2; exit 1; }
    cp "$FIX/files/$name" "./$name" ;;
  "release edit") echo "PUBLISHED" >> "$FIX/events" ;;
  *) echo "unexpected gh call: $*" >&2; exit 2 ;;
esac
"""


def publish_gate_script() -> str:
    """The publish-release step's run block, read from the workflow itself so
    the test follows the gate as it is written, not a copy of it."""
    lines = WORKFLOW.read_text().splitlines()
    step = lines.index("      - name: Publish release")
    run = lines.index("        run: |", step)
    body = []
    for line in lines[run + 1 :]:
        if line.strip() and not line.startswith(" " * 10):
            break
        body.append(line[10:] if line.strip() else "")
    return "\n".join(body) + "\n"


def sums_line(name: str) -> str:
    digest = hashlib.sha256(ARTIFACT_BYTES[name]).hexdigest()
    return f"{digest}  {name}"


class PublishGateTest(unittest.TestCase):
    def run_gate(self, assets, sums=None, served=None):
        """Runs the gate against a fake release. `sums` is the SHA256SUMS
        asset's content, or None when the release has no such asset.
        `served` replaces the bytes of named artifacts on the release.
        Returns (exit code, whether the release was published, output)."""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fixture = root / "fixture"
            files = fixture / "files"
            work = root / "work"
            bin_dir = root / "bin"
            for path in (fixture, files, work, bin_dir):
                path.mkdir()
            (fixture / "assets.txt").write_text("".join(f"{a}\n" for a in assets))
            contents = {**ARTIFACT_BYTES, **(served or {})}
            for name in assets:
                if name in contents:
                    (files / name).write_bytes(contents[name])
            if sums is not None:
                (files / "SHA256SUMS").write_text(sums)
            gh = bin_dir / "gh"
            gh.write_text(FAKE_GH)
            gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
            script = root / "gate.sh"
            script.write_text(publish_gate_script())

            env = dict(
                os.environ,
                PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
                FIX=str(fixture),
                GITHUB_REF_NAME="v0.0.0-test",
                GH_TOKEN="unused",
                GH_REPO="owner/repo",
            )
            result = subprocess.run(
                ["bash", "-e", str(script)],
                cwd=work,
                env=env,
                capture_output=True,
                text=True,
            )
            published = (fixture / "events").exists()
            return result.returncode, published, result.stdout + result.stderr

    def full_manifest(self):
        return "".join(sums_line(a) + "\n" for a in ARTIFACTS)

    def test_publishes_when_manifest_matches_release_assets(self):
        code, published, output = self.run_gate(
            ARTIFACTS + ["SHA256SUMS"], self.full_manifest()
        )
        self.assertEqual(code, 0, output)
        self.assertTrue(published, output)

    def test_refuses_release_without_sha256sums(self):
        code, published, output = self.run_gate(ARTIFACTS, sums=None)
        self.assertNotEqual(code, 0, output)
        self.assertFalse(published, output)

    def test_refuses_empty_manifest(self):
        code, published, output = self.run_gate(
            ARTIFACTS + ["SHA256SUMS"], sums=""
        )
        self.assertNotEqual(code, 0, output)
        self.assertFalse(published, output)

    def test_refuses_malformed_line(self):
        sums = self.full_manifest().replace("  planka-android.apk", " planka-android.apk")
        code, published, output = self.run_gate(ARTIFACTS + ["SHA256SUMS"], sums)
        self.assertNotEqual(code, 0, output)
        self.assertFalse(published, output)

    def test_refuses_duplicate_entry(self):
        sums = self.full_manifest() + sums_line("planka-android.apk") + "\n"
        code, published, output = self.run_gate(ARTIFACTS + ["SHA256SUMS"], sums)
        self.assertNotEqual(code, 0, output)
        self.assertFalse(published, output)
        self.assertIn("more than once", output)

    def test_refuses_artifact_replaced_after_checksums(self):
        # A platform job re-run after `checksums` replaces an asset while the
        # release is still a draft; the gate must not publish the old sums.
        code, published, output = self.run_gate(
            ARTIFACTS + ["SHA256SUMS"],
            self.full_manifest(),
            served={"planka-android.apk": b"rebuilt apk\n"},
        )
        self.assertNotEqual(code, 0, output)
        self.assertFalse(published, output)
        self.assertIn("planka-android.apk: FAILED", output)

    def test_refuses_extra_release_asset_not_in_manifest(self):
        extra = "planka-debug.apk"
        code, published, output = self.run_gate(
            ARTIFACTS + [extra, "SHA256SUMS"], self.full_manifest()
        )
        self.assertNotEqual(code, 0, output)
        self.assertFalse(published, output)

    def test_refuses_listed_artifact_missing_from_release(self):
        assets = [a for a in ARTIFACTS if a != "planka-windows-x64.zip"]
        code, published, output = self.run_gate(
            assets + ["SHA256SUMS"], self.full_manifest()
        )
        self.assertNotEqual(code, 0, output)
        self.assertFalse(published, output)


if __name__ == "__main__":
    unittest.main()
