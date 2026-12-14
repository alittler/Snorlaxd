import os
from pathlib import Path
import subprocess
import tempfile
import unittest


REPOSITORY_ROOT = Path(__file__).resolve().parents[1]
DEVELOPMENT_COMMIT = "0123456789abcdef0123456789abcdef01234567"


MOCK_CURL = """#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

arguments = sys.argv[1:]
url = arguments[-1]
output_path = None
for index, argument in enumerate(arguments[:-1]):
    if argument == "-o":
        output_path = Path(arguments[index + 1])

if url.endswith("/releases/latest"):
    status = os.environ.get("MOCK_RELEASE_STATUS", "200")
    payload = json.dumps({"tag_name": os.environ.get("MOCK_RELEASE_TAG", "v0.1.0")}, indent=2)
elif url.endswith("/commits/main"):
    status = "200"
    payload = json.dumps({"sha": os.environ.get("MOCK_MAIN_COMMIT", "")}, indent=2)
else:
    raise SystemExit("Unexpected URL: " + url)

if output_path:
    output_path.write_text(payload, encoding="utf-8")
if "-w" in arguments:
    print(status)
else:
    print(payload)
"""


class ReleaseVersioningTests(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.root = Path(self.temp_dir.name)
        self.bin_dir = self.root / "bin"
        self.install_dir = self.root / "install"
        self.state_dir = self.root / "state"
        self.bin_dir.mkdir()
        self.install_dir.mkdir()
        self.state_dir.mkdir()
        fake_curl = self.bin_dir / "curl"
        fake_curl.write_text(MOCK_CURL, encoding="utf-8")
        fake_curl.chmod(0o755)
        (self.install_dir / "VERSION").write_text(
            f"dev-{DEVELOPMENT_COMMIT[:12]}\n",
            encoding="utf-8",
        )

    def tearDown(self):
        self.temp_dir.cleanup()

    def run_update_check(self, *arguments, **extra_environment):
        environment = os.environ.copy()
        environment.update({
            "PATH": f"{self.bin_dir}{os.pathsep}{environment['PATH']}",
            "SNORLAXD_INSTALL_DIR": str(self.install_dir),
            "SNORLAXD_STATE_DIR": str(self.state_dir),
            "MOCK_MAIN_COMMIT": DEVELOPMENT_COMMIT,
        })
        environment.update(extra_environment)
        result = subprocess.run(
            [
                str(REPOSITORY_ROOT / "bin" / "snorlaxd-update"),
                *arguments,
                "--snorlaxd-only",
            ],
            check=False,
            capture_output=True,
            text=True,
            env=environment,
        )
        self.assertEqual(0, result.returncode, result.stderr)
        return result.stdout.strip()

    def test_latest_release_is_reported_as_the_update_version(self):
        result = self.run_update_check("--version-status")
        self.assertEqual(f"dev-{DEVELOPMENT_COMMIT[:12]} v0.1.0", result)

    def test_release_is_counted_as_an_update_from_development(self):
        result = self.run_update_check("--count-only")
        self.assertEqual("1", result)

    def test_before_first_release_update_check_uses_main_commit(self):
        result = self.run_update_check("--version-status", MOCK_RELEASE_STATUS="404")
        self.assertEqual(
            f"dev-{DEVELOPMENT_COMMIT[:12]} dev-{DEVELOPMENT_COMMIT[:12]}",
            result,
        )


if __name__ == "__main__":
    unittest.main()
