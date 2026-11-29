import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
AUTOMAINT = str(REPO_ROOT / "automaint")


class TestAutomaintConfig(unittest.TestCase):
    def _run_check(self, extra_env, clear_keys=()):
        env = os.environ.copy()
        for k in clear_keys:
            env.pop(k, None)
        env["AUTOMAINT_SKIP_DOCKER_HOST"] = "1"
        env.update(extra_env)
        return subprocess.run(["bash", AUTOMAINT, "check-config"], capture_output=True, text=True, env=env)

    def test_valid_config_via_env(self):
        with tempfile.TemporaryDirectory() as tmp:
            stacks = Path(tmp) / "stacks"
            stacks.mkdir()
            cc = Path(tmp) / "cc.sh"
            cc.write_text("#!/bin/sh\nexit 0\n")
            cc.chmod(0o755)
            r = self._run_check({
                "STACKS_DIR": str(stacks),
                "NODE": "node-1",
                "CC_SH": str(cc),
                "AUTOMAINT_TIME": "02:30",
                "KEEP_DAYS": "14",
                "PUSH": "0",
                "BACKUP_ENABLED": "1",
                "RESTORE_TEST_DAY": "Sun",
                "VULNSCAN_TIMEOUT": "3h",
                "PING_URL": "https://hc-ping.com/00000000-0000-0000-0000-000000000000",
            })
            self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
            self.assertIn("OK: configuration valid", r.stdout)

    def test_config_file_loading_and_env_precedence(self):
        with tempfile.TemporaryDirectory() as tmp:
            stacks = Path(tmp) / "stacks"
            stacks.mkdir()
            cc = Path(tmp) / "cc.sh"
            cc.write_text("#!/bin/sh\nexit 0\n")
            cc.chmod(0o755)
            cfg = Path(tmp) / "automaint.conf"
            cfg.write_text(
                "# comment\n"
                "AUTOMAINT_TIME=04:15\n"
                "KEEP_DAYS=7\n"
                "RESTORE_TEST_DAY=daily\n"
                "BACKUP_ENABLED=0\n"
            )
            r = self._run_check(
                {
                    "STACKS_DIR": str(stacks),
                    "NODE": "confnode",
                    "CC_SH": str(cc),
                    "CONFIG_FILE": str(cfg),
                    "AUTOMAINT_TIME": "03:00",  # env overrides file
                },
                clear_keys=("KEEP_DAYS", "RESTORE_TEST_DAY", "BACKUP_ENABLED"),
            )
            self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
            self.assertIn("time=03:00", r.stdout)
            self.assertIn("backup=0", r.stdout)

    def test_invalid_fields_report_errors(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = self._run_check({
                "STACKS_DIR": str(Path(tmp) / "missing"),
                "NODE": "bad node!",
                "CC_SH": str(Path(tmp) / "missing-cc.sh"),
                "AUTOMAINT_TIME": "99:99",
                "KEEP_DAYS": "-5",
                "PUSH": "2",
                "BACKUP_ENABLED": "yes",
                "RESTORE_TEST_DAY": "Funday",
                "VULNSCAN_TIMEOUT": "forever",
                "PING_URL": "ftp://bad",
            })
            self.assertEqual(r.returncode, 1)
            for expected in (
                "STACKS_DIR does not exist",
                "NODE contains invalid characters",
                "AUTOMAINT_TIME",
                "KEEP_DAYS",
                "PUSH must be 0 or 1",
                "BACKUP_ENABLED must be 0 or 1",
                "RESTORE_TEST_DAY",
                "VULNSCAN_TIMEOUT",
                "PING_URL",
                "CC_SH is not executable",
            ):
                self.assertIn(expected, r.stderr)

    def test_restore_test_day_values(self):
        with tempfile.TemporaryDirectory() as tmp:
            stacks = Path(tmp) / "stacks"
            stacks.mkdir()
            cc = Path(tmp) / "cc.sh"
            cc.write_text("#!/bin/sh\nexit 0\n")
            cc.chmod(0o755)
            for day in ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun", "daily", "off"):
                r = self._run_check({
                    "STACKS_DIR": str(stacks),
                    "NODE": "n1",
                    "CC_SH": str(cc),
                    "RESTORE_TEST_DAY": day,
                })
                self.assertEqual(r.returncode, 0, msg=f"day={day}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
