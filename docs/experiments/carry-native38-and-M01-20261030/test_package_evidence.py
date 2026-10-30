#!/usr/bin/env python3
"""Small synthetic controls; no original evidence inputs are opened or changed."""
import argparse
import gzip
import hashlib
import importlib.util
import io
from pathlib import Path
import tarfile
import tempfile
import time
import unittest
from unittest import mock

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--packager', required=True, type=Path)
args, remaining = parser.parse_known_args()
spec = importlib.util.spec_from_file_location('native38_M01_packager', args.packager)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class Controls(unittest.TestCase):
    def setUp(self):
        self.owned = tempfile.TemporaryDirectory(prefix='native38_M01-package-control-', dir='/private/tmp')
        self.addCleanup(self.owned.cleanup)
        self.root = Path(self.owned.name)
        self.payload = b'synthetic evidence\n'
        h = hashlib.sha256(self.payload).hexdigest()
        self.entry = {'member': 'objects/' + h, 'bytes': len(self.payload),
                      'sha256': h, 'origin': str(self.root / 'missing-origin')}
        self.plan = {'entries': [self.entry], 'case_maps': {'synthetic': [
            dict(self.entry, relative_path='synthetic.txt', object=self.entry['member'])]}}

    def member(self, name, payload):
        t = tarfile.TarInfo(name)
        t.size, t.mode, t.mtime = len(payload), 0o644, 0
        t.uid = t.gid = 0
        t.uname = t.gname = ''
        return t.tobuf(format=tarfile.USTAR_FORMAT) + payload + b'\0' * (-len(payload) % 512)

    def tar_bytes(self, trailer=b'', extra_member=False):
        data = self.member(self.entry['member'], self.payload)
        if extra_member:
            data += self.member('unexpected.txt', b'extra')
        # Put a nonzero trailer immediately after ONE 512-byte zero end marker,
        # within the first 10240-byte stream prefetch, then pad to a tar record.
        data += b'\0' * 512 + trailer
        return data + b'\0' * (-len(data) % 10240)

    def archive(self, data, name='native38-M01-part1.tar.gz'):
        path = self.root / name
        path.write_bytes(gzip.compress(data, mtime=0))
        return path

    def verify(self, path):
        m.verify(self.plan, path, time.monotonic() + 60)

    def test_valid_portable_archive_with_missing_origins(self):
        self.assertFalse(Path(self.entry['origin']).exists())
        with mock.patch.object(m, 'check_origin', side_effect=AssertionError('origin lookup')):
            self.verify(self.archive(self.tar_bytes()))

    def test_nonzero_trailer_inside_tar_prefetch_is_rejected(self):
        with self.assertRaisesRegex(ValueError, 'nonzero trailing archive data'):
            self.verify(self.archive(self.tar_bytes(b'NONZERO-TRAILER')))

    def test_extra_member_is_rejected(self):
        with self.assertRaisesRegex(ValueError, 'unexpected archive member'):
            self.verify(self.archive(self.tar_bytes(extra_member=True)))

    def test_bad_gzip_crc_is_rejected(self):
        path = self.archive(self.tar_bytes())
        raw = bytearray(path.read_bytes())
        raw[-8] ^= 1
        path.write_bytes(raw)
        with self.assertRaises(gzip.BadGzipFile):
            self.verify(path)

    def test_truncated_gzip_trailer_is_rejected(self):
        path = self.archive(self.tar_bytes())
        path.write_bytes(path.read_bytes()[:-8])
        with self.assertRaises(EOFError):
            self.verify(path)

    def test_disk_floor_refuses_before_any_compressed_write(self):
        raw = io.BytesIO()
        writer = m.DiskBudgetWriter(raw, self.root, time.monotonic() + 60)
        available = (1536 + 512) * 1024 * 1024
        fs = type('SyntheticFS', (), {'f_bavail': available, 'f_frsize': 1})()
        with mock.patch.object(m.os, 'statvfs', return_value=fs):
            with self.assertRaisesRegex(ValueError, 'disk floor plus reserve'):
                writer.write(b'x')
        self.assertEqual(raw.getvalue(), b'')


if __name__ == '__main__':
    unittest.main(argv=[__file__] + remaining)
