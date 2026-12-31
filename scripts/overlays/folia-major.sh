#!/usr/bin/env bash
set -Eeuo pipefail

python3 - "${1:?package directory required}/PKGBUILD" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
marker = "# emoeem overlay: electron-builder builds the MNN runtime from source and needs cmake >= 3.24."

# Already applied in the current form.
if "'cmake'" in text and marker in text:
    sys.exit(0)
# Half-applied or a conflicting declaration: refuse instead of guessing.
if marker in text or "'cmake'" in text:
    sys.exit("folia-major makedepends changed; review the cmake overlay.")

# Upstream has rewritten the makedepends block more than once (4 spaces, then a
# tab), so match the block opening and the indentation of its first entry
# instead of a fixed literal string.
match = re.search(r"(?m)^makedepends=\(\n", text)
if match is None:
    sys.exit("folia-major makedepends structure changed; review the cmake overlay.")
rest = text[match.end():]
indent_match = re.match(r"[ \t]+", rest)
if indent_match is None:
    sys.exit("folia-major makedepends has no indented entries; review the overlay.")
addition = indent_match.group(0) + "'cmake' " + marker + "\n"
path.write_text(text[: match.end()] + addition + rest)
PY
