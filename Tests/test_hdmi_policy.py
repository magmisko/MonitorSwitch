"""Policy of the HDMI version verbs (docs/hdmi-version.md).
Runs `ddc-bridge hdmi status|limit|ensure ... --snapshot FILE --state-dir DIR`. A snapshot implies a dry run:
the private IOAVService call, the display configuration and the hint file are never touched.

Snapshot JSON (test only): the display snapshot of the disconnect tests plus
  "now": epoch seconds (the injectable clock of the loop guard),
  "avServices": [{"location": "External", "transport": "HDMI", "edid": "<hex>"}],
  per display "modes" and "currentMode" (width, height, pixelWidth, pixelHeight, refresh),
  per display optional "modesAfterApply" and "modeAfterApply" (what the Mac offers and shows once the limit is in force).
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
from test_hdmi_edid import BYTE7, HF, fix, load_fixture  # noqa: E402

NOW = 1_000_000
BOOT = 'BOOT-A'
BMD, ACME, AUS = 2468, (1 << 10) | (3 << 5) | 13, 1715  # ACM: a made-up monitor
CARD, MONITOR = 'BMD-0000', 'ACM-1234'


def hexed(edid):
    return bytes(edid).hex()


def limited(edid, level='2.0'):
    edid = bytearray(edid)
    edid[BYTE7] &= 0x0F
    if level == '1.4':
        edid[HF + 5] = 0
        edid[HF + 6] &= 0x17
    return fix(edid)


def monitor_edid():
    edid = load_fixture()
    edid[8], edid[9], edid[10], edid[11] = ACME >> 8, ACME & 0xFF, 0x34, 0x12
    return fix(edid, 0)


def mode(w, h, hz, pw=None, ph=None):
    return {'width': w, 'height': h, 'pixelWidth': pw or w, 'pixelHeight': ph or h, 'refresh': hz}


def argument(m):
    return '%dx%d/%dx%d@%s' % (m['width'], m['height'], m['pixelWidth'], m['pixelHeight'], m['refresh'])


WUXGA, HD60, HD50, UHD60 = mode(1920, 1200, 60.0), mode(1920, 1080, 60.0), mode(1920, 1080, 50.0), mode(3840, 2160, 60.0)
MODES = [WUXGA, HD60, HD50, UHD60]


def display(i, vendor, model=1, builtin=False, active=True, virtual=False, **extra):
    return {'id': i, 'vendor': vendor, 'model': model, 'builtin': builtin, 'active': active, 'main': builtin, 'mirrorOf': 0, 'virtual': virtual, **extra}


def card(i=7, current=WUXGA, modes=MODES, **extra):
    return display(i, BMD, 0, modes=modes, currentMode=current, **extra)


def monitor(i=8, current=UHD60, modes=MODES, **extra):
    return display(i, ACME, 0x1234, modes=modes, currentMode=current, **extra)


def service(edid=None, location='External', transport='HDMI'):
    return {'location': location, 'transport': transport, 'edid': hexed(edid if edid is not None else load_fixture())}


BUILTIN = display(1, 1552, builtin=True)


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

    def hint(self, applies=(NOW - 300,), boot=BOOT, device=CARD, edid=None, limit='2.0', own=None, **extra):
        edid = limited(load_fixture(), limit) if edid is None else edid
        own = own if own is not None else load_fixture()
        undo = {str(i): own[i] for i in range(len(edid)) if own[i] != edid[i]}
        (self.state / 'hdmi.json').write_text(json.dumps({'bootId': boot, 'devices': {device: {
            'limit': limit, 'undo': undo, 'applies': list(applies), 'edidSHA256': hashlib.sha256(bytes(edid)).hexdigest(), **extra}}}))

    def run_hdmi(self, displays=None, services=None, *args, helper=None):
        self.counter += 1
        snap = self.state / ('snap%d.json' % self.counter)
        snap.write_text(json.dumps({'bootId': BOOT, 'now': NOW, 'displays': displays if displays is not None else [BUILTIN, card()],
                                    'avServices': services if services is not None else [service()]}))
        cmd = [str(helper or self.helper), 'hdmi', *args, '--snapshot', str(snap), '--state-dir', str(self.state)]
        done = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
        return done.returncode, json.loads(done.stdout) if done.stdout.strip() else None, done.stderr

    def ok(self, *args, **kw):
        code, out, err = self.run_hdmi(*args, **kw)
        self.assertEqual(code, 0, err)
        return out

    def refused(self, code, *args):
        got, out, err = self.run_hdmi(*args)
        self.assertEqual(got, code, err)
        self.assertIsNone(out)
        self.assertEqual(len(err.strip().splitlines()), 1, 'one plain sentence')
        return err

    def status(self, *args):
        return self.ok(*(args or (None, None)), 'status')['devices']

    # Which devices are listed
    def test_a_card_and_a_monitor_on_hdmi_are_both_listed(self):
        found = self.status([BUILTIN, card(), monitor()], [service(), service(monitor_edid())])
        self.assertEqual([(d['id'], d['level'], d['native'], d['limit'], d['dark'], d['ambiguous']) for d in found],
                         [(CARD, '2.1', '2.1', None, False, False), (MONITOR, '2.1', '2.1', None, False, False)])
        self.assertEqual((found[0]['name'], found[0]['mode'], found[1]['mode']), ('BMD HDMI', WUXGA, UHD60))

    def test_a_monitor_on_displayport_is_not_listed_even_with_an_hdmi_block(self):
        for transport in ('DP', ''):
            self.assertEqual(self.status([BUILTIN, monitor()], [service(monitor_edid(), transport=transport)]), [])
            self.refused(3, [BUILTIN, monitor()], [service(monitor_edid(), transport=transport)], 'limit', MONITOR, '2.0')

    def test_another_model_of_the_same_maker_is_another_display(self):
        other = display(9, ACME, 0x9999, modes=MODES, currentMode=HD50)
        for displays in ([BUILTIN, other, monitor()], [BUILTIN, monitor(), other]):
            found = self.status(displays, [service(monitor_edid())])
            self.assertEqual([(d['id'], d['ambiguous'], d['mode']) for d in found], [(MONITOR, False, UHD60)])
            self.assertEqual(self.ok(displays, [service(monitor_edid())], 'limit', MONITOR, '2.0')['displayID'], 8)
        self.assertTrue(self.status([BUILTIN, other], [service(monitor_edid())])[0]['dark'])

    def test_an_internal_service_and_the_built_in_display_are_never_a_target(self):
        self.refused(3, None, [service(location='Embedded')], 'limit', CARD, '2.0')
        fake = display(1, BMD, 0, builtin=True, modes=MODES, currentMode=WUXGA)
        self.assertTrue(self.status([fake, display(5, AUS)], None)[0]['dark'])
        self.assertIsNone(self.ok([fake, display(5, AUS)], None, 'limit', CARD, '2.0')['displayID'])

    def test_levels(self):
        for edid, level in ((load_fixture(), '2.1'), (limited(load_fixture()), '2.0'), (limited(load_fixture(), '1.4'), '1.4')):
            self.assertEqual(self.status(None, [service(edid)])[0]['level'], level)
        dvi = load_fixture()[:128]
        dvi[126] = 0
        self.assertEqual(self.status(None, [service(fix(dvi, 0))]), [], 'DVI has no HDMI mode')

    def test_two_devices_of_one_model_are_refused_and_said(self):
        for displays, services in (([BUILTIN, card(7), card(9)], None), (None, [service(), service()])):
            found = self.status(displays, services)
            self.assertEqual([(d['id'], d['ambiguous']) for d in found], [(CARD, True)])
            self.refused(6, displays, services, 'limit', CARD, '2.0')

    def test_one_unreadable_device_does_not_hide_the_others(self):
        broken = load_fixture()
        broken[255] ^= 1
        found = self.status([BUILTIN, card(), monitor()], [service(broken), service(monitor_edid())])
        self.assertEqual([(d['id'], d['level']) for d in found], [(CARD, None), (MONITOR, '2.1')])
        self.refused(15, None, [service(broken)], 'limit', CARD, '2.0')

    def test_a_device_with_a_broken_base_block_is_listed_as_unreadable(self):
        checksum, short = load_fixture(), load_fixture()[:128]
        checksum[127] ^= 1
        for edid in (checksum, short):
            self.assertEqual([(d['id'], d['level']) for d in self.status(None, [service(edid)])], [(CARD, None)])
            self.refused(15, None, [service(edid)], 'limit', CARD, '2.0')

    def test_status_booleans_are_json_booleans_and_no_serial_is_printed(self):
        edid = load_fixture()
        edid[12:16] = bytes([0xDE, 0xAD, 0xBE, 0xEF])
        code, out, err = self.run_hdmi(None, [service(fix(edid, 0))], 'status')
        for key in ('dark', 'ambiguous', 'pending'):
            self.assertIsInstance(out['devices'][0][key], bool, key)
        for text in ('dead', '3735928559', '4022250974'):
            self.assertNotIn(text, (json.dumps(out) + err).lower())

    # Setting a limit
    def test_a_limit_is_planned_for_the_chosen_device_only(self):
        both = [BUILTIN, card(), monitor()], [service(), service(monitor_edid())]
        for device, i in ((CARD, 7), (MONITOR, 8)):
            for level in ('2.0', '1.4'):
                out = self.ok(*both, 'limit', device, level, '--dry-run')
                self.assertEqual((out['state'], out['limit'], out['willApply'], out['changed'], out['displayID'], out['dryRun']), ('needs-change', level, True, False, i, True))
        self.assertFalse((self.state / 'hdmi.json').exists(), 'a dry run never writes the hint')

    def test_the_device_must_be_connected(self):
        self.refused(3, None, None, 'limit', MONITOR, '2.0')
        self.refused(3, None, [], 'limit', CARD, '2.0')

    def test_nothing_is_applied_when_the_device_offers_no_more(self):
        for edid, level in ((limited(load_fixture()), '2.0'), (limited(load_fixture(), '1.4'), '2.0'), (limited(load_fixture(), '1.4'), '1.4')):
            for verb in ('limit', 'ensure'):
                out = self.ok(None, [service(edid)], verb, CARD, level, '--mode', argument(HD50))
                self.assertEqual((out['state'], out['willApply'], out['modeToSet']), ('not-needed', False, None))

    def test_in_force_is_left_alone_whatever_the_resolution(self):
        self.hint([NOW - 5, NOW - 20, NOW - 40])  # not even the loop guard matters
        for verb in ('limit', 'ensure'):
            for current in MODES:
                out = self.ok([BUILTIN, card(current=current)], [service(limited(load_fixture()))], verb, CARD, '2.0', '--mode', argument(HD60))
                self.assertEqual((out['state'], out['willApply'], out['modeToSet']), ('in-force', False, None))

    def test_status_in_force_keeps_what_the_device_can_do(self):
        self.hint()
        d = self.status(None, [service(limited(load_fixture()))])[0]
        self.assertEqual((d['level'], d['native'], d['limit']), ('2.0', '2.1', '2.0'))

    def test_every_version_is_reached_from_every_other(self):
        own = load_fixture()
        edids = {'2.1': own, '2.0': limited(own), '1.4': limited(own, '1.4')}
        for now, live in edids.items():
            self.hint(edid=live, limit=None if now == '2.1' else now)
            for verb in ('limit', 'ensure'):
                for wanted, target in edids.items():
                    out = self.ok(None, [service(live)], verb, CARD, wanted)
                    self.assertEqual((out['willApply'], out['edidSHA256']), (now != wanted, hashlib.sha256(bytes(target)).hexdigest()), (now, wanted))

    def test_the_way_up_gives_back_the_devices_own_data_byte_for_byte(self):
        own = monitor_edid()
        own[12:16] = bytes([1, 2, 3, 4])
        fix(own, 0)
        self.hint(device=MONITOR, edid=limited(own, '1.4'), limit='1.4', own=own)
        self.assertNotIn('01020304', (self.state / 'hdmi.json').read_text())
        out = self.ok([BUILTIN, monitor()], [service(limited(own, '1.4'))], 'limit', MONITOR, '2.1')
        self.assertEqual((out['state'], out['edidSHA256']), ('needs-change', hashlib.sha256(bytes(own)).hexdigest()))

    def test_after_a_change_that_macos_did_not_take_the_old_record_still_counts(self):
        own, two, four = load_fixture(), limited(load_fixture()), limited(load_fixture(), '1.4')
        sha = lambda e: hashlib.sha256(bytes(e)).hexdigest()
        undo = lambda e: {str(i): own[i] for i in range(len(e)) if own[i] != e[i]}
        for live, level, target in ((two, '2.0', own), (four, '1.4', two), (four, '1.4', own), (own, None, two)):
            previous = {'edidSHA256': sha(live), 'undo': undo(live), **({'limit': level} if level else {})}
            self.hint(edid=target, limit=None, previous=previous, modePending=True)
            d = self.status(None, [service(live)])[0]
            self.assertEqual((d['native'], d['level'], d['limit'], d['pending']), ('2.1', level or '2.1', level, False))
            for screens in (None, [BUILTIN]):  # also when the display did not come back
                out = self.ok(screens, [service(live)], 'limit', CARD, '2.1')
                self.assertEqual(out['edidSHA256'], sha(own))
                self.assertEqual(out['willApply'], live is not own or screens is not None)

    def test_a_damaged_record_is_not_used(self):
        live = [service(limited(load_fixture()))]
        own, two = load_fixture(), limited(load_fixture())
        full = {str(i): own[i] for i in range(len(two)) if own[i] != two[i]}
        base = {'9': own[9] ^ 1, '127': (own[127] + own[9] - (own[9] ^ 1)) & 255}  # a valid checksum, but the base block is never ours
        for undo in ({**full, **base}, {**full, str(BYTE7): full[str(BYTE7)] + 256}, {'9': 1}, {'300': 1}, {str(BYTE7): 256}, {str(BYTE7): 'x'}, {str(BYTE7): 0x50}, [], None):  # the last byte change breaks the checksum
            self.hint()
            record = json.loads((self.state / 'hdmi.json').read_text())
            record['devices'][CARD]['undo'] = undo
            (self.state / 'hdmi.json').write_text(json.dumps(record))
            self.assertEqual(self.status(None, live)[0]['native'], '2.0', undo)
            self.assertFalse(self.ok(None, live, 'limit', CARD, '2.1')['willApply'], undo)

    def test_a_lost_limit_is_applied_again(self):
        self.hint()
        out = self.ok(None, None, 'ensure', CARD, '2.0')
        self.assertEqual((out['state'], out['willApply']), ('needs-change', True))

    def test_a_hint_of_another_boot_or_another_device_is_not_ours(self):
        self.hint(boot='BOOT-OLD')
        self.assertIsNone(self.status(None, [service(limited(load_fixture()))])[0]['limit'])
        other = limited(load_fixture())
        other[12] ^= 1  # another unit of the same model that has no HDMI 2.1 of its own
        self.hint()
        self.assertIsNone(self.status(None, [service(fix(other, 0))])[0]['limit'])

    def test_a_hint_of_the_first_16_build_is_ignored(self):
        (self.state / 'hdmi.json').write_text(json.dumps({'bootId': BOOT, 'format': '1080p60', 'applies': [NOW], 'edidSHA256': 'x', 'time': NOW}))
        self.assertIsNone(self.status()[0]['limit'])

    def test_the_only_lit_display_is_never_limited(self):
        for displays in ([monitor()], [monitor(), display(2, 1552, builtin=True, active=False)], [monitor(), display(2, 0xFFFFFFFF, virtual=True)], [monitor(), card()]):
            self.refused(8, displays, [service(monitor_edid())], 'limit', MONITOR, '2.0')
        self.hint(device=MONITOR, edid=limited(monitor_edid()), own=monitor_edid())
        self.ok([monitor()], [service(limited(monitor_edid()))], 'ensure', MONITOR, '2.0')  # nothing changes, so nothing to refuse
        self.refused(8, [monitor()], [service(limited(monitor_edid()))], 'limit', MONITOR, '2.1')

    def test_the_fourth_automatic_apply_in_60_seconds_is_exit_13(self):
        self.hint([NOW - 5, NOW - 20, NOW - 40])
        self.assertIn('Replug', self.refused(13, None, None, 'ensure', CARD, '2.0'))
        self.assertTrue(self.ok(None, None, 'limit', CARD, '2.0')['willApply'], 'a click is no loop')
        both = [BUILTIN, card(), monitor()], [service(), service(monitor_edid())]
        self.ok(*both, 'ensure', MONITOR, '2.0')  # each device has its own guard
        for applies, boot in (([NOW - 5, NOW - 20], BOOT), ([NOW - 61, NOW - 70, NOW - 100], BOOT), ([NOW - 5, NOW - 20, NOW - 40], 'BOOT-OLD')):
            self.hint(applies, boot=boot)
            self.ok(None, None, 'ensure', CARD, '2.0')

    # The resolution after an apply
    def test_the_last_resolution_is_put_back(self):
        out = self.ok([BUILTIN, card(modeAfterApply=WUXGA)], None, 'ensure', CARD, '2.0', '--mode', argument(UHD60))
        self.assertEqual(out['modeToSet'], UHD60)
        hidpi = mode(1920, 1080, 60.0, 3840, 2160)
        out = self.ok([BUILTIN, monitor(modeAfterApply=UHD60, modes=[HD60, hidpi, UHD60])], [service(monitor_edid())], 'limit', MONITOR, '2.0', '--mode', argument(hidpi))
        self.assertEqual(out['modeToSet'], hidpi)

    def test_the_resolution_macos_restored_is_left_alone(self):
        self.assertIsNone(self.ok([BUILTIN, card(modeAfterApply=UHD60)], None, 'ensure', CARD, '2.0', '--mode', argument(UHD60))['modeToSet'])

    def test_a_resolution_the_limited_link_does_not_offer_is_not_forced(self):
        out = self.ok([BUILTIN, card(modeAfterApply=HD60, modesAfterApply=[HD60, HD50])], None, 'limit', CARD, '1.4', '--mode', argument(UHD60))
        self.assertIsNone(out['modeToSet'])
        self.assertIs(out['modeRestored'], False, 'said, not hidden')
        self.assertIs(self.ok([BUILTIN, card(modeAfterApply=HD60)], None, 'limit', CARD, '2.0', '--mode', argument(UHD60))['modeRestored'], True)

    def test_a_capture_input_never_stays_at_1920x1200_when_the_last_resolution_is_gone(self):
        out = self.ok([BUILTIN, card(modeAfterApply=WUXGA, modesAfterApply=[WUXGA, HD60])], None, 'limit', CARD, '1.4', '--mode', argument(UHD60))
        self.assertEqual((out['modeToSet'], out['modeRestored']), (HD60, False))
        self.assertIsNone(self.ok([BUILTIN, card(modes=[WUXGA])], None, 'limit', CARD, '2.0')['modeToSet'], 'not offered, so not promised')

    def test_without_a_known_resolution_the_mac_decides_except_1920x1200_on_a_capture_input(self):
        self.assertIsNone(self.ok([BUILTIN, monitor(modeAfterApply=WUXGA)], [service(monitor_edid())], 'limit', MONITOR, '2.0')['modeToSet'])
        self.assertEqual(self.ok([BUILTIN, card(modeAfterApply=WUXGA)], None, 'limit', CARD, '2.0')['modeToSet'], HD60)
        for fine in (HD60, HD50, UHD60):
            self.assertIsNone(self.ok([BUILTIN, card(modeAfterApply=fine)], None, 'limit', CARD, '2.0')['modeToSet'])
        scaled = mode(1920, 1080, 60.0, 3840, 2160)
        self.assertEqual(self.ok([BUILTIN, card(modeAfterApply=scaled)], None, 'limit', CARD, '2.0')['modeToSet'], HD60)

    def test_59_94_is_not_60(self):
        ntsc = mode(1920, 1080, 59.94)
        out = self.ok([BUILTIN, card(modeAfterApply=HD60, modes=[HD60, ntsc])], None, 'limit', CARD, '2.0', '--mode', argument(ntsc))
        self.assertEqual(out['modeToSet'], ntsc)

    def test_an_apply_that_stopped_halfway_is_finished(self):
        self.hint([NOW - 5], modePending=True)
        services = [service(limited(load_fixture()))]
        self.assertTrue(self.status(None, services)[0]['pending'])
        out = self.ok(None, services, 'ensure', CARD, '2.0', '--mode', argument(UHD60))
        self.assertEqual((out['willApply'], out['modeToSet']), (False, UHD60))

    # A connected input whose display is gone
    def test_a_click_works_on_a_dark_input_and_ensure_does_not_touch_it(self):
        self.hint()
        for edid in (load_fixture(), limited(load_fixture())):
            for transport in ('HDMI', ''):  # macOS may forget how a dark input is connected; the hint vouches for it
                self.assertTrue(self.status([BUILTIN], [service(edid, transport=transport)])[0]['dark'])
                out = self.ok([BUILTIN], [service(edid, transport=transport)], 'limit', CARD, '2.0')
                self.assertEqual((out['willApply'], out['displayID']), (True, None))
                self.refused(3, [BUILTIN], [service(edid, transport=transport)], 'ensure', CARD, '2.0')

    def test_a_dark_input_keeps_every_other_refusal(self):
        self.refused(8, [display(1, 1552, builtin=True, active=False)], None, 'limit', CARD, '2.0')
        self.refused(3, [BUILTIN], [service(limited(load_fixture()))], 'limit', CARD, '2.0')
        self.refused(3, [BUILTIN], [service(transport='')], 'limit', CARD, '2.0')

    # Usage, missing private call
    def test_usage(self):
        for args in ((), ('limit',), ('limit', CARD), ('limit', CARD, '2.2'), ('limit', CARD, 'x'), ('ensure', CARD, '2.0', 'x'), ('reset', CARD), ('bogus',), ('on', '1080p60'),
                     ('limit', CARD, '2.0', '--mode'), ('limit', CARD, '2.0', '--mode', '1920x1080'), ('limit', CARD, '2.0', '--mode', '1920x1080/1920x1080@60x'),
                     ('limit', CARD, '2.0', '--mode', '0x0/0x0@60')):
            self.assertIn('Usage', self.refused(2, None, None, *args), args)

    def test_misspelled_symbol_exits_9_with_a_plain_sentence(self):
        folder = Path(tempfile.mkdtemp(prefix='ms-badsym-', dir=self.work))
        bad = build_helper(folder, extra=('-DMS_HDMI_SET_SYMBOL="IOAVServiceSetVirtualEDIDModeX"',))
        code, _, err = self.run_hdmi(None, None, 'limit', CARD, '2.0', '--dry-run', helper=bad)
        self.assertEqual(code, 9, err)
        self.assertIn('Input switching is unaffected', err)


if __name__ == '__main__':
    unittest.main()
