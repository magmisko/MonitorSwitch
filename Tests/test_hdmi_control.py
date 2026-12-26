"""Behaviour of the "Blackmagic HDMI" menu logic (HDMIControl.swift) with a fake helper; no display is touched."""
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform == 'darwin', 'needs macOS to build and run the menu logic')
class HdmiControlTests(unittest.TestCase):
    def test_menu_logic(self):
        work = Path(tempfile.mkdtemp(prefix='ms-control-'))
        try:
            shutil.copy(ROOT / 'Tests' / 'hdmi_control_tests.swift', work / 'main.swift')
            built = subprocess.run(['xcrun', 'swiftc', '-target', 'arm64-apple-macos14.0', str(ROOT / 'HDMIControl.swift'), str(work / 'main.swift'), '-o', str(work / 'run')],
                                   capture_output=True, text=True)
            self.assertEqual(built.returncode, 0, built.stderr)
            done = subprocess.run([str(work / 'run')], capture_output=True, text=True, timeout=60)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        finally:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == '__main__':
    unittest.main()
