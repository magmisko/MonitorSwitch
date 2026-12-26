"""Policy of the Blackmagic HDMI verbs (docs/blackmagic-hdmi.md, P1-P9).
Runs `ddc-bridge hdmi status|on|ensure|reset FORMAT --snapshot FILE --state-dir DIR`. A snapshot implies a dry run:
the private IOAVService call, the display configuration and the hint file are never touched.

Snapshot JSON (test only): the display snapshot of the disconnect tests plus
  "now": epoch seconds (the injectable clock of the loop guard),
  "avServices": [{"location": "External", "edid": "<hex>"}],
  per display "modes" and "currentMode" (width, height, pixelWidth, pixelHeight, refresh),
  per display optional "modesAfterApply" (what the Mac offers once the override is in force).
The hint of this boot session is `hdmi.json` in the state directory.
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
from test_hdmi_edid import BYTE7, fix, load_fixture  # noqa: E402

NOW = 1_000_000
BOOT = 'BOOT-A'
BMD_VENDOR = 2468


def hexed(edid):
    return bytes(edid).hex()


def physical():
    return hexed(load_fixture())


def stripped():
    edid = load_fixture()
    edid[BYTE7] = 0x07
    fix(edid)
    return hexed(edid)


def mode(w, h, hz, pw=None, ph=None):
    return {'width': w, 'height': h, 'pixelWidth': pw or w, 'pixelHeight': ph or h, 'refresh': hz}


MODES = [mode(1920, 1200, 60.0), mode(1920, 1080, 60.0), mode(1920, 1080, 50.0), mode(1280, 720, 60.0)]
MODE_1200 = mode(1920, 1200, 60.0)
MODE_1080P60 = mode(1920, 1080, 60.0)


def display(i, vendor, builtin=False, active=True, virtual=False, **extra):
    d = {'id': i, 'vendor': vendor, 'model': 1, 'builtin': builtin, 'active': active, 'main': builtin,
         'mirrorOf': 0, 'virtual': virtual}
    d.update(extra)
    return d


def bmd(i=7, modes=MODES, current=MODE_1200, **extra):
    return display(i, BMD_VENDOR, modes=modes, currentMode=current, **extra)


BUILTIN = display(1, 1552, builtin=True)
SERVICE = {'location': 'External'}


def service(edid=None, location='External'):
    return {'location': location, 'edid': edid if edid is not None else physical()}


@unittest.skipUnless(sys.platform == 'darwin', 'needs macOS to build and run the helper')
class HdmiPolicyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.work = Path(tempfile.mkdtemp(prefix='ms-hdmi-'))
        cls.helper = cls.work / 'ddc-bridge'
        prebuilt = os.environ.get('DDC_BRIDGE')
        if prebuilt:
            shutil.copy(prebuilt, cls.helper)
        else:
            shutil.move(build_helper(cls.work), cls.helper)
        (cls.work / 'monitors.json').write_text((Path(__file__).resolve().parents[1] / 'monitors.json').read_text())

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.work, ignore_errors=True)

    def setUp(self):
        self.state = Path(tempfile.mkdtemp(prefix='ms-state-', dir=self.work))
        self.counter = 0

    def hint(self, applies=(), boot=BOOT, fmt='1080p60', **extra):
        (self.state / 'hdmi.json').write_text(json.dumps({
            'bootId': boot, 'format': fmt, 'applies': list(applies), 'time': NOW,
            'edidSHA256': hashlib.sha256(bytes.fromhex(stripped())).hexdigest(), **extra}))

    def hint_exists(self):
        return (self.state / 'hdmi.json').exists()

    def run_hdmi(self, displays=None, services=None, *args, helper=None):
        self.counter += 1
        snap = self.state / ('snap%d.json' % self.counter)
        snap.write_text(json.dumps({
            'bootId': BOOT, 'now': NOW,
            'displays': displays if displays is not None else [BUILTIN, bmd()],
            'avServices': services if services is not None else [service()]}))
        cmd = [str(helper or self.helper), 'hdmi', *args, '--snapshot', str(snap), '--state-dir', str(self.state)]
        done = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
        out = json.loads(done.stdout) if done.stdout.strip() else None
        return done.returncode, out, done.stderr

    # P1
    def test_p1_one_external_bmd_allowed_and_dry_run_prints_the_plan(self):
        code, out, err = self.run_hdmi(None, None, 'on', '1080p60', '--dry-run')
        self.assertEqual(code, 0, err)
        self.assertTrue(out['dryRun'])
        self.assertEqual(out['state'], 'needs-override')
        self.assertTrue(out['willApply'])
        self.assertFalse(out['changed'])
        self.assertEqual(out['displayID'], 7)
        self.assertEqual(out['modeToSet'], MODE_1080P60)
        self.assertFalse(self.hint_exists(), 'a dry run never writes the hint')

    def test_p1b_every_changing_verb_dry_runs_and_reset_plans_no_apply(self):
        for args in (('ensure', '1080p50'), ('on', '1080p50')):
            code, out, err = self.run_hdmi(None, None, *args)
            self.assertEqual(code, 0, err)
            self.assertEqual(out['modeToSet'], mode(1920, 1080, 50.0))
        code, out, err = self.run_hdmi(None, None, 'reset')
        self.assertEqual(code, 0, err)
        self.assertTrue(out['dryRun'])
        self.assertTrue(out['willReset'])
        self.assertFalse(self.hint_exists())

    def test_usage(self):
        for args in ((), ('on',), ('on', '1080p25'), ('ensure', 'x', 'y'), ('reset', '1080p60'), ('bogus',)):
            code, _, err = self.run_hdmi(None, None, *args)
            self.assertEqual(code, 2, args)
            self.assertIn('Usage', err)

    # P2
    def test_p2_no_bmd_display_or_service_is_exit_3(self):
        for args in (('on', '1080p60'), ('ensure', '1080p60'), ('reset',)):
            self.assertEqual(self.run_hdmi([BUILTIN, display(5, 1715)], [service(location='External')][:0], *args)[0], 3, args)
        # a service without a display, and a display without a service
        self.assertEqual(self.run_hdmi([BUILTIN], None, 'ensure', '1080p60')[0], 3)
        self.assertEqual(self.run_hdmi(None, [], 'on', '1080p60')[0], 3)

    # P3
    def test_p3_two_bmd_displays_or_services_is_exit_6(self):
        code, _, err = self.run_hdmi([BUILTIN, bmd(7), bmd(8)], None, 'on', '1080p60')
        self.assertEqual(code, 6, err)
        code, _, err = self.run_hdmi(None, [service(), service()], 'on', '1080p60')
        self.assertEqual(code, 6, err)
        self.assertEqual(self.run_hdmi([BUILTIN, bmd(7), bmd(8)], None, 'reset')[0], 6)

    # P4
    def test_p4_bmd_as_the_only_lit_display_is_exit_8(self):
        code, _, err = self.run_hdmi([bmd()], None, 'on', '1080p60')
        self.assertEqual(code, 8, err)
        self.assertEqual(self.run_hdmi([bmd(), display(2, 1552, builtin=True, active=False)], None, 'on', '1080p60')[0], 8)
        self.assertEqual(self.run_hdmi([bmd(), display(2, 0xFFFFFFFF, virtual=True)], None, 'ensure', '1080p60')[0], 8)
        self.assertEqual(self.run_hdmi([bmd()], None, 'reset')[0], 8)

    # P5
    def test_p5_a_bmd_edid_on_an_internal_service_is_never_a_target(self):
        code, _, _ = self.run_hdmi(None, [service(location='Internal')], 'on', '1080p60')
        self.assertEqual(code, 3)

    def test_p5b_a_non_bmd_external_edid_is_never_a_target(self):
        edid = load_fixture()
        edid[8], edid[9] = 0x06, 0xB3  # AUS
        fix(edid, 0)
        code, _, _ = self.run_hdmi(None, [service(hexed(edid))], 'on', '1080p60')
        self.assertEqual(code, 3)

    def test_p5c_a_built_in_display_with_the_bmd_vendor_is_never_a_target(self):
        fake = display(1, BMD_VENDOR, builtin=True, modes=MODES, currentMode=MODE_1200)
        self.assertEqual(self.run_hdmi([fake, display(5, 1715)], None, 'ensure', '1080p60')[0], 3)
        # `on` may work on the connected input that has no display, but the built-in display is still not what it changes.
        code, out, err = self.run_hdmi([fake, display(5, 1715)], None, 'on', '1080p60')
        self.assertEqual(code, 0, err)
        self.assertIsNone(out['displayID'])
        self.assertIsNone(out['modeToSet'])
        self.assertEqual(self.run_hdmi([fake, display(5, 1715)], [], 'on', '1080p60')[0], 3)

    def test_p5d_a_malformed_live_edid_is_refused_without_a_call(self):
        edid = load_fixture()
        edid[255] ^= 1
        code, _, err = self.run_hdmi(None, [service(hexed(edid))], 'on', '1080p60')
        self.assertEqual(code, 15, err)
        self.assertEqual(len(err.strip().splitlines()), 1)

    # P6
    def test_p6_format_not_in_the_mode_list_is_exit_12(self):
        only60 = [MODE_1200, MODE_1080P60]
        code, _, err = self.run_hdmi([BUILTIN, bmd(modes=only60)], None, 'on', '1080p50')
        self.assertEqual(code, 12, err)
        self.assertIn('1080p50', err)
        self.assertEqual(self.run_hdmi([BUILTIN, bmd(modes=only60)], None, 'on', '1080p60')[0], 0)

    def test_p6b_mode_list_after_the_apply_decides_when_given(self):
        shown = bmd(modes=[MODE_1200], modesAfterApply=[MODE_1200, MODE_1080P60])
        code, out, err = self.run_hdmi([BUILTIN, shown], None, 'on', '1080p60')
        self.assertEqual(code, 0, err)
        self.assertEqual(out['modeToSet'], MODE_1080P60)
        hidden = bmd(modes=MODES, modesAfterApply=[MODE_1200])
        self.assertEqual(self.run_hdmi([BUILTIN, hidden], None, 'on', '1080p60')[0], 12)

    # P7
    def test_p7_mode_picker_takes_the_exact_mode(self):
        crowded = [mode(1920, 1080, 59.94), mode(1920, 1080, 60.0, 3840, 2160), mode(1920, 1200, 60.0),
                   mode(1920, 1080, 60.0), mode(1920, 1080, 49.97), mode(1920, 1080, 50.0)]
        for fmt, want in (('1080p60', mode(1920, 1080, 60.0)), ('1080p50', mode(1920, 1080, 50.0))):
            code, out, err = self.run_hdmi([BUILTIN, bmd(modes=crowded)], None, 'on', fmt)
            self.assertEqual(code, 0, err)
            self.assertEqual(out['modeToSet'], want)

    def test_p7b_only_ntsc_rate_and_hidpi_offered_is_exit_12(self):
        poor = [mode(1920, 1080, 59.94), mode(1920, 1080, 60.0, 3840, 2160), mode(1920, 1200, 60.0)]
        self.assertEqual(self.run_hdmi([BUILTIN, bmd(modes=poor)], None, 'on', '1080p60')[0], 12)

    def test_p7c_refresh_within_0_02_hz_is_accepted(self):
        near = [mode(1920, 1080, 59.99), mode(1920, 1200, 60.0)]
        code, out, err = self.run_hdmi([BUILTIN, bmd(modes=near)], None, 'on', '1080p60')
        self.assertEqual(code, 0, err)
        self.assertEqual(out['modeToSet']['refresh'], 59.99)

    # P8
    def test_p8_fourth_apply_in_60_seconds_is_exit_13(self):
        self.hint([NOW - 5, NOW - 20, NOW - 40])
        code, _, err = self.run_hdmi(None, None, 'on', '1080p60')
        self.assertEqual(code, 13, err)
        self.assertIn('Replug', err)
        self.assertEqual(self.run_hdmi(None, None, 'ensure', '1080p60')[0], 13)

    def test_p8b_two_recent_or_old_applies_do_not_trip_the_guard(self):
        self.hint([NOW - 5, NOW - 20])
        self.assertEqual(self.run_hdmi(None, None, 'on', '1080p60')[0], 0)
        self.hint([NOW - 61, NOW - 70, NOW - 100])
        self.assertEqual(self.run_hdmi(None, None, 'on', '1080p60')[0], 0)

    def test_p8c_applies_of_another_boot_do_not_count(self):
        self.hint([NOW - 5, NOW - 20, NOW - 40], boot='BOOT-OLD')
        self.assertEqual(self.run_hdmi(None, None, 'on', '1080p60')[0], 0)

    def test_p8d_the_guard_does_not_block_a_no_op_ensure(self):
        self.hint([NOW - 5, NOW - 20, NOW - 40])
        code, out, err = self.run_hdmi([BUILTIN, bmd(current=MODE_1080P60)], [service(stripped())], 'ensure', '1080p60')
        self.assertEqual(code, 0, err)
        self.assertFalse(out['willApply'])

    # P9
    def test_p9_ensure_with_the_override_in_force_makes_no_call(self):
        self.hint([NOW - 300])
        code, out, err = self.run_hdmi([BUILTIN, bmd(current=MODE_1080P60)], [service(stripped())], 'ensure', '1080p60')
        self.assertEqual(code, 0, err)
        self.assertEqual(out['state'], 'in-force')
        self.assertFalse(out['willApply'])
        self.assertFalse(out['setMode'])
        self.assertFalse(out['changed'])
        self.assertIsNone(out['modeToSet'])

    def test_p9b_in_force_with_a_different_mode_only_sets_the_mode(self):
        # applying the virtual EDID again would cut the picture for about 3 s
        self.hint([NOW - 300])
        code, out, err = self.run_hdmi([BUILTIN, bmd(current=MODE_1200)], [service(stripped())], 'on', '1080p60')
        self.assertEqual(code, 0, err)
        self.assertFalse(out['willApply'])
        self.assertTrue(out['setMode'])
        self.assertEqual(out['modeToSet'], MODE_1080P60)

    def test_p9g_ensure_leaves_a_mode_changed_elsewhere_alone(self):
        self.hint([NOW - 300])
        for shown in (bmd(current=MODE_1200), bmd(current=MODE_1200, modes=[MODE_1200])):
            code, out, err = self.run_hdmi([BUILTIN, shown], [service(stripped())], 'ensure', '1080p60')
            self.assertEqual(code, 0, err)
            self.assertEqual((out['state'], out['willApply'], out['setMode'], out['modeToSet']), ('in-force', False, False, None))

    def test_p9c_no_frl_and_no_hint_means_not_needed(self):
        code, out, err = self.run_hdmi([BUILTIN, bmd()], [service(stripped())], 'ensure', '1080p60')
        self.assertEqual(code, 0, err)
        self.assertEqual(out['state'], 'not-needed')
        self.assertFalse(out['willApply'])
        self.assertFalse(out['setMode'])

    def test_p9d_frl_back_in_the_live_edid_with_a_hint_applies_again(self):
        self.hint([NOW - 300])  # the override was lost (replug, sleep): the live EDID offers FRL again
        code, out, err = self.run_hdmi(None, None, 'ensure', '1080p60')
        self.assertEqual(code, 0, err)
        self.assertEqual(out['state'], 'needs-override')
        self.assertTrue(out['willApply'])

    def test_p9e_a_hint_of_another_boot_is_not_in_force(self):
        self.hint([NOW - 300], boot='BOOT-OLD')
        code, out, _ = self.run_hdmi([BUILTIN, bmd()], [service(stripped())], 'ensure', '1080p60')
        self.assertEqual((code, out['state']), (0, 'not-needed'))

    def test_p9h_ensure_finishes_a_mode_that_an_apply_left_open(self):
        self.hint([NOW - 5], modePending=True)
        code, out, err = self.run_hdmi([BUILTIN, bmd(current=MODE_1200)], [service(stripped())], 'ensure', '1080p60')
        self.assertEqual(code, 0, err)
        self.assertEqual((out['state'], out['willApply'], out['setMode'], out['modeToSet']), ('in-force', False, True, MODE_1080P60))

    # P10: the input is connected but its display is gone (dark after a reset or a bad replug)
    def test_p10_on_works_on_a_dark_input_and_ensure_does_not_touch_it(self):
        for edid in (physical(), stripped()):
            self.hint([NOW - 300])
            code, out, err = self.run_hdmi([BUILTIN], [service(edid)], 'on', '1080p60')
            self.assertEqual(code, 0, err)
            self.assertEqual((out['willApply'], out['setMode'], out['displayID']), (True, True, None))
            self.assertEqual(self.run_hdmi([BUILTIN], [service(edid)], 'ensure', '1080p60')[0], 3)

    def test_p10b_a_dark_input_keeps_every_other_refusal(self):
        self.assertEqual(self.run_hdmi([display(1, 1552, builtin=True, active=False)], None, 'on', '1080p60')[0], 8)
        self.assertEqual(self.run_hdmi([BUILTIN], [service(), service()], 'on', '1080p60')[0], 6)
        self.assertEqual(self.run_hdmi([BUILTIN], [service(location='Internal')], 'on', '1080p60')[0], 3)
        self.hint([NOW - 5, NOW - 20, NOW - 40])
        self.assertEqual(self.run_hdmi([BUILTIN], None, 'on', '1080p60')[0], 13)

    def test_p10d_a_dark_input_that_needs_no_override_is_exit_3(self):
        self.assertEqual(self.run_hdmi([BUILTIN], [service(stripped())], 'on', '1080p60')[0], 3)

    def test_p10c_status_tells_a_dark_input_from_no_input(self):
        out = self.run_hdmi([BUILTIN], None, 'status')[1]
        self.assertEqual((out['present'], out['input']), (False, True))
        out = self.run_hdmi([BUILTIN], [], 'status')[1]
        self.assertEqual((out['present'], out['input']), (False, False))

    # status
    def test_p9f_another_hdmi_20_device_is_not_in_force(self):
        # Same boot session, override applied to one input, then an ATEM or converter (no FRL of its own) is plugged in.
        other = load_fixture()
        other[BYTE7] = 0x07
        other[10] ^= 0x01  # another product code
        other[127] = (256 - sum(other[:127])) % 256
        fix(other)
        self.hint(applies=[NOW - 10])
        for verb, sets in (('ensure', False), ('on', True)):  # `on` still sets the format the user picked
            code, out, err = self.run_hdmi(None, [service(hexed(other))], verb, '1080p60')
            self.assertEqual(code, 0, err)
            self.assertEqual((out['state'], out['willApply'], out['setMode']), ('not-needed', False, sets))
        code, out, _ = self.run_hdmi(None, [service(hexed(other))], 'status')
        self.assertEqual((code, out['frl'], out['inForce']), (0, 0, False))

    def test_status_reports_without_changing_anything(self):
        code, out, err = self.run_hdmi(None, None, 'status')
        self.assertEqual(code, 0, err)
        self.assertEqual((out['present'], out['frl'], out['inForce'], out['applied']), (True, 5, False, False))
        self.assertEqual(out['mode'], MODE_1200)
        self.hint([NOW - 300])
        code, out, _ = self.run_hdmi([BUILTIN, bmd(current=MODE_1080P60)], [service(stripped())], 'status')
        self.assertEqual((out['present'], out['frl'], out['inForce'], out['applied']), (True, 0, True, True))
        self.assertEqual(out['mode'], MODE_1080P60)
        code, out, _ = self.run_hdmi([BUILTIN], [], 'status')
        self.assertEqual((code, out['present']), (0, False))
        self.assertEqual(self.run_hdmi([BUILTIN, bmd(7), bmd(8)], None, 'status')[0], 6)

    def test_status_booleans_are_json_booleans(self):
        # the app decodes them strictly; 0 and 1 would make the state unreadable
        self.hint([NOW - 300])
        for services in (None, [service(stripped())]):
            out = self.run_hdmi(None, services, 'status')[1]
            for key in ('present', 'applied', 'inForce'):
                self.assertIsInstance(out[key], bool, key)

    def test_status_lists_the_formats_the_mac_offers(self):
        self.assertEqual(self.run_hdmi(None, None, 'status')[1]['formats'], ['1080p50', '1080p60'])
        poor = [mode(1920, 1080, 59.94), MODE_1200, mode(1920, 1080, 50.0)]
        self.assertEqual(self.run_hdmi([BUILTIN, bmd(modes=poor)], None, 'status')[1]['formats'], ['1080p50'])
        self.assertEqual(self.run_hdmi([BUILTIN], [], 'status')[1]['formats'], [])

    def test_no_serial_is_printed(self):
        edid = load_fixture()
        edid[12:16] = bytes([0xDE, 0xAD, 0xBE, 0xEF])  # serial field
        fix(edid, 0)
        code, _, _ = self.run_hdmi(None, [service(hexed(edid))], 'status')
        done = subprocess.run([str(self.helper), 'hdmi', 'status', '--snapshot', str(self.state / ('snap%d.json' % self.counter)),
                               '--state-dir', str(self.state)], capture_output=True, text=True)
        self.assertEqual(code, 0)
        self.assertNotIn('dead', (done.stdout + done.stderr).lower())

    # a build whose private symbol is misspelled
    def test_misspelled_symbol_exits_9_with_a_plain_sentence(self):
        folder = Path(tempfile.mkdtemp(prefix='ms-badsym-', dir=self.work))
        bad = build_helper(folder, extra=('-DMS_HDMI_SET_SYMBOL="IOAVServiceSetVirtualEDIDModeX"',))
        try:
            code, _, err = self.run_hdmi(None, None, 'on', '1080p60', '--dry-run', helper=bad)
            self.assertEqual(code, 9, err)
            self.assertIn('Input switching is unaffected', err)
            self.assertEqual(len(err.strip().splitlines()), 1)
            # the good build with the same snapshot passes
            self.assertEqual(self.run_hdmi(None, None, 'on', '1080p60', '--dry-run')[0], 0)
        finally:
            shutil.rmtree(folder, ignore_errors=True)


if __name__ == '__main__':
    unittest.main()
