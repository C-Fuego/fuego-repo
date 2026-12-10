"""The full-install test feeds the container from /incoming.

repository-install-test.sh installs the package *files* under /incoming with
pacman -U and resolves their dependencies from /repository. The workflow used
to move every downloaded artifact into published/x86_64 first, so /incoming
was empty and the container always exited with "no valid incoming package
files found under /incoming" -- which is why this job was red on every
scheduled run since it was added.
"""

from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = (ROOT / ".github" / "workflows" / "full-install-test.yml").read_text(
    encoding="utf-8"
)


class FullInstallWorkflowTests(unittest.TestCase):
    def test_incoming_directory_is_mounted(self):
        self.assertIn('--volume "$GITHUB_WORKSPACE/incoming:/incoming:ro"', WORKFLOW)

    def test_packages_are_not_moved_out_of_incoming(self):
        self.assertNotIn("mv incoming", WORKFLOW)
        self.assertIn("ln -f -t published/x86_64/", WORKFLOW)

    def test_repository_database_is_present_before_the_container_runs(self):
        self.assertIn("-s published/x86_64/fuego-repo.db", WORKFLOW)

    def test_every_published_package_is_installed(self):
        self.assertIn("INSTALL_TEST_ALL=1", WORKFLOW)
        self.assertIn("bash /workspace/scripts/repository-install-test.sh", WORKFLOW)


if __name__ == "__main__":
    unittest.main()
