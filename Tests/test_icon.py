import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent


class IconTests(unittest.TestCase):
    def check(self, change=lambda icon: None):
        with tempfile.TemporaryDirectory() as folder:
            icon = pathlib.Path(folder) / "AppIcon.icon"
            shutil.copytree(ROOT / "Resources/AppIcon.icon", icon)
            change(icon)
            return subprocess.run([sys.executable, str(ROOT / "scripts/check_icon.py"), str(icon)], capture_output=True).returncode

    def test_the_icon_in_the_repository_is_complete(self):
        self.assertEqual(self.check(), 0)

    def test_a_missing_or_broken_description_is_refused(self):
        self.assertEqual(self.check(lambda icon: (icon / "icon.json").unlink()), 1)
        self.assertEqual(self.check(lambda icon: (icon / "icon.json").write_text("{}")), 1)
        self.assertEqual(self.check(lambda icon: (icon / "icon.json").write_text('{"groups": []}')), 1)

    def test_every_missing_layer_is_refused(self):
        for name in ("background.png", "picture.png", "foot.png"):
            self.assertEqual(self.check(lambda icon: (icon / "Assets" / name).unlink()), 1, name)

    def test_the_build_runs_the_check(self):
        self.assertIn("python3 scripts/check_icon.py Resources/AppIcon.icon\n", (ROOT / "build.sh").read_text())


if __name__ == "__main__":
    unittest.main()
