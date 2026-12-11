import struct
import sys
import tempfile
import unittest
from pathlib import Path


DEV = Path(__file__).resolve().parent
sys.path.insert(0, str(DEV))

from check_apk import (  # noqa: E402
    SIGNING_BLOCK_MAGIC,
    main,
    signing_block_ids,
    unknown_block_ids,
)

V2_ID = 0x7109871A
V3_ID = 0xF05368C0
PADDING_ID = 0x42726577
DEPENDENCY_ID = 0x504B4453


def build_apk(pairs, comment=b""):
    """Minimal APK layout: local data, signing block, then central directory end."""
    body = b"PK\x03\x04" + b"\0" * 26
    pair_bytes = b"".join(
        struct.pack("<QI", 4 + len(value), block_id) + value
        for block_id, value in pairs
    )
    block_size = len(pair_bytes) + 8 + len(SIGNING_BLOCK_MAGIC)
    signing_block = (
        struct.pack("<Q", block_size)
        + pair_bytes
        + struct.pack("<Q", block_size)
        + SIGNING_BLOCK_MAGIC
    )
    cd_offset = len(body) + len(signing_block)
    eocd = struct.pack(
        "<4sHHHHIIH", b"PK\x05\x06", 0, 0, 0, 0, 0, cd_offset, len(comment)
    )
    return body + signing_block + eocd + comment


class CheckApkTest(unittest.TestCase):
    def write_apk(self, data):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = Path(directory.name) / "app.apk"
        path.write_bytes(data)
        return path

    def test_signature_blocks_are_known(self):
        apk = self.write_apk(build_apk([(V2_ID, b"v2"), (V3_ID, b"v3")]))
        self.assertEqual(signing_block_ids(apk), [V2_ID, V3_ID])
        self.assertEqual(unknown_block_ids(apk), [])

    def test_verity_padding_is_known(self):
        apk = self.write_apk(build_apk([(V2_ID, b"v2"), (PADDING_ID, b"\0" * 9)]))
        self.assertEqual(unknown_block_ids(apk), [])

    def test_dependency_metadata_block_is_reported(self):
        apk = self.write_apk(
            build_apk([(V2_ID, b"v2"), (DEPENDENCY_ID, b"encrypted")])
        )
        self.assertEqual(unknown_block_ids(apk), [DEPENDENCY_ID])

    def test_end_record_comment_is_skipped(self):
        apk = self.write_apk(build_apk([(V2_ID, b"v2")], comment=b"comment"))
        self.assertEqual(signing_block_ids(apk), [V2_ID])

    def test_unsigned_apk_is_rejected(self):
        body = b"PK\x03\x04" + b"\0" * 60
        eocd = struct.pack("<4sHHHHIIH", b"PK\x05\x06", 0, 0, 0, 0, 0, len(body), 0)
        apk = self.write_apk(body + eocd)
        with self.assertRaisesRegex(ValueError, "no signing block"):
            signing_block_ids(apk)

    def test_main_fails_when_unknown_block_present(self):
        apk = self.write_apk(build_apk([(V2_ID, b"v2"), (DEPENDENCY_ID, b"x")]))
        self.assertEqual(main([str(apk)]), 1)

    def test_main_passes_for_clean_apk(self):
        apk = self.write_apk(build_apk([(V2_ID, b"v2"), (V3_ID, b"v3")]))
        self.assertEqual(main([str(apk)]), 0)

    def test_main_fails_for_unsigned_apk(self):
        body = b"PK\x03\x04" + b"\0" * 60
        eocd = struct.pack("<4sHHHHIIH", b"PK\x05\x06", 0, 0, 0, 0, 0, len(body), 0)
        apk = self.write_apk(body + eocd)
        self.assertEqual(main([str(apk)]), 1)


if __name__ == "__main__":
    unittest.main()
