import hashlib
import io
import unittest
import zipfile

from test_windows_bundle_format import TAG, build_bundle, build_runtime_payload
import windows_bundle_format as fmt

try:
    import zstandard
except ImportError:
    zstandard = None


@unittest.skipUnless(zstandard, "Compact test requires pinned zstandard")
class CompactWindowsBundle(unittest.TestCase):
    def setUp(self):
        self.baseline = build_runtime_payload()
        self.encoded = fmt.compact_payload(self.baseline, TAG)

    def test_repack_and_pe_preserve_metadata(self):
        self.assertTrue(self.encoded.startswith(fmt.ZSTD_MAGIC))
        self.assertEqual(fmt._runtime(self.baseline, TAG), fmt._runtime(self.encoded, TAG))
        with zipfile.ZipFile(io.BytesIO(fmt._expand_payload(self.encoded))) as archive:
            self.assertTrue(all(info.compress_type == zipfile.ZIP_STORED for info in archive.infolist()))
        index = fmt.create_index(self.encoded, TAG)
        summary = fmt.inspect_bundle(build_bundle(self.encoded, index=index), TAG)
        self.assertEqual(summary["payload_sha256"], hashlib.sha256(self.encoded).hexdigest())

    def test_reject_frame_damage_and_trailing_data(self):
        for data in (self.encoded[:-1], self.encoded + b"\x00", self.encoded * 2):
            with self.subTest(length=len(data)), self.assertRaises(fmt.BundleError):
                fmt._expand_payload(data)

    def test_only_compact_bundle_uses_new_size_limit(self):
        from unittest.mock import patch
        with patch.object(fmt, "COMPACT_BUDGET_BYTES", 1):
            index = fmt.create_index(self.encoded, TAG)
            with self.assertRaisesRegex(fmt.BundleError, "exceeds 25 MB"):
                fmt.inspect_bundle(build_bundle(self.encoded, index=index), TAG)
            self.assertEqual(fmt.inspect_bundle(build_bundle(self.baseline), TAG)["tag"], TAG)
