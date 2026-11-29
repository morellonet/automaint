import json
import os
import sqlite3
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
AUTOMAINT = str(REPO_ROOT / "automaint")
CC_SH = str(REPO_ROOT / "cc.sh")
PUSH_GUARD = str(REPO_ROOT / "docker-push-guard")


class TestPushGuard(unittest.TestCase):
    def _run_guard(self, push_val, args):
        with tempfile.TemporaryDirectory() as tmp:
            real = Path(tmp) / "real-docker"
            real.write_text("#!/bin/sh\necho REAL:$*\n")
            real.chmod(0o755)
            env = {**os.environ, "PUSH": str(push_val), "REAL_DOCKER": str(real)}
            return subprocess.run([PUSH_GUARD] + args, capture_output=True, text=True, env=env)

    def test_blocks_push_when_disabled(self):
        for args in (
            ["push", "example/app:latest"],
            ["image", "push", "example/app:latest"],
            ["buildx", "build", "--push", "."],
            ["buildx", "build", "--push=true", "."],
        ):
            r = self._run_guard(0, args)
            self.assertEqual(r.returncode, 1, msg=f"args={args}")
            self.assertIn("pushing is disabled", r.stderr)

    def test_allows_non_push_when_disabled_and_all_when_enabled(self):
        r1 = self._run_guard(0, ["ps", "-q"])
        self.assertEqual(r1.returncode, 0)
        self.assertIn("REAL:ps -q", r1.stdout)

        r2 = self._run_guard(1, ["push", "example/app:latest"])
        self.assertEqual(r2.returncode, 0)
        self.assertIn("REAL:push example/app:latest", r2.stdout)


