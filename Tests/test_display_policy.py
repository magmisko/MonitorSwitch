"""Display disconnect policy (F1-F18). Runs the built helper with --snapshot fixtures (which implies a dry run):
the private display call is never reached and no real display is touched.

DDC_BRIDGE=/path/to/ddc-bridge selects a prebuilt helper; otherwise the test compiles one into a temp folder.
"""
import json
import os
import shutil
import sys
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / 'Tests' / 'fixtures'
PG = 'asus-pg42uq'
SYNTHETIC_BUILTIN = {
    'id': 'test-builtin', 'manufacturer': 'APP', 'productID': 40000, 'name': 'Built-in', 'ports': [{'name': 'X', 'code': 1}],
    'controls': [], 'disconnect': True, 'verification': 'synthetic test profile',
}


def build_helper(folder, extra=()):
    out = Path(folder) / 'ddc-bridge'
    sources = ['DDCBridge.m', 'Vendor/m1ddc/ioregistry.m']
    if (ROOT / 'DisplayConnection.m').exists():
        sources.append('DisplayConnection.m')
    if (ROOT / 'HDMILink.m').exists():
        sources.append('HDMILink.m')
    subprocess.run(['xcrun', 'clang', '-Os', '-fmodules', '-I', 'Vendor/m1ddc', *sources, '-framework', 'Foundation',
                    '-framework', 'IOKit', '-framework', 'CoreGraphics', '-framework', 'CoreDisplay', *extra, '-o', str(out)],
                   cwd=ROOT, check=True, capture_output=True)
    return out


