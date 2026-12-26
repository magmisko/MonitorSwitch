"""EDID edit rules of the HDMI version feature (docs/hdmi-version.md, E1-E16).
Runs `ddc-bridge hdmi strip IN OUT [2.0|1.4]` on files only: no display, no private API.

Exit codes of `hdmi strip`: 0 changed, 14 nothing to change, 15 malformed EDID, 2 usage. A refusal never writes the output file.
DDC_BRIDGE=/path/to/ddc-bridge selects a prebuilt helper; otherwise the test compiles one.
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_display_policy import build_helper  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / 'Tests' / 'fixtures' / 'bmd-hdmi-edid.hex'
EXT = 128            # start of the CTA extension
HF = EXT + 76        # HF-VSDB header in the fixture
BYTE7 = HF + 7       # Max_FRL_Rate byte
STRIPPED_SHA256 = '06018bedef3566128ad924842890348ee940866dbfd5528e0bca63b4405e4f26'


def load_fixture():
    return bytearray.fromhex(FIXTURE.read_text())


def fix(edid, block=1):
    """Recompute the checksum of 128-byte block `block` (0 = base)."""
    start = block * 128
    if len(edid) >= start + 128:
        edid[start + 127] = (-sum(edid[start:start + 127])) % 256
    return edid


def fix_all(edid):
    for block in range(len(edid) // 128):
        fix(edid, block)
    return edid


def to_hex(edid):
    raw = bytes(edid).hex()
    return ''.join(raw[i:i + 32] + '\n' for i in range(0, len(raw), 32))


@unittest.skipUnless(sys.platform == 'darwin', 'needs macOS to build and run the helper')
class HdmiEdidTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.work = Path(tempfile.mkdtemp(prefix='ms-edid-'))
        cls.helper = cls.work / 'ddc-bridge'
        prebuilt = os.environ.get('DDC_BRIDGE')
        if prebuilt:
            shutil.copy(prebuilt, cls.helper)
        else:
            shutil.move(build_helper(cls.work), cls.helper)
        (cls.work / 'monitors.json').write_text((ROOT / 'monitors.json').read_text())

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.work, ignore_errors=True)

    def strip(self, edid, binary=False, name='case', limit=()):
        src = self.work / (name + '.in')
        dst = self.work / (name + '.out')
        if dst.exists():
            dst.unlink()
        if binary:
            src.write_bytes(bytes(edid))
        else:
            src.write_text(to_hex(edid))
        done = subprocess.run([str(self.helper), 'hdmi', 'strip', str(src), str(dst), *limit],
                              capture_output=True, text=True, timeout=20)
        out = None
        if dst.exists():
            out = dst.read_bytes() if binary else bytearray.fromhex(dst.read_text())
        info = json.loads(done.stdout) if done.stdout.strip() else None
        return done.returncode, info, done.stderr, out

    def assert_refused(self, edid, code, **kw):
        rc, info, err, out = self.strip(edid, **kw)
        self.assertEqual(rc, code, err)
        self.assertIsNone(out, 'a refusal must not write the output file')
        self.assertEqual(len(err.strip().splitlines()), 1, 'one plain sentence on stderr')
        return err

    # E1
    def test_e1_fixture_parses(self):
        edid = load_fixture()
        self.assertEqual(len(edid), 256)
        self.assertEqual(edid[BYTE7], 0x57)
        rc, info, err, _ = self.strip(edid, name='e1')
        self.assertEqual(rc, 0, err)
        self.assertEqual(info['manufacturer'], 'BMD')
        self.assertEqual(info['edidVersion'], '1.4')
        self.assertEqual(info['extensions'], 1)
        self.assertEqual(len(info['hf']), 1)
        hf = info['hf'][0]
        self.assertEqual(hf['kind'], 'HF-VSDB')
        self.assertEqual(hf['version'], 1)
        self.assertEqual(hf['maxTmdsMHz'], 600)
        self.assertEqual(hf['frlBefore'], 5)
        self.assertEqual(hf['frlAfter'], 0)

    # E2
    def test_e2_strip_changes_only_frl_and_checksum(self):
        edid = load_fixture()
        rc, info, err, out = self.strip(edid, name='e2')
        self.assertEqual(rc, 0, err)
        self.assertTrue(info['changed'])
        self.assertEqual(len(out), 256)
        changed = [i for i in range(256) if out[i] != edid[i]]
        self.assertEqual(changed, [BYTE7, 255])
        self.assertEqual(out[BYTE7], 0x07)  # low nibble kept, Max_FRL_Rate cleared
        self.assertEqual(sum(out[:128]) % 256, 0)
        self.assertEqual(sum(out[128:]) % 256, 0)
        self.assertEqual(hashlib.sha256(bytes(out)).hexdigest(), STRIPPED_SHA256)
        self.assertEqual(info['changedOffsets'], [BYTE7, 255])

    def test_e2b_binary_input_gives_binary_output(self):
        edid = load_fixture()
        rc, _, err, out = self.strip(edid, binary=True, name='e2b')
        self.assertEqual(rc, 0, err)
        self.assertEqual(hashlib.sha256(out).hexdigest(), STRIPPED_SHA256)

    def test_e2c_dsc_bytes_cleared_when_present(self):
        # synthetic extension: HF-VSDB with 13 payload bytes, so bytes 11..13 exist
        edid = bytearray(load_fixture()[:128])
        vsdb = bytearray([0x60 | 13, 0xD8, 0x5D, 0xC4, 0x01, 0x78, 0x80, 0x57, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66])
        ext = bytearray([0x02, 0x03, 4 + len(vsdb), 0x00]) + vsdb
        ext += bytearray(128 - len(ext))
        edid += ext
        fix_all(edid)
        rc, _, err, out = self.strip(edid, name='e2c')
        self.assertEqual(rc, 0, err)
        base = 128 + 4
        self.assertEqual(out[base + 7], 0x07)
        self.assertEqual(bytes(out[base + 11:base + 14]), b'\x00\x00\x00')
        self.assertEqual(bytes(out[base + 8:base + 11]), bytes([0x11, 0x22, 0x33]))  # bytes 8..10 untouched
        self.assertEqual(sum(out[128:]) % 256, 0)

    # E3
    def test_e3_strip_twice_reports_nothing_to_change(self):
        rc, _, err, out = self.strip(load_fixture(), name='e3a')
        self.assertEqual(rc, 0, err)
        self.assert_refused(out, 14, name='e3b')

    # E4
    def test_e4_any_manufacturer_is_edited_the_same_way(self):
        edid = load_fixture()
        edid[8], edid[9] = 0x06, 0xB3  # AUS
        fix(edid, 0)
        rc, info, err, out = self.strip(edid, name='e4')
        self.assertEqual((rc, info['manufacturer'], info['levelBefore'], info['levelAfter']), (0, 'AUS', '2.1', '2.0'), err)
        self.assertEqual([i for i in range(256) if out[i] != edid[i]], [BYTE7, 255])

    # E5, E6
    def test_e5_bad_base_checksum_refused(self):
        edid = load_fixture()
        edid[127] ^= 0x01
        self.assert_refused(edid, 15)

    def test_e6_bad_extension_checksum_refused(self):
        edid = load_fixture()
        edid[255] ^= 0x01
        self.assert_refused(edid, 15)

    def test_e6b_bad_header_refused(self):
        edid = load_fixture()
        edid[0] = 0x01
        fix(edid, 0)
        self.assert_refused(edid, 15)

    # E7
    def test_e7_truncated_refused(self):
        self.assert_refused(load_fixture()[:128], 15, name='e7a')
        self.assert_refused(load_fixture()[:200], 15, name='e7b')

    # E8
    def test_e8_data_block_past_dtd_offset_refused(self):
        edid = load_fixture()
        edid[EXT + 2] = 80  # HF-VSDB (76..83) now runs past the DTD offset
        fix(edid)
        self.assert_refused(edid, 15)

    # E9
    def test_e9_dtd_offset(self):
        edid = load_fixture()
        edid[EXT + 2] = 3
        self.assert_refused(fix(edid), 15)
        edid[EXT + 2] = 0  # by CTA-861: no data blocks at all, so nothing to hide
        self.assert_refused(fix(edid), 14)

    # E10
    def test_e10_no_frl_means_nothing_to_change(self):
        edid = load_fixture()
        edid[BYTE7] = 0x07
        fix(edid)
        self.assert_refused(edid, 14)

    # E11
    def test_e11_hf_scdb_edited_the_same_way(self):
        edid = load_fixture()
        edid[HF:HF + 8] = bytes([0xE7, 0x79, 0x00, 0x00, 0x01, 0x78, 0x80, 0x57])
        fix(edid)
        rc, info, err, out = self.strip(edid, name='e11')
        self.assertEqual(rc, 0, err)
        self.assertEqual(info['hf'][0]['kind'], 'HF-SCDB')
        changed = [i for i in range(256) if out[i] != edid[i]]
        self.assertEqual(changed, [BYTE7, 255])
        self.assertEqual(out[BYTE7], 0x07)

    # E12
    def test_e12_hdmi_14_also_hides_the_fast_clock(self):
        edid = load_fixture()
        for source, name in ((edid, 'e12a'), (self.strip(edid, name='e12b')[3], 'e12c')):  # from HDMI 2.1 and from HDMI 2.0
            rc, info, err, out = self.strip(source, name=name, limit=('1.4',))
            self.assertEqual((rc, info['levelAfter']), (0, '1.4'), err)
            self.assertEqual((out[HF + 5], out[HF + 6], out[BYTE7]), (0, 0, 0x07))
            self.assertEqual([i for i in range(256) if out[i] != edid[i]], [HF + 5, HF + 6, BYTE7, 255])
            self.assertEqual(sum(out[128:]) % 256, 0)
        self.assert_refused(out, 14, name='e12d', limit=('1.4',))

    def test_e13_hdmi_20_keeps_its_clock_and_flags(self):
        out = self.strip(load_fixture(), name='e13', limit=('2.0',))[3]
        self.assertEqual((out[HF + 5], out[HF + 6]), (0x78, 0x80))

    # E14
    def test_e14_extensions_counted_in_the_first_data_block(self):
        # HDMI 2.1 devices may say one extension in the base block and the real number in an HF-EEODB block
        edid = load_fixture()
        first = bytearray(edid[128:])
        eeodb = bytearray([0x02, 0x03, 7, 0x00, 0xE2, 0x78, 2]) + bytearray(121)
        built = edid[:128] + eeodb + first
        built[126] = 1
        fix_all(built)
        rc, info, err, out = self.strip(built, name='e14')
        self.assertEqual((rc, info['extensions']), (0, 2), err)
        self.assertEqual([i for i in range(384) if out[i] != built[i]], [BYTE7 + 128, 383])
        built[128 + 6] = 3
        self.assert_refused(fix_all(built), 15, name='e14b')

    def test_e15_a_plain_hdmi_14_device_has_nothing_to_hide(self):
        edid = load_fixture()
        edid[HF:HF + 8] = bytes([0x67, 0x01, 0x02, 0x03, 0, 0, 0, 0])  # another vendor's block instead of the HDMI Forum one
        self.assert_refused(fix(edid), 14, name='e15')

    def test_e16_frl_without_a_fast_tmds_clock_can_be_limited(self):
        edid = load_fixture()
        edid[HF + 5], edid[HF + 6] = 0, 0
        rc, info, err, out = self.strip(fix(edid), name='e16')
        self.assertEqual((rc, info['levelBefore'], info['levelAfter'], out[BYTE7]), (0, '2.1', '1.4', 0x07), err)

    def test_usage_error_for_missing_arguments(self):
        done = subprocess.run([str(self.helper), 'hdmi', 'strip', str(self.work / 'x')], capture_output=True, text=True)
        self.assertEqual(done.returncode, 2)
        self.assertIn('Usage', done.stderr)


if __name__ == '__main__':
    unittest.main()
