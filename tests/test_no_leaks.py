import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

FORBIDDEN_PATTERNS = [
    "morello.net",
    "dogfood",
    "johnlmorello",
    "john@morello",
    "torrents",
    "/home/john",
    "/mnt/var/",
    "America/Chicago",
    "reg.mini.dev",
    "huntlog",
    "motools",
    "/var/plex",
    "push_to_morello",
    "hardening-checklist",
    "docker-runbook.md",
    "cc.sh.md",
]

FORBIDDEN_TRACKED_FILES = {
    ".env",
    "config/automaint.conf",
    "config/docker-config.json",
    "docker-compose.override.yml",
    "backup-paths",
}


class TestNoEnvironmentLeaks(unittest.TestCase):
    def test_no_forbidden_strings_or_files_in_git(self):
        out = subprocess.check_output(["git", "ls-files", "--cached", "--others", "--exclude-standard"],
                                      cwd=REPO_ROOT, text=True)
        files = [line.strip() for line in out.splitlines() if line.strip()]
        self.assertTrue(files)
        for rel in files:
            self.assertNotIn(rel, FORBIDDEN_TRACKED_FILES, f"Sensitive file must not be tracked: {rel}")
            if rel == "tests/test_no_leaks.py":
                continue
            p = REPO_ROOT / rel
            if not p.is_file():
                continue
            text = p.read_text(errors="ignore")
            for pat in FORBIDDEN_PATTERNS:
                self.assertNotIn(pat, text, f"Forbidden internal string {pat!r} found in {rel}")


if __name__ == "__main__":
    unittest.main()