@unittest.skipUnless(sys.platform == 'darwin', 'needs macOS to build and run the helper')
class DisplayPolicyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.work = Path(tempfile.mkdtemp(prefix='ms-policy-'))
        cls.helper = cls.work / 'ddc-bridge'
        prebuilt = os.environ.get('DDC_BRIDGE')
        if prebuilt:
            shutil.copy(prebuilt, cls.helper)
        else:
            shutil.move(build_helper(cls.work), cls.helper)
        (cls.work / 'monitors.json').write_text((ROOT / 'monitors.json').read_text())
        # a second helper whose catalog also has a profile matching the built-in display (F12 only)
        (cls.work / 'builtin').mkdir()
        shutil.copy(cls.helper, cls.work / 'builtin' / 'ddc-bridge')
        catalog = json.loads((ROOT / 'monitors.json').read_text())
        catalog['monitors'].append(SYNTHETIC_BUILTIN)
        (cls.work / 'builtin' / 'monitors.json').write_text(json.dumps(catalog))

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.work, ignore_errors=True)

    def setUp(self):
        self.state = Path(tempfile.mkdtemp(prefix='ms-state-', dir=self.work))

    def hint(self, profile=PG, display=5, boot='BOOT-A'):
        (self.state / 'disconnected.json').write_text(json.dumps(
            {'profile': profile, 'displayID': display, 'bootId': boot, 'wasMain': True, 'time': 1}))

    def run_verb(self, fixture, *args, helper=None):
        cmd = [str(helper or self.helper), *args, '--snapshot', str(FIXTURES / (fixture + '.json')), '--state-dir', str(self.state)]
        done = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
        out = json.loads(done.stdout) if done.stdout.strip() else None
        return done.returncode, out, done.stderr

    def hint_exists(self):
        return (self.state / 'disconnected.json').exists()

    def test_f1_main_display_allowed_and_reported(self):
        code, out, _ = self.run_verb('f1_builtin_pg_main_a6', 'disconnect', PG)
        self.assertEqual(code, 0)
        self.assertTrue(out['wasMain'])
        self.assertEqual(out['displayID'], 5)
        self.assertEqual(sorted(out['remaining']), [1, 3])

    def test_f2_builtin_stays_lit(self):
        code, out, _ = self.run_verb('f2_builtin_pg', 'disconnect', PG)
        self.assertEqual(code, 0)
        self.assertFalse(out['wasMain'])

    def test_f3_only_display_refused(self):
        code, out, err = self.run_verb('f3_pg_alone', 'disconnect', PG)
        self.assertEqual(code, 8)
        self.assertIn('Refused', err)

    def test_f4_only_its_mirror_remains_refused(self):
        self.assertEqual(self.run_verb('f4_only_mirror_remains', 'disconnect', PG)[0], 8)

    def test_f5_two_supported_is_ambiguous(self):
        self.assertEqual(self.run_verb('f5_two_supported', 'disconnect', PG)[0], 6)

    def test_f5b_online_plus_soft_disconnected_is_ambiguous(self):
        self.hint(profile=PG, display=5)
        self.assertEqual(self.run_verb('f5b_pa_online_pg_hinted', 'disconnect', PG)[0], 6)

    def test_f6_no_supported_monitor(self):
        code, _, _ = self.run_verb('f6_none', 'disconnect', PG)
        self.assertEqual(code, 3)

    def test_f7_hint_and_not_online(self):
        self.hint()
        code, out, _ = self.run_verb('f7_pg_absent_with_a6', 'disconnect', PG)
        self.assertEqual((code, out['changed'], out['state']), (0, False, 'disconnected'))
        code, out, _ = self.run_verb('f7_pg_absent_with_a6', 'reconnect', PG)
        self.assertEqual(code, 0)
        self.assertEqual(out['candidates'][:3], [5, 2, 4])  # hinted id first, then 1-32 minus online ids (1, 3, 5 removed)
        self.assertNotIn(1, out['candidates'])
        self.assertNotIn(3, out['candidates'])
        self.assertEqual(out['candidates'].count(5), 1)
        self.assertEqual(out['candidates'][-1], 32)

    def test_f7b_reconnect_without_hint_sweeps(self):
        code, out, _ = self.run_verb('f7_pg_absent_with_a6', 'reconnect', PG)
        self.assertEqual(code, 0)
        self.assertEqual(out['candidates'][:3], [2, 4, 5])
        code, out, _ = self.run_verb('f7_pg_absent_with_a6', 'reconnect-all')
        self.assertEqual(out['candidates'][:3], [2, 4, 5])

    def test_f8_hint_from_another_boot_is_ignored_and_removed(self):
        self.hint(boot='BOOT-OLD')
        code, out, _ = self.run_verb('f7_pg_absent_with_a6', 'disconnect', PG)
        self.assertEqual(code, 3)
        self.assertFalse(self.hint_exists())
        self.hint(boot='BOOT-OLD')
        code, out, _ = self.run_verb('f7_pg_absent_with_a6', 'reconnect', PG)
        self.assertEqual(out['candidates'][:2], [2, 4])  # hinted id 5 is not preferred any more
        self.assertFalse(self.hint_exists())

    def test_f8b_status_ignores_stale_boot(self):
        self.hint(boot='BOOT-OLD')
        code, out, _ = self.run_verb('f7_pg_absent_with_a6', 'status', PG)
        self.assertEqual(out['state'], 'absent')

    def test_f9_online_with_stale_hint_is_noop_and_removes_hint(self):
        self.hint()
        code, out, _ = self.run_verb('f9_pg_online', 'reconnect', PG)
        self.assertEqual((code, out['changed'], out['state']), (0, False, 'connected'))
        self.assertFalse(self.hint_exists())

    def test_f10_unknown_profile_id(self):
        self.assertEqual(self.run_verb('f2_builtin_pg', 'disconnect', 'no-such-profile')[0], 3)

    def test_f10b_profile_without_disconnect_is_usage_error(self):
        self.assertEqual(self.run_verb('f2_builtin_pg', 'disconnect', 'asus-pa329cv')[0], 2)

    def test_f11_virtual_display_does_not_count(self):
        self.assertEqual(self.run_verb('f11_only_virtual_remains', 'disconnect', PG)[0], 8)

    def test_f14_blackmagic_display_is_not_a_lit_screen(self):
        # A Blackmagic capture input is not a screen: PG42UQ plus BMD only means the Mac would go dark.
        code, _, err = self.run_verb('f14_pg_and_bmd_only', 'disconnect', PG)
        self.assertEqual(code, 8)
        self.assertIn('Refused', err)

    def test_f12_builtin_target_refused(self):
        code, _, err = self.run_verb('f12_builtin_target', 'disconnect', 'test-builtin', helper=self.work / 'builtin' / 'ddc-bridge')
        self.assertEqual(code, 8)
        self.assertIn('built-in', err)

    def test_f13_vendor_number_of_aus(self):
        code, out, _ = self.run_verb('f2_builtin_pg', 'disconnect', PG)
        self.assertEqual((out['vendor'], out['model']), (1715, 17120))

    def test_status_is_exit_codes(self):
        self.assertEqual(self.run_verb('f2_builtin_pg', 'status', PG, '--is', 'connected')[0], 0)
        self.assertEqual(self.run_verb('f2_builtin_pg', 'status', PG, '--is', 'disconnected')[0], 1)
        self.hint()
        self.assertEqual(self.run_verb('f7_pg_absent_with_a6', 'status', PG, '--is', 'disconnected')[0], 0)
        (self.state / 'disconnected.json').unlink()
        self.assertEqual(self.run_verb('f6_none', 'status', PG, '--is', 'absent')[0], 0)

    def test_info_reports_soft_disconnected(self):
        self.hint()
        code, out, _ = self.run_verb('f7_pg_absent_with_a6', 'info')
        self.assertEqual((code, [(m['profile'], m['connection'], m['input']) for m in out['monitors']]), (0, [(PG, 'disconnected', None)]))

    # F15-F18: one monitor was disconnected in software, then the Mac is connected to a different supported monitor, same boot session.
    def test_f15_info_lists_the_other_monitor_and_the_way_back_for_the_disconnected_one(self):
        self.hint()
        code, out, err = self.run_verb('f5b_pa_online_pg_hinted', 'info')
        self.assertEqual(code, 0, err)
        self.assertEqual([(m['profile'], m['connection']) for m in out['monitors']], [('asus-pa329cv', 'connected'), (PG, 'disconnected')])
        self.assertTrue(self.hint_exists())  # still needed to reconnect the first monitor later

    def test_f16_status_of_another_monitor_keeps_the_hint(self):
        self.hint()
        code, out, _ = self.run_verb('f5b_pa_online_pg_hinted', 'status', 'asus-pa329cv')
        self.assertEqual((code, out['state']), (0, 'connected'))
        self.assertTrue(self.hint_exists())
        self.assertEqual(self.run_verb('f5b_pa_online_pg_hinted', 'status', PG)[1]['state'], 'disconnected')

    def test_f17_status_removes_its_own_stale_hint(self):
        self.hint()
        self.assertEqual(self.run_verb('f9_pg_online', 'status', PG)[1]['state'], 'connected')
        self.assertFalse(self.hint_exists())

    def test_f18_info_lists_every_connected_monitor(self):
        for hinted in (True, False):
            if hinted:
                self.hint()
            else:
                (self.state / 'disconnected.json').unlink()
            code, out, err = self.run_verb('f5_two_supported', 'info')
            self.assertEqual(code, 0, err)
            self.assertEqual({m['profile']: m['connection'] for m in out['monitors']}, {PG: 'connected', 'asus-pa329cv': 'connected'})

    def test_dry_run_leaves_no_hint(self):
        self.run_verb('f2_builtin_pg', 'disconnect', PG)
        self.assertFalse(self.hint_exists())


if __name__ == '__main__':
    unittest.main()
