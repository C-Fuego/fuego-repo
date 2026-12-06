#!/usr/bin/env bash
set -Eeuo pipefail

python3 - "${1:?package directory required}/PKGBUILD" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
anchor = "makedepends=(\n    'npm'"
addition = "# emoeem overlay: electron-builder builds the MNN runtime from source and needs cmake >= 3.24.\n    'cmake'"
marker = "# emoeem overlay: electron-builder builds the MNN runtime from source and needs cmake >= 3.24."
if "'cmake'" in text and marker in text:
    sys.exit(0)
if marker in text or "'cmake'" in text:
    sys.exit('folia-major makedepends changed; review the cmake overlay.')
if anchor not in text:
    sys.exit('folia-major makedepends structure changed; review the cmake overlay.')
path.write_text(text.replace(anchor, "makedepends=(\n" + addition + "\n    'npm'", 1))
PY
