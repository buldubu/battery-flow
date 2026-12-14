import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


INSTALLER = Path(__file__).resolve().parents[2] / "Scripts/install-app.sh"


@unittest.skipUnless(shutil.which("zsh"), "macOS installer requires zsh")
class BackupRetentionTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="battery-flow install ")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.build = self.root / "build"
        self.build.mkdir()
        (self.root / "Scripts").mkdir()
        (self.root / "Trash").mkdir()
        self.app = self.root / "BatteryFlow.app"
        self.app.mkdir()
        (self.app / "version").write_text("previous")
        self.previous = self.build / "rollback-20261001-160000-abc123"
        self.previous.mkdir()
        (self.previous / "power-history.jsonl").write_text("previous history")
        self.script = self.root / "Scripts/install-app.sh"
        # Redirect the installer to fixtures. Never signal apps, open a bundle,
        # export real defaults or access the user's Trash during tests.
        source = INSTALLER.read_text().replace('/Applications/BatteryFlow.app', '$ROOT/BatteryFlow.app')
        source = source.replace('"$ROOT/Scripts/package-app.sh"', 'mkdir -p "$SOURCE"')
        source = source.replace('[[ -x /usr/bin/trash ]]', 'true').replace('/usr/bin/trash -s', 'fake_trash')
        self.assertNotIn('/Applications/', source)
        self.assertNotIn('/usr/bin/trash', source)
        self.script.write_text('''
            codesign() { return 0; }
            pkill() { return 1; }
            pgrep() { return 1; }
            defaults() { return 1; }
            ditto() { cp -R "$1" "$2"; }
            open() { return "$OPEN_STATUS"; }
            fake_trash() { mv "$1" "$ROOT/Trash/"; }
        ''' + source)

    def install(self, launch_status=0):
        result = subprocess.run(["zsh", "-f", str(self.script)], capture_output=True, text=True,
                                env=dict(os.environ, HOME=str(self.root), OPEN_STATUS=str(launch_status)))
        self.assertEqual(result.returncode, launch_status, result.stderr)

    def test_successive_updates_keep_only_latest_backup(self):
        self.install()
        self.assertTrue((self.root / "Trash" / self.previous.name / "power-history.jsonl").is_file())
        backup, = self.build.glob("rollback-*")
        self.assertEqual((backup / "BatteryFlow.app/version").read_text(), "previous")
        (self.app / "version").write_text("updated")
        self.install()
        latest, = self.build.glob("rollback-*")
        self.assertEqual((latest / "BatteryFlow.app/version").read_text(), "updated")
        self.assertTrue((self.root / "Trash" / backup.name).is_dir())

    def test_failed_launch_and_fresh_install_keep_prior_backup(self):
        self.install(launch_status=1)
        self.assertTrue(self.previous.is_dir())
        shutil.rmtree(self.app)
        self.install()
        self.assertTrue(self.previous.is_dir())

    def test_skips_symlinks_and_unrelated_directories(self):
        link = self.build / "rollback-20261002-160000-abc123"
        link.symlink_to(self.root / "Trash", target_is_directory=True)
        custom = self.build / "rollback-manual"
        custom.mkdir()
        (self.previous / "extra.txt").write_text("keep")
        self.install()
        self.assertTrue(link.is_symlink())
        self.assertTrue(custom.is_dir())
        self.assertTrue((self.previous / "extra.txt").is_file())

    def test_process_stopping_is_scoped_to_current_user(self):
        source = INSTALLER.read_text()
        self.assertIn('pkill -x -u "$(id -u)" BatteryFlow', source)
        self.assertNotIn('pkill -x BatteryFlow', source)
        self.assertNotIn('pgrep -x BatteryFlow', source)
