"""Pin probes must read the tag, not the git source options after it."""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

from bot import pins  # noqa: E402


class TagPinTests(unittest.TestCase):
    def _package(self, root: Path, source: str, extra: str = "") -> Path:
        directory = root / "demo"
        directory.mkdir(parents=True)
        (directory / "PKGBUILD").write_text(
            "pkgver=5.1.22\n"
            f"source=({source})\n"
            f"{extra}",
            encoding="utf-8",
        )
        return directory

    def _probe(self, source: str, extra: str = "", existing: set[str] | None = None):
        asked: list[str] = []
        original = pins.git_remote_tag
        pins.git_remote_tag = lambda url, tag, timeout=60: (  # noqa: ARG005
            asked.append(tag) or (tag if existing is None or tag in existing else None)
        )
        try:
            with tempfile.TemporaryDirectory() as tmp:
                probe = pins.probe_tag_pin(self._package(Path(tmp), source, extra))
        finally:
            pins.git_remote_tag = original
        return probe, asked

    def test_signed_option_is_not_part_of_the_tag(self):
        # fcitx5-shorin-patched-git used to be reported as behind because the
        # probe asked upstream for the literal tag "5.1.22?signed".
        probe, asked = self._probe('"git+https://example/fcitx5.git#tag=$pkgver?signed"')
        self.assertEqual(["5.1.22"], asked)
        self.assertEqual(pins.CURRENT, probe.state)
        self.assertEqual("5.1.22", probe.upstream)

    def test_fragment_parameter_is_not_part_of_the_tag(self):
        probe, asked = self._probe('"git+https://example/x.git#tag=$pkgver&signed"')
        self.assertEqual(["5.1.22"], asked)
        self.assertEqual(pins.CURRENT, probe.state)

    def test_tag_variable_is_expanded(self):
        probe, asked = self._probe(
            '"git+https://example/x.git#tag=$_tag"', extra='_tag="v${pkgver}"\n'
        )
        self.assertEqual(["v5.1.22"], asked)
        self.assertEqual(pins.CURRENT, probe.state)

    def test_missing_tag_is_still_reported(self):
        probe, asked = self._probe(
            '"git+https://example/x.git#tag=$pkgver?signed"', existing=set()
        )
        self.assertEqual(["5.1.22"], asked)
        self.assertEqual(pins.PINNED, probe.state)
        self.assertIn("does not exist upstream", probe.detail)


if __name__ == "__main__":
    unittest.main()
