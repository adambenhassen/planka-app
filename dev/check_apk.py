"""Fails when an APK's signing block carries a block this project does not expect.

The Android Gradle Plugin writes encrypted dependency metadata into the APK
signing block by default. F-Droid rejects an APK that has any block beyond the
signature schemes and padding, so release APKs must be built with
`dependenciesInfo { includeInApk = false }`. The block ID is not hard-coded as
a denylist: any block outside KNOWN_BLOCK_IDS fails, so a later AGP change that
adds a new block also fails loudly.

Usage: python3 dev/check_apk.py APK [APK ...]
"""

import struct
import sys
from pathlib import Path


EOCD_SIGNATURE = b"PK\x05\x06"
SIGNING_BLOCK_MAGIC = b"APK Sig Block 42"
EOCD_SIZE = 22
MAX_COMMENT = 0xFFFF

KNOWN_BLOCK_IDS = {
    0x7109871A: "APK Signature Scheme v2",
    0xF05368C0: "APK Signature Scheme v3",
    0x1B93AD61: "APK Signature Scheme v3.1",
    0x42726577: "verity padding",
    0x6DFF800D: "source stamp v2",
}


def _end_record_offset(data):
    start = max(0, len(data) - EOCD_SIZE - MAX_COMMENT)
    pos = data.rfind(EOCD_SIGNATURE, start)
    if pos < 0 or pos + EOCD_SIZE > len(data):
        raise ValueError("no zip end-of-central-directory record")
    return pos


def signing_block_ids(apk):
    data = Path(apk).read_bytes()
    eocd = _end_record_offset(data)
    (comment_length,) = struct.unpack_from("<H", data, eocd + 20)
    if eocd + EOCD_SIZE + comment_length != len(data):
        raise ValueError("malformed zip end-of-central-directory record")
    (cd_offset,) = struct.unpack_from("<I", data, eocd + 16)
    if cd_offset < 32 or cd_offset > eocd:
        raise ValueError("central directory offset out of range")
    if data[cd_offset - len(SIGNING_BLOCK_MAGIC) : cd_offset] != SIGNING_BLOCK_MAGIC:
        raise ValueError("APK has no signing block")

    trailer = cd_offset - len(SIGNING_BLOCK_MAGIC) - 8
    (block_size,) = struct.unpack_from("<Q", data, trailer)
    start = cd_offset - block_size - 8
    if start < 0:
        raise ValueError("signing block size out of range")
    (leading_size,) = struct.unpack_from("<Q", data, start)
    if leading_size != block_size:
        raise ValueError("signing block sizes disagree")

    ids = []
    pos = start + 8
    while pos < trailer:
        (length,) = struct.unpack_from("<Q", data, pos)
        if length < 4 or pos + 8 + length > trailer:
            raise ValueError("truncated signing block entry")
        (block_id,) = struct.unpack_from("<I", data, pos + 8)
        ids.append(block_id)
        pos += 8 + length
    if pos != trailer:
        raise ValueError("signing block entries do not fill the block")
    return ids


def unknown_block_ids(apk):
    return [block_id for block_id in signing_block_ids(apk) if block_id not in KNOWN_BLOCK_IDS]


def main(argv):
    if not argv:
        print("usage: check_apk.py APK [APK ...]", file=sys.stderr)
        return 2
    failed = False
    for apk in argv:
        try:
            unknown = unknown_block_ids(apk)
        except (OSError, ValueError) as error:
            failed = True
            print(f"{apk}: cannot read signing block: {error}", file=sys.stderr)
            continue
        if unknown:
            failed = True
            ids = ", ".join(f"0x{block_id:08x}" for block_id in unknown)
            print(
                f"{apk}: unexpected signing block(s) {ids}; "
                "dependency metadata must be excluded from the APK "
                "(dependenciesInfo { includeInApk = false })",
                file=sys.stderr,
            )
        else:
            print(f"ok: {apk} signing blocks are all expected")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