class TestAutomaintFunctions(unittest.TestCase):
    def _run_sourced(self, script, env_extra=None):
        env = {**os.environ, "AUTOMAINT_SKIP_DOCKER_HOST": "1", **(env_extra or {})}
        return subprocess.run(["bash", "-c", f'source "{AUTOMAINT}"\n{script}'],
                              capture_output=True, text=True, env=env)

    def test_write_report_variants(self):
        with tempfile.TemporaryDirectory() as tmp:
            stacks = Path(tmp) / "stacks"
            state = stacks / "automaint" / "state"
            logs = stacks / "automaint" / "logs"
            state.mkdir(parents=True)
            logs.mkdir(parents=True)
            (state / "backup.json").write_text(json.dumps({
                "backups_done": 2, "backed_up": ["app", "web"], "failed_backups": [],
                "backup_size_bytes": 2048, "backup_sizes": {"app": 1024, "web": 1024},
                "backup_bytes": 2048, "backup_root": "/tmp/b", "snapshot": "/tmp/b/daily/2026-11-29",
                "snapshots_removed": [], "seconds": 3, "errors": 0,
            }))
            (state / "buildupdate.json").write_text(json.dumps({
                "images_built": 1, "built_images": ["app:latest"], "pushed_images": [],
                "builds": [], "failed_builds": [], "cleanup_bytes": 1024, "tags_removed": [],
                "push": False, "builder_push_runs": 0,
                "images_updated": 1, "images_current": 1,
                "updated_services": ["web/nginx"], "updates": [],
                "rolled_back": [], "stacks_not_started": [], "errors": 0,
            }))
            r = self._run_sourced(
                'write_report "2026-11-29T02:00:00+00:00" 0 buildupdate 0',
                {"STACKS_DIR": str(stacks), "NODE": "n1", "BACKUP_ENABLED": "1"},
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            rep = json.loads((state / "last-run.json").read_text())
            self.assertTrue(rep["ok"])
            self.assertEqual(rep["errors"], 0)
            self.assertEqual(rep["host"], "n1")
            self.assertEqual([s["name"] for s in rep["steps"]], ["Backup", "Build", "Update"])

            # BACKUP_ENABLED=0 with missing backup.json should succeed with 0 errors.
            (state / "backup.json").unlink()
            r2 = self._run_sourced(
                'write_report "2026-11-29T02:00:00+00:00" 0 buildupdate 0',
                {"STACKS_DIR": str(stacks), "NODE": "n1", "BACKUP_ENABLED": "0"},
            )
            self.assertEqual(r2.returncode, 0, r2.stderr)
            rep2 = json.loads((state / "last-run.json").read_text())
            self.assertTrue(rep2["ok"])
            self.assertEqual(rep2["errors"], 0)
            self.assertTrue(rep2["backup"]["skipped"])

    def test_restore_test_sqlite_and_hook(self):
        with tempfile.TemporaryDirectory() as tmp:
            stacks = Path(tmp) / "stacks"
            state = stacks / "automaint" / "state"
            logs = stacks / "automaint" / "logs"
            backup_dir = Path(tmp) / "backups"
            today = subprocess.check_output(["date", "+%F"], text=True).strip()
            snap_app = backup_dir / "daily" / today / "app"
            live_app = stacks / "app"
            state.mkdir(parents=True)
            logs.mkdir(parents=True)
            snap_app.mkdir(parents=True)
            live_app.mkdir(parents=True)

            # Create identical valid SQLite DB in live and snapshot.
            for d in (live_app, snap_app):
                con = sqlite3.connect(d / "data.db")
                con.execute("CREATE TABLE t (x INT)")
                con.execute("INSERT INTO t VALUES (42)")
                con.commit()
                con.close()

            hook = snap_app / "restore-test"
            hook.write_text("#!/bin/sh\necho 'hook ok'\nexit 0\n")
            hook.chmod(0o755)

            r = self._run_sourced(
                "restore_test",
                {"STACKS_DIR": str(stacks), "NODE": "n1", "BACKUP_DIR": str(backup_dir), "TMPDIR": tmp},
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("OK:", r.stdout)
            rt = json.loads((state / "restore-test.json").read_text())
            self.assertTrue(rt["ok"])
            self.assertIn("hook ok", rt["lines"])

            # Corrupt snapshot SQLite DB and verify failure is detected.
            (snap_app / "data.db").write_bytes(b"SQLite format 3\x00corruptedbytes")
            r_bad = self._run_sourced(
                "restore_test",
                {"STACKS_DIR": str(stacks), "NODE": "n1", "BACKUP_DIR": str(backup_dir), "TMPDIR": tmp},
            )
            self.assertEqual(r_bad.returncode, 0, r_bad.stderr)
            self.assertIn("FAILED:", r_bad.stdout)
            rt_bad = json.loads((state / "restore-test.json").read_text())
            self.assertFalse(rt_bad["ok"])


class TestCcSh(unittest.TestCase):
    def test_cli_validation(self):
        with tempfile.TemporaryDirectory() as tmp:
            stacks = Path(tmp) / "stacks"
            stacks.mkdir()
            logf = Path(tmp) / "cc.log"
            # -update -push refused
            r1 = subprocess.run(["bash", CC_SH, str(stacks), "-update", "-push", "-logpath", str(logf)],
                                capture_output=True, text=True)
            self.assertEqual(r1.returncode, 1)
            # -destination without -backup refused
            r2 = subprocess.run(["bash", CC_SH, str(stacks), "-up", "-destination", tmp, "-logpath", str(logf)],
                                capture_output=True, text=True)
            self.assertEqual(r2.returncode, 1)
            # unknown -stacks name refused
            r3 = subprocess.run(["bash", CC_SH, str(stacks), "-backup", "-stacks", "nope", "-logpath", str(logf)],
                                capture_output=True, text=True)
            self.assertEqual(r3.returncode, 1)

    def test_parse_reclaimed_bytes_and_snapshots(self):
        with tempfile.TemporaryDirectory() as tmp:
            broot = Path(tmp) / "backups"
            (broot / "app").mkdir(parents=True)
            (broot / "app" / "file.txt").write_text("hello")
            old_snap = broot / "daily" / "2020-01-01" / "app"
            old_snap.mkdir(parents=True)
            (old_snap / "old.txt").write_text("old")
            logf = Path(tmp) / "cc.log"

            script = f"""
source "{CC_SH}"
bytes=$(printf "Total reclaimed space: 1.5MB\\nTotal: 512KB\\n" | parse_reclaimed_bytes)
echo "BYTES=$bytes"
BACKUP_ROOT="{broot}"
KEEP_DAYS=7
LOG_PATH="{logf}"
BACKED_UP=("app")
snapshot_backups
"""
            r = subprocess.run(["bash", "-c", script], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("BYTES=2097152", r.stdout)
            self.assertFalse((broot / "daily" / "2020-01-01").exists())
            today = subprocess.check_output(["date", "+%F"], text=True).strip()
            self.assertTrue((broot / "daily" / today / "app" / "file.txt").is_file())


if __name__ == "__main__":
    unittest.main()
